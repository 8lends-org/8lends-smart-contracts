// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {WelcomeBonus} from "../../../contracts/bonus/WelcomeBonus.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Who may press what: paying is the operator's, parameters are the admin's, and the
///         money stays with the owner.
contract WelcomeBonusTest is Setup {
    WelcomeBonus public welcome;

    uint256 constant BONUS = 30e6;
    uint256 public pid;

    function setUp() public override {
        super.setUp();

        WelcomeBonus impl = new WelcomeBonus();
        bytes memory data = abi.encodeCall(
            WelcomeBonus.initialize,
            (address(managerRegistry), address(fundraise), address(usdc), BONUS)
        );
        // Initialized by `owner`, so the fixture's owner is the contract's owner.
        vm.prank(owner);
        welcome = WelcomeBonus(address(new ERC1967Proxy(address(impl), data)));

        vm.prank(owner);
        usdc.mint(address(welcome), 10_000e6);

        pid = _createProject(1_000e6, 50_000e6);
        _investAs(investor, pid, 5_000e6, address(0));
    }

    // ── paying ──

    function test_theOperatorPays() public {
        vm.prank(operator);
        welcome.sendBonus(investor, pid);
        assertTrue(welcome.bonusClaimed(investor));
    }

    /// @dev The whole point of the move: the backend key that pays bonuses can stop being a
    ///      manager, and a manager key that leaks cannot pay anyone.
    function test_neitherTheManagerNorTheOwnerPays() public {
        vm.prank(manager);
        vm.expectRevert("Not an operator");
        welcome.sendBonus(investor, pid);

        vm.prank(owner);
        vm.expectRevert("Not an operator");
        welcome.sendBonus(investor, pid);

        address[] memory users = new address[](1);
        users[0] = investor;
        uint256[] memory pids = new uint256[](1);
        pids[0] = pid;

        vm.prank(manager);
        vm.expectRevert("Not an operator");
        welcome.sendBonusBatch(users, pids);
    }

    /// @dev Revocation lives in the registry: one call takes the key out of every operator-gated
    ///      contract at once.
    function test_revokingTheOperatorRoleStopsPayouts() public {
        vm.prank(owner);
        managerRegistry.setOperatorStatus(operator, false);

        vm.prank(operator);
        vm.expectRevert("Not an operator");
        welcome.sendBonus(investor, pid);
    }

    // ── parameters ──

    function test_theAdminSetsTheAmountsAndNobodyElseDoes() public {
        vm.startPrank(admin);
        welcome.setBonusAmount(40e6);
        welcome.setMinInvestmentAmount(250e6);
        vm.stopPrank();

        assertEq(welcome.bonusAmount(), 40e6);
        assertEq(welcome.minInvestmentAmount(), 250e6);

        vm.startPrank(owner);
        vm.expectRevert("Not an admin");
        welcome.setBonusAmount(50e6);
        vm.expectRevert("Not an admin");
        welcome.setMinInvestmentAmount(300e6);
        vm.stopPrank();
    }

    // ── the brake ──

    /// @dev Stopping takes one key, restarting takes the multisig.
    function test_theAdminStopsPayoutsAndOnlyTheOwnerReleases() public {
        vm.prank(admin);
        welcome.setKillSwitch(true);
        assertTrue(welcome.killSwitch());

        vm.prank(operator);
        vm.expectRevert("Kill switch is active");
        welcome.sendBonus(investor, pid);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", admin));
        welcome.setKillSwitch(false);

        vm.prank(owner);
        welcome.setKillSwitch(false);

        vm.prank(operator);
        welcome.sendBonus(investor, pid);
        assertTrue(welcome.bonusClaimed(investor));
    }

    /// @dev The owner can still pull it themselves — the admin was added beside them, not instead.
    function test_theOwnerCanStillPullIt() public {
        vm.prank(owner);
        welcome.setKillSwitch(true);
        assertTrue(welcome.killSwitch());
    }

    function test_anOutsiderPressesNeitherEnd() public {
        vm.prank(attacker);
        vm.expectRevert("Not an admin");
        welcome.setKillSwitch(true);

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        welcome.setKillSwitch(false);
    }

    /// @dev Once per person, not per wallet. A replacement wallet that invests again is still the
    ///      same account, and the welcome bonus is a once-in-a-lifetime payment.
    function test_aRecoveryWalletCannotTakeTheBonusAgain() public {
        vm.prank(operator);
        welcome.sendBonus(investor, pid);
        assertTrue(welcome.isClaimed(investor));

        address recovery = makeAddr("recoveryWallet");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(investor, recovery);

        assertTrue(welcome.isClaimed(recovery), "the record follows the person, not the wallet");

        // The new wallet invests on its own, so the on-chain check the bonus makes would pass.
        uint256 second = _createProject(1_000e6, 50_000e6);
        _investAs(recovery, second, 5_000e6, address(0));

        vm.prank(operator);
        vm.expectRevert("Bonus already claimed");
        welcome.sendBonus(recovery, second);
    }

    /// @dev The investment sits under the wallet that made it, and the bonus for it lands on the
    ///      replacement: the chain decides the destination, the argument only names the person.
    function test_theBonusFollowsTheChainToTheRecoveryWallet() public {
        address recovery = makeAddr("recoveryWallet");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(investor, recovery);

        vm.prank(operator);
        welcome.sendBonus(investor, pid);

        assertEq(usdc.balanceOf(recovery), BONUS, "the recovery address got nothing");
        assertTrue(welcome.isClaimed(recovery), "and the record was still written");
    }

    /// @dev A frozen account takes no money out, and a bonus is money out.
    function test_aFrozenAccountIsRefused() public {
        vm.prank(operator);
        managerRegistry.freeze(investor);

        vm.prank(operator);
        vm.expectRevert("Account frozen");
        welcome.sendBonus(investor, pid);

        assertFalse(welcome.isClaimed(investor), "and nothing was written against them");
    }
}
