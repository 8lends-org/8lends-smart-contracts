// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../ReferralsSetup.sol";
import {Referrals} from "../../../contracts/core/Referrals.sol";

/// @dev Accruals and bindings made in RewardSystem before Fundraise was switched to Referrals,
///      replayed into RewardSystem alone, then moved by its owner.
contract ReferralsMigrationTest is ReferralsSetup {
    /// RewardSystem's rate in the fixture: 6%.
    uint256 internal constant LEGACY_BONUS = 60e6;
    uint256 internal constant LEGACY_INVESTMENT = 1_000e6;

    // ── Helpers ──

    function _legacyInvest(address _user, address _inviter, uint256 _pid) internal {
        vm.prank(address(fundraise));
        rewardSystem.recordInvestment(_user, LEGACY_INVESTMENT, _inviter, _pid, address(usdc));
    }

    function _legacyActivate(uint256 _pid) internal {
        vm.prank(address(fundraise));
        rewardSystem.activateProjectRewards(_pid, 0, 0);
    }

    function _migrate(address _inviter, uint256 _pid) internal {
        address[] memory inviters = new address[](1);
        uint256[] memory pids = new uint256[](1);
        inviters[0] = _inviter;
        pids[0] = _pid;
        vm.prank(owner);
        rewardSystem.migrateReferrals(address(referrals), inviters, pids);
    }

    function _migrateBinding(address _user) internal {
        address[] memory users = new address[](1);
        users[0] = _user;
        vm.prank(owner);
        rewardSystem.migrateBindings(address(referrals), users);
    }

    function _legacyOwed(address _inviter, uint256 _pid) internal view returns (uint256 amount) {
        (amount,,,,) = rewardSystem.getProjectRewards(_inviter, _pid);
    }

    function _owed(address _inviter, uint256 _pid) internal view returns (uint256 amount) {
        (amount,) = referrals.getProjectRewards(_inviter, _pid);
    }

    /// @dev A project the fixture can fund: no inviter on the investment, so Referrals accrues nothing.
    function _openProject() internal returns (uint256 pid) {
        pid = _project();
        _investAs(investor2, pid, 10_000e6, address(0));
    }

    // ── migrateReferrals ──

    function test_migrate_activatedProject_movesAccrualWithUSDC() public {
        uint256 pid = 7;
        _legacyInvest(investor, inviter, pid);
        _legacyActivate(pid);
        uint256 activatedAt = rewardSystem.projectVestingStartTime(pid);
        vm.warp(_now() + 1 days);
        uint256 legacyBalance = usdc.balanceOf(address(rewardSystem));
        uint256 balance = usdc.balanceOf(address(referrals));

        vm.expectEmit(address(referrals));
        emit IReferrals.Migrated(inviter, pid, LEGACY_BONUS);
        _migrate(inviter, pid);

        assertEq(_legacyOwed(inviter, pid), 0);
        assertEq(_owed(inviter, pid), LEGACY_BONUS);
        assertEq(referrals.projectAccrued(pid), LEGACY_BONUS);
        assertEq(referrals.projectActivatedAt(pid), activatedAt, "RewardSystem's activation time");
        assertEq(usdc.balanceOf(address(rewardSystem)), legacyBalance - LEGACY_BONUS);
        assertEq(usdc.balanceOf(address(referrals)), balance + LEGACY_BONUS);

        vm.prank(inviter);
        referrals.claimUSDCForProject(pid);
        assertEq(usdc.balanceOf(inviter), LEGACY_BONUS);
    }

    function test_migrate_openProject_platformFeePaysOnTransfer() public {
        uint256 pid = _openProject();
        _legacyInvest(investor, inviter, pid);
        uint256 legacyBalance = usdc.balanceOf(address(rewardSystem));
        uint256 balance = usdc.balanceOf(address(referrals));

        _migrate(inviter, pid);

        assertEq(usdc.balanceOf(address(rewardSystem)), legacyBalance, "no USDC for a project open on both sides");
        assertEq(usdc.balanceOf(address(referrals)), balance);
        assertEq(referrals.projectAccrued(pid), LEGACY_BONUS);
        assertEq(referrals.projectActivatedAt(pid), 0);

        _fundProject(pid);
        assertEq(usdc.balanceOf(address(referrals)), balance + LEGACY_BONUS, "the fee paid for it");

        vm.prank(inviter);
        referrals.claimUSDCForProject(pid);
        assertEq(usdc.balanceOf(inviter), LEGACY_BONUS);
    }

    /// @dev The pool left after the switch and before the migration: the fee has already been paid
    ///      without this accrual, so RewardSystem sends it.
    function test_migrate_projectActivatedOnlyInReferrals_movesUSDC() public {
        uint256 pid = _openProject();
        _legacyInvest(investor, inviter, pid);
        _fundProject(pid);
        uint256 legacyBalance = usdc.balanceOf(address(rewardSystem));

        _migrate(inviter, pid);

        assertEq(usdc.balanceOf(address(rewardSystem)), legacyBalance - LEGACY_BONUS);
        vm.prank(inviter);
        referrals.claimUSDCForProject(pid);
        assertEq(usdc.balanceOf(inviter), LEGACY_BONUS);
    }

    function test_migrate_keepsActivationAlreadyInReferrals() public {
        uint256 pid = _openProject();
        _legacyInvest(investor, inviter, pid);
        _legacyActivate(pid);
        vm.warp(_now() + 1 days);
        _fundProject(pid);
        uint256 activatedAt = referrals.projectActivatedAt(pid);

        _migrate(inviter, pid);

        assertEq(referrals.projectActivatedAt(pid), activatedAt);
    }

    function test_migrate_claimedOrMovedPair_movesNothing() public {
        uint256 pid = 7;
        _legacyInvest(investor, inviter, pid);
        _legacyInvest(investor2, investor, pid);
        _legacyActivate(pid);

        vm.prank(investor);
        rewardSystem.claimUSDCForProject(pid);
        _migrate(inviter, pid);

        uint256 legacyBalance = usdc.balanceOf(address(rewardSystem));
        vm.recordLogs();
        _migrate(investor, pid);
        _migrate(inviter, pid);

        assertEq(usdc.balanceOf(address(rewardSystem)), legacyBalance);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(_owed(investor, pid), 0);
        assertEq(_owed(inviter, pid), LEGACY_BONUS);
    }

    function test_migrate_leavesVesting() public {
        uint256 pid = 7;
        _seedVesting(inviter, pid, 1_000e18);
        _legacyInvest(investor, inviter, pid);
        (, uint256 tokensBefore, uint256 claimedBefore) = rewardSystem.projectReferrals(inviter, pid);
        assertGt(tokensBefore, 0);

        _migrate(inviter, pid);

        (uint256 usdcAfter, uint256 tokensAfter, uint256 claimedAfter) = rewardSystem.projectReferrals(inviter, pid);
        assertEq(usdcAfter, 0);
        assertEq(tokensAfter, tokensBefore);
        assertEq(claimedAfter, claimedBefore);
    }

    function test_migrate_onlyOwner() public {
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", manager));
        vm.prank(manager);
        rewardSystem.migrateReferrals(address(referrals), new address[](0), new uint256[](0));

        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", manager));
        vm.prank(manager);
        rewardSystem.migrateBindings(address(referrals), new address[](0));
    }

    function test_imports_onlyRewardSystem() public {
        vm.expectRevert(Referrals.NotRewardSystem.selector);
        vm.prank(owner);
        referrals.importInvestorAccruals(new address[](0), new uint256[](0), new uint256[](0), new uint256[](0));

        vm.expectRevert(Referrals.NotRewardSystem.selector);
        vm.prank(owner);
        referrals.importBindings(new address[](0), new address[](0));
    }

    /// @dev One call over an activated project, an open one and a repeated pair: USDC goes for the
    ///      activated project alone, every accrual lands once.
    function test_migrate_mixedBatch_sendsUSDCForActivatedOnly() public {
        uint256 activated = 7;
        uint256 open = _openProject();
        _legacyInvest(investor, inviter, activated);
        _legacyInvest(investor2, inviter, open);
        _legacyActivate(activated);
        uint256 legacyBalance = usdc.balanceOf(address(rewardSystem));

        address[] memory inviters = new address[](3);
        uint256[] memory pids = new uint256[](3);
        (inviters[0], pids[0]) = (inviter, activated);
        (inviters[1], pids[1]) = (inviter, open);
        (inviters[2], pids[2]) = (inviter, activated);
        vm.prank(owner);
        rewardSystem.migrateReferrals(address(referrals), inviters, pids);

        assertEq(usdc.balanceOf(address(rewardSystem)), legacyBalance - LEGACY_BONUS);
        assertEq(_owed(inviter, activated), LEGACY_BONUS);
        assertEq(_owed(inviter, open), LEGACY_BONUS);
        assertEq(referrals.projectAccrued(activated), LEGACY_BONUS);
        assertEq(referrals.projectAccrued(open), LEGACY_BONUS);
    }

    function test_migrate_lengthMismatch_reverts() public {
        vm.expectRevert("Length mismatch");
        vm.prank(owner);
        rewardSystem.migrateReferrals(address(referrals), new address[](1), new uint256[](2));
    }

    function test_constructor_rejectsZeroRewardSystem() public {
        vm.expectRevert(Referrals.ZeroAddress.selector);
        new Referrals(address(0));
    }

    // ── migrateBindings ──

    /// @dev A user who invested before the switch stays an investor referral of an inviter who
    ///      becomes a partner.
    function test_migrateBindings_bindsAsInvestorReferral() public {
        address newPartner = makeAddr("newPartner");
        _legacyInvest(investor, newPartner, 7);

        vm.expectEmit(address(referrals));
        emit IReferrals.BindingMigrated(investor, newPartner);
        _migrateBinding(investor);
        vm.prank(manager);
        referrals.addPartner(newPartner, PARTNER_RATE);

        (address bound, IReferrals.Kind kind) = referrals.inviterOf(investor);
        assertEq(bound, newPartner);
        assertEq(uint8(kind), uint8(IReferrals.Kind.Investor));

        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, newPartner);
        assertEq(_owed(newPartner, pid), 10_000e6 * INVESTOR_RATE / 1e6);
        assertEq(_payable(newPartner, pid), 0);
    }

    function test_migrateBindings_skipsBoundAndUnbound() public {
        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, partner);
        _legacyInvest(investor, inviter, 7);

        vm.recordLogs();
        address[] memory users = new address[](2);
        users[0] = investor;
        users[1] = investor2;
        vm.prank(owner);
        rewardSystem.migrateBindings(address(referrals), users);

        assertEq(vm.getRecordedLogs().length, 0);
        (address bound, IReferrals.Kind kind) = referrals.inviterOf(investor);
        assertEq(bound, partner);
        assertEq(uint8(kind), uint8(IReferrals.Kind.Partner));
        (bound,) = referrals.inviterOf(investor2);
        assertEq(bound, address(0));
    }
}
