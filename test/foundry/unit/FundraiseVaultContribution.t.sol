// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {Vault} from "../../../contracts/core/Vault.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

contract FundraiseVaultContributionTest is Setup {
    Vault public vault;
    uint256 public pid;

    uint256 public constant INVEST = 100_000e6;
    uint256 public constant FEE = (INVEST * PLATFORM_FEE) / BASIS_POINTS; // 3 000 USDC

    /// @dev 0.4% of turnover out of a 3% fee: 2/15 of it, rounded down so the vault never gets more.
    uint256 public constant RATE = 133_333;

    function setUp() public override {
        super.setUp();

        vm.startPrank(owner);
        Vault impl = new Vault();
        bytes memory initData = abi.encodeCall(Vault.initialize, (address(token), address(usdc), address(managerRegistry), address(fundraise)));
        vault = Vault(address(new ERC1967Proxy(address(impl), initData)));
        vm.stopPrank();

        pid = _createProject(20_000e6, 200_000e6);
    }

    function _enable(uint256 _rate) internal {
        vm.prank(owner);
        fundraise.initializeVaultContribution(address(vault), _rate);
    }

    function _fundWith(uint256 _pid, uint256 _amount)
        internal
        returns (uint256 toBorrower, uint256 toTreasury, uint256 toVault)
    {
        _investAs(investor, _pid, _amount, address(0));

        uint256 b = usdc.balanceOf(borrower);
        uint256 t = usdc.balanceOf(address(treasury));
        uint256 v = usdc.balanceOf(address(vault));

        _fundProject(_pid);

        toBorrower = usdc.balanceOf(borrower) - b;
        toTreasury = usdc.balanceOf(address(treasury)) - t;
        toVault = usdc.balanceOf(address(vault)) - v;
    }

    // ── Defaults ──

    function test_startsSwitchedOff() public view {
        assertEq(fundraise.vault(), address(0));
        assertEq(fundraise.vaultContributionRate(), 0);
        assertEq(fundraise.MAX_VAULT_CONTRIBUTION_RATE(), 150_000);
    }

    function test_rateZero_wholeFeeToTreasury() public {
        _enable(0);

        (uint256 toBorrower, uint256 toTreasury, uint256 toVault) = _fundWith(pid, INVEST);

        assertEq(toTreasury, FEE);
        assertEq(toVault, 0);
        assertEq(toBorrower, INVEST - FEE);
        assertEq(vault.backing(), 0);
    }

    // ── The split ──

    function test_split_fourTenthsOfAPercentOfTurnover() public {
        _enable(RATE);

        (uint256 toBorrower, uint256 toTreasury, uint256 toVault) = _fundWith(pid, INVEST);

        assertEq(toVault, 399_999_000, "0.4% of turnover, short by the rounding of the rate");
        assertEq(toTreasury, 2_600_001_000, "the rest of the fee");
        assertEq(toBorrower, INVEST - FEE, "borrower unchanged");
    }

    function test_share_entersBackingExactly() public {
        _enable(RATE);

        _fundWith(pid, INVEST);

        assertEq(vault.backing(), 399_999_000);
        assertEq(vault.excess(), 0);
        assertEq(usdc.allowance(address(fundraise), address(vault)), 0);
    }

    function test_emitsPlatformFeeSplit() public {
        _enable(RATE);
        _investAs(investor, pid, INVEST, address(0));

        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeSplit(pid, 2_600_001_000, 399_999_000);
        _fundProject(pid);
    }

    /// @dev 4% accrued against what the vault leaves of a 3% fee: Referrals takes all of that rest.
    function test_vaultTakesItsShareBeforeReferrals() public {
        _enable(RATE);
        _investAs(investor, pid, INVEST, inviter);

        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeToReferrals(pid, 2_600_001_000);
        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeSplit(pid, 0, 399_999_000);
        _fundProject(pid);
    }

    function test_emitsPlatformFeeSplit_whenShareIsZero() public {
        _investAs(investor, pid, INVEST, address(0));

        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeSplit(pid, FEE, 0);
        _fundProject(pid);
    }

    function test_shareRoundsDown() public {
        _enable(RATE);
        uint256 small = _createProject(1, 200_000e6);

        // 33 units invested: fee 0 (33 × 3% rounds down), nothing to split.
        (, uint256 toTreasury, uint256 toVault) = _fundWith(small, 33);
        assertEq(toVault, 0);
        assertEq(toTreasury, 0);

        // 200 units: fee 6, share 6 × 13.3333% = 0.8 → 0.
        uint256 small2 = _createProject(1, 200_000e6);
        (, toTreasury, toVault) = _fundWith(small2, 200);
        assertEq(toVault, 0);
        assertEq(toTreasury, 6);
    }

    function test_newRate_appliesToLaterFundingsOnly() public {
        _enable(RATE);
        (,, uint256 first) = _fundWith(pid, INVEST);

        vm.prank(owner);
        fundraise.setVaultContributionRate(100_000);

        uint256 pid2 = _createProject(20_000e6, 200_000e6);
        (,, uint256 second) = _fundWith(pid2, INVEST);

        assertEq(first, 399_999_000);
        assertEq(second, 300e6);
        assertEq(vault.backing(), 699_999_000, "first share not recounted");
    }

    function testFuzz_splitAddsUp(uint256 _amount, uint256 _rate) public {
        _amount = bound(_amount, 20_000e6, 200_000e6);
        _rate = bound(_rate, 0, 150_000);
        _enable(_rate);

        (uint256 toBorrower, uint256 toTreasury, uint256 toVault) = _fundWith(pid, _amount);

        uint256 fee = (_amount * PLATFORM_FEE) / BASIS_POINTS;
        assertEq(toVault, (fee * _rate) / BASIS_POINTS);
        assertEq(toVault + toTreasury, fee);
        assertEq(toBorrower, _amount - fee);
        assertEq(vault.backing(), toVault);
    }

    // ── Setters ──

    function test_setRate_aboveMaxReverts() public {
        vm.prank(owner);
        vm.expectRevert(Fundraise.VaultRateAboveMax.selector);
        fundraise.setVaultContributionRate(150_001);
    }

    function test_setRate_atMaxPasses() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, true, address(fundraise));
        emit Fundraise.VaultContributionSet(150_000);
        fundraise.setVaultContributionRate(150_000);
        assertEq(fundraise.vaultContributionRate(), 150_000);
    }

    function test_setVault_emitsAndAcceptsZero() public {
        vm.startPrank(owner);
        vm.expectEmit(true, false, false, false, address(fundraise));
        emit Fundraise.VaultSet(address(vault));
        fundraise.setVault(address(vault));

        fundraise.setVault(address(0));
        vm.stopPrank();
        assertEq(fundraise.vault(), address(0));
    }

    function test_setVault_ownerOnly() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, attacker));
        fundraise.setVault(address(vault));
    }

    function test_setRate_strangerReverts() public {
        vm.prank(attacker);
        vm.expectRevert(Fundraise.NotAllowed.selector);
        fundraise.setVaultContributionRate(RATE);
    }

    function test_setRate_adminPasses() public {
        address admin = makeAddr("rateAdmin");
        vm.prank(owner);
        managerRegistry.setAdminStatus(admin, true);

        vm.prank(admin);
        fundraise.setVaultContributionRate(RATE);
        assertEq(fundraise.vaultContributionRate(), RATE);
    }

    // ── Reused slots and the one-time initializer ──

    uint256 internal constant RATE_SLOT = 6;
    uint256 internal constant VAULT_SLOT = 10;

    /// @dev A last value of the old nonce, left in slot 6.
    uint256 internal constant STALE_NONCE = 0x4fdb;

    function test_layout_reusesTheOldSlots() public {
        _enable(RATE);
        assertEq(uint256(vm.load(address(fundraise), bytes32(RATE_SLOT))), RATE);
        assertEq(address(uint160(uint256(vm.load(address(fundraise), bytes32(VAULT_SLOT))))), address(vault));
    }

    function test_staleNonce_routesNothingWhileVaultIsZero() public {
        vm.store(address(fundraise), bytes32(RATE_SLOT), bytes32(STALE_NONCE));
        assertEq(fundraise.vaultContributionRate(), STALE_NONCE);

        (, uint256 toTreasury, uint256 toVault) = _fundWith(pid, INVEST);
        assertEq(toVault, 0);
        assertEq(toTreasury, FEE);
    }

    function test_upgradeAndCall_overwritesTheStaleNonce() public {
        vm.store(address(fundraise), bytes32(RATE_SLOT), bytes32(STALE_NONCE));

        Fundraise next = new Fundraise();
        vm.prank(owner);
        fundraise.upgradeToAndCall(
            address(next), abi.encodeCall(Fundraise.initializeVaultContribution, (address(vault), 0))
        );

        assertEq(fundraise.vault(), address(vault));
        assertEq(fundraise.vaultContributionRate(), 0, "launch rate is zero");

        (, uint256 toTreasury, uint256 toVault) = _fundWith(pid, INVEST);
        assertEq(toVault, 0);
        assertEq(toTreasury, FEE);
    }

    function test_initializeVaultContribution_setsBothAndEmits() public {
        vm.startPrank(owner);
        vm.expectEmit(true, false, false, false, address(fundraise));
        emit Fundraise.VaultSet(address(vault));
        vm.expectEmit(false, false, false, true, address(fundraise));
        emit Fundraise.VaultContributionSet(RATE);
        fundraise.initializeVaultContribution(address(vault), RATE);
        vm.stopPrank();

        assertEq(fundraise.vault(), address(vault));
        assertEq(fundraise.vaultContributionRate(), RATE);
    }

    function test_initializeVaultContribution_onlyOnce() public {
        vm.startPrank(owner);
        fundraise.initializeVaultContribution(address(vault), 0);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        fundraise.initializeVaultContribution(address(vault), RATE);
        vm.stopPrank();
    }

    function test_initializeVaultContribution_rateAboveMaxReverts() public {
        vm.prank(owner);
        vm.expectRevert(Fundraise.VaultRateAboveMax.selector);
        fundraise.initializeVaultContribution(address(vault), 150_001);
    }

    function test_initializeVaultContribution_ownerOnly() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, attacker));
        fundraise.initializeVaultContribution(address(vault), 0);
    }
}
