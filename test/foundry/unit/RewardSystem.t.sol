// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {MockOracle} from "../../../contracts/mocks/MockOracle.sol";

contract RewardSystemTest is Setup {
    uint256 pid;

    function setUp() public override {
        super.setUp();
        pid = _createProject(20_000e6, 40_000e6);
    }

    /// @dev Vesting is redeemed for USDC at $0.02, so a claim needs the rate written first.
    function _setRate() internal {
        vm.prank(owner);
        rewardSystem.setRedemptionRate(20_000);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  recordInvestment
    // ═══════════════════════════════════════════════════════════════

    function test_recordInvestment_accruesNoTokenRewards() public {
        _investAs(investor, pid, 25_000e6, inviter);

        (,uint256 totalTokens,,,) = rewardSystem.getProjectRewards(investor, pid);
        assertEq(totalTokens, 0, "Token cashback is off: investing must not accrue tokens");
    }

    function test_recordInvestment_calculatesReferralRewards() public {
        _investAs(investor, pid, 25_000e6, inviter);

        // referralPercentage = 6% → inviter gets 1500 USDC
        (uint256 inviterUSDC,,,,) = rewardSystem.getProjectRewards(inviter, pid);
        assertEq(inviterUSDC, 1_500e6, "Inviter USDC reward incorrect");
    }


    // ═══════════════════════════════════════════════════════════════
    //        ORACLE FAILURE BLOCKS INVEST
    // ═══════════════════════════════════════════════════════════════


    // ═══════════════════════════════════════════════════════════════
    //                      VESTING SCHEDULE
    // ═══════════════════════════════════════════════════════════════

    function test_vesting_firstWeekImmediateUnlock() public {
        _investAs(investor, pid, 25_000e6, inviter);
        _fundProject(pid); // activates vesting

        // Week 0: 2.5% immediately unlocked (weeksPassed=0, weeksUnlocked=1)
        (,, uint256 claimable,,) = rewardSystem.getVestingInfoForProject(investor, pid);
        (,uint256 totalTokens,,,) = rewardSystem.getProjectRewards(investor, pid);

        // 2.5% = 25000/1000000
        uint256 expected = (totalTokens * 1 * 25_000) / 1_000_000;
        assertEq(claimable, expected, "Week 0 should unlock 2.5%");
    }

    function test_vesting_afterFullPeriod_getsAll() public {
        _investAs(investor, pid, 25_000e6, inviter);
        _fundProject(pid);

        // Warp 40+ weeks
        vm.warp(block.timestamp + 41 weeks);

        (,, uint256 claimable,,) = rewardSystem.getVestingInfoForProject(investor, pid);
        (,uint256 totalTokens,,,) = rewardSystem.getProjectRewards(investor, pid);

        assertEq(claimable, totalTokens, "After full vesting, should get all tokens");
    }


    // ═══════════════════════════════════════════════════════════════
    //              USDC REWARD CLAIMS
    // ═══════════════════════════════════════════════════════════════

    function test_claimUSDC_transfersRewards() public {
        _investAs(investor, pid, 25_000e6, inviter);
        _fundProject(pid);

        // Inviter has USDC rewards
        uint256 balBefore = usdc.balanceOf(inviter);
        vm.prank(inviter);
        rewardSystem.claimUSDCForProject(pid);
        uint256 received = usdc.balanceOf(inviter) - balBefore;

        // 6% of 25,000 = 1,500 USDC
        assertEq(received, 1_500e6, "Inviter should receive 6% referral");
    }

    function test_claimUSDC_zeroesOutBalance() public {
        _investAs(investor, pid, 25_000e6, inviter);
        _fundProject(pid);

        vm.prank(inviter);
        rewardSystem.claimUSDCForProject(pid);

        // Second claim should fail
        vm.prank(inviter);
        vm.expectRevert("No USDC rewards for this project");
        rewardSystem.claimUSDCForProject(pid);
    }

    // ═══════════════════════════════════════════════════════════════
    //          VULNERABILITY #7: POOL STATUS TOGGLE
    // ═══════════════════════════════════════════════════════════════

    /// @dev Claims pay USDC and pass no gate. The toggle survives where the token still moves:
    ///      distributeVestingTokens, which has to get past the transfer gate to seed a user.
    function test_poolStatusToggle_onDistribution() public {
        assertFalse(managerRegistry.pools(investor));

        _seedVesting(investor, pid, 150_000e18);

        assertFalse(managerRegistry.pools(investor), "Pool status should be reset after distribution");
    }

    // ═══════════════════════════════════════════════════════════════
    //                   BATCH OPERATIONS
    // ═══════════════════════════════════════════════════════════════

    function test_claimTokensBatch_multipleProjects() public {
        uint256 pid2 = _createProject(10_000e6, 30_000e6);

        _investAs(investor, pid, 25_000e6, inviter);
        _investAs(investor, pid2, 15_000e6, inviter);
        _seedVesting(investor, pid, 150_000e18);
        _seedVesting(investor, pid2, 90_000e18);

        _fundProject(pid);
        _fundProject(pid2);

        vm.warp(block.timestamp + 5 weeks);

        uint256[] memory pids = new uint256[](2);
        pids[0] = pid;
        pids[1] = pid2;

        _setRate();
        uint256 balBefore = usdc.balanceOf(investor);
        vm.prank(investor);
        rewardSystem.claimVestingUsdcForProjectBatch(pids);

        assertGt(usdc.balanceOf(investor) - balBefore, 0, "Should receive USDC from both projects");
        assertEq(token.balanceOf(investor), 0, "no tokens must move");
    }

    // ═══════════════════════════════════════════════════════════════
    //                  PARAMETER VALIDATION
    // ═══════════════════════════════════════════════════════════════

    function test_setParameters_onlyManager() public {
        vm.prank(attacker);
        vm.expectRevert("Not a manager");
        rewardSystem.setParameters(60_000, 25_000, 40);
    }

    function test_claimBeforeActivation_reverts() public {
        // Invest but don't fund (no activation)
        _investAs(investor, pid, 25_000e6, inviter);

        vm.prank(investor);
        vm.expectRevert("Project rewards not activated");
        rewardSystem.claimVestingUsdcForProject(pid);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  distributeVestingTokens
    // ═══════════════════════════════════════════════════════════════

    function _oneUser(address user, uint256 amount, uint256 projectId)
        internal
        pure
        returns (address[] memory users, uint256[] memory amounts, uint256[] memory projectIds)
    {
        users = new address[](1);
        amounts = new uint256[](1);
        projectIds = new uint256[](1);
        users[0] = user;
        amounts[0] = amount;
        projectIds[0] = projectId;
    }

    function test_distributeVestingTokens_addsToExistingRewards() public {
        _investAs(investor, pid, 25_000e6, inviter);
        (, uint256 before,,,) = rewardSystem.getProjectRewards(investor, pid);
        uint256 poolBefore = rewardSystem.rewardTokensAmount(pid);

        (address[] memory u, uint256[] memory a, uint256[] memory p) = _oneUser(investor, 1_000e18, pid);
        vm.prank(owner);
        rewardSystem.distributeVestingTokens(u, a, p);

        // Credited on top of what the investment already earned, not replacing it
        (, uint256 afterTotal,,,) = rewardSystem.getProjectRewards(investor, pid);
        assertEq(afterTotal, before + 1_000e18, "reward not added to the user");
        // The project's claimable pool grows by the same amount, so activation mints for it
        assertEq(rewardSystem.rewardTokensAmount(pid), poolBefore + 1_000e18, "project pool not updated");
    }

    function test_distributeVestingTokens_worksWithoutPriorInvestment() public {
        // No investment: the grant stands on its own, which is the point of a manual distribution
        (address[] memory u, uint256[] memory a, uint256[] memory p) = _oneUser(investor2, 500e18, pid);
        vm.prank(owner);
        rewardSystem.distributeVestingTokens(u, a, p);

        (, uint256 total,,,) = rewardSystem.getProjectRewards(investor2, pid);
        assertEq(total, 500e18, "grant not recorded");
    }

    function test_distributeVestingTokens_creditsEachEntrySeparately() public {
        uint256 otherPid = _createProject(1_000e6, 10_000e6);

        address[] memory u = new address[](3);
        uint256[] memory a = new uint256[](3);
        uint256[] memory p = new uint256[](3);
        // Same user twice on one project, to prove the amounts accumulate rather than overwrite
        u[0] = investor;  a[0] = 100e18; p[0] = pid;
        u[1] = investor;  a[1] = 200e18; p[1] = pid;
        u[2] = investor2; a[2] = 300e18; p[2] = otherPid;

        vm.prank(owner);
        rewardSystem.distributeVestingTokens(u, a, p);

        (, uint256 firstUser,,,) = rewardSystem.getProjectRewards(investor, pid);
        (, uint256 secondUser,,,) = rewardSystem.getProjectRewards(investor2, otherPid);
        assertEq(firstUser, 300e18, "repeated entries must accumulate");
        assertEq(secondUser, 300e18, "second user credited on the wrong project");
        assertEq(rewardSystem.rewardTokensAmount(pid), 300e18, "first project pool wrong");
        assertEq(rewardSystem.rewardTokensAmount(otherPid), 300e18, "second project pool wrong");
    }

    function test_distributeVestingTokens_revert_notOwner() public {
        (address[] memory u, uint256[] memory a, uint256[] memory p) = _oneUser(investor, 1e18, pid);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        rewardSystem.distributeVestingTokens(u, a, p);
    }

    function test_distributeVestingTokens_revert_amountsLengthMismatch() public {
        address[] memory u = new address[](2);
        uint256[] memory a = new uint256[](1);
        uint256[] memory p = new uint256[](2);
        u[0] = investor; u[1] = investor2;
        a[0] = 1e18;
        p[0] = pid; p[1] = pid;

        vm.prank(owner);
        vm.expectRevert("Users and amounts length mismatch");
        rewardSystem.distributeVestingTokens(u, a, p);
    }

    function test_distributeVestingTokens_revert_projectIdsLengthMismatch() public {
        address[] memory u = new address[](2);
        uint256[] memory a = new uint256[](2);
        uint256[] memory p = new uint256[](1);
        u[0] = investor; u[1] = investor2;
        a[0] = 1e18; a[1] = 2e18;
        p[0] = pid;

        vm.prank(owner);
        vm.expectRevert("Users and projectIds length mismatch");
        rewardSystem.distributeVestingTokens(u, a, p);
    }

    function test_distributeVestingTokens_revert_emptyArrays() public {
        vm.prank(owner);
        vm.expectRevert("Empty arrays");
        rewardSystem.distributeVestingTokens(new address[](0), new uint256[](0), new uint256[](0));
    }

    function test_distributeVestingTokens_revert_zeroUser() public {
        (address[] memory u, uint256[] memory a, uint256[] memory p) = _oneUser(address(0), 1e18, pid);
        vm.prank(owner);
        vm.expectRevert("Invalid user address");
        rewardSystem.distributeVestingTokens(u, a, p);
    }

    function test_distributeVestingTokens_revert_zeroAmount() public {
        (address[] memory u, uint256[] memory a, uint256[] memory p) = _oneUser(investor, 0, pid);
        vm.prank(owner);
        vm.expectRevert("Invalid amount");
        rewardSystem.distributeVestingTokens(u, a, p);
    }

    function test_distributeVestingTokens_revert_partialBatchRollsBack() public {
        // Second entry is invalid, so the first must not stick either
        address[] memory u = new address[](2);
        uint256[] memory a = new uint256[](2);
        uint256[] memory p = new uint256[](2);
        u[0] = investor;  a[0] = 100e18; p[0] = pid;
        u[1] = address(0); a[1] = 200e18; p[1] = pid;

        vm.prank(owner);
        vm.expectRevert("Invalid user address");
        rewardSystem.distributeVestingTokens(u, a, p);

        (, uint256 total,,,) = rewardSystem.getProjectRewards(investor, pid);
        assertEq(total, 0, "a rejected batch must not credit anyone");
    }

    // ── boundaries ──────────────────────────────────────────────────────────────

    /// @dev Every percentage band in setParameters is inclusive at both ends. Checked on the
    ///      referral percentage, the one band the narrowed setter still carries.
    function test_setParameters_acceptsBothEndsOfTheReferralBand() public {
        vm.startPrank(manager);
        rewardSystem.setParameters(1_000, 25_000, 40);
        assertEq(rewardSystem.referralPercentage(), 1_000, "the lower end was refused");

        rewardSystem.setParameters(1_000_000, 25_000, 40);
        assertEq(rewardSystem.referralPercentage(), 1_000_000, "the upper end was refused");

        vm.expectRevert("Referral percentage must be between 1000 and 1000000");
        rewardSystem.setParameters(999, 25_000, 40);
        vm.stopPrank();
    }

    /// @dev An empty batch is refused rather than quietly doing nothing — a manager who passed the
    ///      wrong slice should hear about it.
    function test_sendUSDCForProjectToUserBatch_refusesEmptyArrays() public {
        vm.prank(manager);
        vm.expectRevert("Empty arrays");
        rewardSystem.sendUSDCForProjectToUserBatch(new address[](0), new uint256[](0));
    }

    /// @dev claimUSDCForProjectBatch had no test at all: its loop walks the caller's project ids
    ///      and pays each. One id is enough to make the walk observable.
    function test_claimUSDCForProjectBatch_paysEachProject() public {
        _investAs(investor, pid, 25_000e6, inviter);
        _fundProject(pid);

        uint256[] memory pids = new uint256[](1);
        pids[0] = pid;

        uint256 before = usdc.balanceOf(inviter);
        vm.prank(inviter);
        rewardSystem.claimUSDCForProjectBatch(pids);

        assertGt(usdc.balanceOf(inviter) - before, 0, "the batch claim paid nothing");
    }

    /// @dev The project-count ceiling is inclusive, on the view the rewards screen reads. Asked
    ///      about the inviter: token cashback is off, so the investor's own side is always zero
    ///      and would pass the assertion without the ceiling working at all.
    function test_getProjectsRewardsTotal_acceptsExactlyTheCeiling() public {
        _investAs(investor, pid, 25_000e6, inviter);
        _fundProject(pid);

        uint256[] memory atCeiling = new uint256[](500);
        for (uint256 i = 0; i < 500; i++) atCeiling[i] = pid;
        (uint256 totalUSDC,,,) = rewardSystem.getProjectsRewardsTotal(inviter, atCeiling);
        assertGt(totalUSDC, 0, "the ceiling-sized request returned nothing");

        uint256[] memory tooMany = new uint256[](501);
        for (uint256 i = 0; i < 501; i++) tooMany[i] = pid;
        vm.expectRevert("Too many projects");
        rewardSystem.getProjectsRewardsTotal(inviter, tooMany);
    }
}
