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

    /// @dev 0.4% of the amount raised, taken out of the fee.
    uint256 public constant RATE = 4_000;
    uint256 public constant SHARE = 400e6;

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
        vm.startPrank(owner);
        fundraise.setVault(address(vault));
        fundraise.setVaultContributionRate(_rate);
        vm.stopPrank();
    }

    function _createProjectWithFee(uint256 _fee) internal returns (uint256 projectId) {
        Fundraise.Project memory proj = Fundraise.Project({
            hardCap: 200_000e6,
            softCap: 20_000e6,
            totalInvested: 0,
            startAt: block.timestamp - 10,
            preFundDuration: 7 days,
            investorInterestRate: INVESTOR_INTEREST,
            openStageEndAt: block.timestamp + 7 days,
            innerStruct: Fundraise.InnerProjectStruct({
                platformInterestRate: _fee,
                totalRepaid: 0,
                borrower: borrower,
                fundedTime: 0,
                loanToken: IERC20(address(usdc)),
                stage: Fundraise.Stage.ComingSoon
            })
        });
        vm.prank(manager);
        projectId = fundraise.createProject(proj, _nextProjectHash());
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
        assertEq(fundraise.MAX_VAULT_CONTRIBUTION_RATE(), 10_000);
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

        assertEq(toVault, SHARE, "0.4% of the amount raised");
        assertEq(toTreasury, FEE - SHARE, "the rest of the fee");
        assertEq(toBorrower, INVEST - FEE, "borrower unchanged");
    }

    /// @dev The share does not follow the fee: a 4% fee leaves the vault the same 0.4%.
    function test_share_doesNotDependOnTheFee() public {
        _enable(RATE);
        uint256 highFee = _createProjectWithFee(40_000);

        (, uint256 toTreasury, uint256 toVault) = _fundWith(highFee, INVEST);

        assertEq(toVault, SHARE);
        assertEq(toTreasury, 4_000e6 - SHARE);
    }

    /// @dev A fee below the rate goes to the vault whole, and nothing beyond it.
    function test_share_cappedAtTheFee() public {
        _enable(RATE);
        uint256 lowFee = _createProjectWithFee(2_000); // 0.2%

        (uint256 toBorrower, uint256 toTreasury, uint256 toVault) = _fundWith(lowFee, INVEST);

        assertEq(toVault, 200e6);
        assertEq(toTreasury, 0);
        assertEq(toBorrower, INVEST - 200e6);
    }

    function test_share_entersBackingExactly() public {
        _enable(RATE);

        _fundWith(pid, INVEST);

        assertEq(vault.backing(), SHARE);
        assertEq(vault.excess(), 0);
        assertEq(usdc.allowance(address(fundraise), address(vault)), 0);
    }

    function test_emitsPlatformFeeSplit() public {
        _enable(RATE);
        _investAs(investor, pid, INVEST, address(0));

        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeSplit(pid, FEE - SHARE, SHARE);
        _fundProject(pid);
    }

    /// @dev 4% accrued against what the vault leaves of a 3% fee: Referrals takes all of that rest.
    function test_vaultTakesItsShareBeforeReferrals() public {
        _enable(RATE);
        _investAs(investor, pid, INVEST, inviter);

        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeToReferrals(pid, FEE - SHARE);
        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeSplit(pid, 0, SHARE);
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

        // 200 units: fee 6, share 200 × 0.4% = 0.8 → 0.
        uint256 small2 = _createProject(1, 200_000e6);
        (, toTreasury, toVault) = _fundWith(small2, 200);
        assertEq(toVault, 0);
        assertEq(toTreasury, 6);
    }

    function test_newRate_appliesToLaterFundingsOnly() public {
        _enable(RATE);
        (,, uint256 first) = _fundWith(pid, INVEST);

        vm.prank(owner);
        fundraise.setVaultContributionRate(3_000);

        uint256 pid2 = _createProject(20_000e6, 200_000e6);
        (,, uint256 second) = _fundWith(pid2, INVEST);

        assertEq(first, SHARE);
        assertEq(second, 300e6);
        assertEq(vault.backing(), 700e6, "first share not recounted");
    }

    function testFuzz_splitAddsUp(uint256 _amount, uint256 _rate) public {
        _amount = bound(_amount, 20_000e6, 200_000e6);
        _rate = bound(_rate, 0, 10_000);
        _enable(_rate);

        (uint256 toBorrower, uint256 toTreasury, uint256 toVault) = _fundWith(pid, _amount);

        uint256 fee = (_amount * PLATFORM_FEE) / BASIS_POINTS;
        assertEq(toVault, (_amount * _rate) / BASIS_POINTS);
        assertEq(toVault + toTreasury, fee);
        assertEq(toBorrower, _amount - fee);
        assertEq(vault.backing(), toVault);
    }

    // ── Setters ──

    function test_setRate_aboveMaxReverts() public {
        vm.prank(owner);
        vm.expectRevert(Fundraise.VaultRateAboveMax.selector);
        fundraise.setVaultContributionRate(10_001);
    }

    function test_setRate_atMaxPasses() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, true, address(fundraise));
        emit Fundraise.VaultContributionSet(10_000);
        fundraise.setVaultContributionRate(10_000);
        assertEq(fundraise.vaultContributionRate(), 10_000);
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

    // ── Reused slots ──

    uint256 internal constant RATE_SLOT = 6;
    uint256 internal constant VAULT_SLOT = 10;

    function test_layout_reusesTheOldSlots() public {
        _enable(RATE);
        assertEq(uint256(vm.load(address(fundraise), bytes32(RATE_SLOT))), RATE);
        assertEq(address(uint160(uint256(vm.load(address(fundraise), bytes32(VAULT_SLOT))))), address(vault));
    }

    // ── The rate's change of unit ──

    /// @dev A rate in the other unit, a share of the fee: 2/15 of a 3% fee.
    uint256 internal constant FEE_UNIT_RATE = 133_333;

    function _feeUnitState() internal {
        _enable(0);
        vm.store(address(fundraise), bytes32(RATE_SLOT), bytes32(FEE_UNIT_RATE));
    }

    function test_upgradeAndCall_rewritesTheFeeUnitRate() public {
        _feeUnitState();

        Fundraise next = new Fundraise();
        vm.prank(owner);
        fundraise.upgradeToAndCall(
            address(next), abi.encodeCall(Fundraise.initializeReferrals, (address(referrals), RATE))
        );

        assertEq(fundraise.vaultContributionRate(), RATE);
        assertEq(fundraise.referrals(), address(referrals));
        (, uint256 toTreasury, uint256 toVault) = _fundWith(pid, INVEST);
        assertEq(toVault, SHARE);
        assertEq(toTreasury, FEE - SHARE);
    }

    /// @dev Read in the new unit, the old rate would ask for 13.3% of the amount raised: capped at the fee.
    function test_feeUnitRate_neverTakesMoreThanTheFee() public {
        _feeUnitState();

        (uint256 toBorrower,, uint256 toVault) = _fundWith(pid, INVEST);

        assertEq(toVault, FEE);
        assertEq(toBorrower, INVEST - FEE);
    }

    function test_initializeReferrals_setsBothAndEmits() public {
        _enable(0);
        vm.startPrank(owner);
        vm.expectEmit(false, false, false, true, address(fundraise));
        emit Fundraise.ReferralsUpdated(address(referrals));
        vm.expectEmit(false, false, false, true, address(fundraise));
        emit Fundraise.VaultContributionSet(RATE);
        fundraise.initializeReferrals(address(referrals), RATE);
        vm.stopPrank();
    }

    function test_initializeReferrals_onlyOnce() public {
        vm.startPrank(owner);
        fundraise.initializeReferrals(address(referrals), RATE);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        fundraise.initializeReferrals(address(referrals), RATE);
        vm.stopPrank();
    }

    function test_initializeReferrals_rateAboveMaxReverts() public {
        vm.prank(owner);
        vm.expectRevert(Fundraise.VaultRateAboveMax.selector);
        fundraise.initializeReferrals(address(referrals), 10_001);
    }

    function test_initializeReferrals_ownerOnly() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, attacker));
        fundraise.initializeReferrals(address(referrals), RATE);
    }
}
