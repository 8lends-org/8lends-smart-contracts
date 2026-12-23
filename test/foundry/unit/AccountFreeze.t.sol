// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../RewardSystemLegacySetup.sol";

/// @notice Who may press the freeze, what it stops, and how it ends. The cases that matter are the
///         ones where the flag has to be read on someone other than the caller.
contract AccountFreezeTest is RewardSystemLegacySetup {
    address public support;
    address public user;

    function setUp() public override {
        super.setUp();

        support = makeAddr("support");
        user = makeAddr("user");

        vm.prank(owner);
        managerRegistry.setSupportStatus(support, true);

        usdc.mint(user, 100_000e6);
        vm.prank(user);
        usdc.approve(address(fundraise), type(uint256).max);
    }

    // ── Who may press it ──

    function test_supportAndOperatorFreeze_managerDoesNot() public {
        vm.prank(support);
        managerRegistry.freeze(user);
        assertTrue(managerRegistry.isFrozen(user));

        vm.prank(support);
        managerRegistry.unfreeze(user);

        vm.prank(operator);
        managerRegistry.freeze(user);
        assertTrue(managerRegistry.isFrozen(user));

        vm.prank(manager);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.freeze(makeAddr("other"));
    }

    /// @dev The asymmetry is the point: a stolen backend key must not be able to clear the blocks
    ///      it set off.
    function test_onlySupportLiftsAFreeze() public {
        vm.prank(operator);
        managerRegistry.freeze(user);

        vm.prank(operator);
        vm.expectRevert("ManagerRegistry: Not support");
        managerRegistry.unfreeze(user);

        vm.prank(owner);
        vm.expectRevert("ManagerRegistry: Not support");
        managerRegistry.unfreeze(user);

        vm.prank(support);
        managerRegistry.unfreeze(user);
        assertFalse(managerRegistry.isFrozen(user));
    }

    function test_supportRoleIsGrantedByOwnerOrAdmin() public {
        address admin = makeAddr("admin");
        vm.prank(owner);
        managerRegistry.setAdminStatus(admin, true);

        vm.prank(manager);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.setSupportStatus(makeAddr("s2"), true);

        vm.prank(admin);
        managerRegistry.setSupportStatus(makeAddr("s2"), true);
    }

    /// @dev A panic batch is not worth losing over one bad element.
    function test_freezeManySkipsZeroAndAlreadyFrozen() public {
        vm.prank(support);
        managerRegistry.freeze(user);

        address second = makeAddr("second");
        address[] memory who = new address[](3);
        who[0] = address(0);
        who[1] = user;
        who[2] = second;

        vm.prank(support);
        managerRegistry.freezeMany(who);

        assertTrue(managerRegistry.isFrozen(second));
        assertTrue(managerRegistry.isFrozen(user));
    }

    function test_freezeManyIsCapped() public {
        address[] memory who = new address[](201);
        vm.prank(support);
        vm.expectRevert("ManagerRegistry: Too many addresses");
        managerRegistry.freezeMany(who);
    }

    function test_freezeRejectsTheZeroAddress() public {
        vm.prank(support);
        vm.expectRevert("ManagerRegistry: Zero address");
        managerRegistry.freeze(address(0));
    }

    function test_unfreezeRefusesAnAccountThatIsNotFrozen() public {
        vm.prank(support);
        vm.expectRevert("ManagerRegistry: Not frozen");
        managerRegistry.unfreeze(user);
    }

    function test_freezeManyIsRefusedToAnOutsider() public {
        address[] memory who = new address[](1);
        who[0] = user;

        vm.prank(attacker);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.freezeMany(who);
    }

    /// @dev Both events carry the caller: an incident review has to answer who pressed it, and a
    ///      freeze is the one action a single key performs alone.
    function test_bothEventsNameWhoPressed() public {
        vm.expectEmit(true, true, false, false, address(managerRegistry));
        emit ManagerRegistry.AccountFrozen(user, support, 0);
        vm.prank(support);
        managerRegistry.freeze(user);

        vm.expectEmit(true, true, false, false, address(managerRegistry));
        emit ManagerRegistry.AccountUnfrozen(user, support);
        vm.prank(support);
        managerRegistry.unfreeze(user);
    }

    /// @dev The lift that happens inside setInvestorClaimAddress has to be visible too, or an
    ///      indexer following the events would still show the account as stopped.
    function test_theRecoveryLiftEmitsUnfrozenToo() public {
        vm.prank(support);
        managerRegistry.freeze(user);

        vm.expectEmit(true, true, false, false, address(managerRegistry));
        emit ManagerRegistry.AccountUnfrozen(user, owner);
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user, makeAddr("recovery"));
    }

    // ── What it stops in Fundraise ──

    function test_frozenInvestorCannotInvest() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);

        uint256 nonce = fundraise.userNonces(user) + 1;
        bytes memory sig = _signInvest(user, pid, 1_000e6, nonce, address(0));

        vm.prank(support);
        managerRegistry.freeze(user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSignature("AccountFrozen(address)", user));
        fundraise.investUpdateV2(pid, 1_000e6, nonce, sig, address(0));
    }

    function test_frozenInvestorCannotClaim() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);
        _investAs(user, pid, 2_000e6, address(0));
        _fundProject(pid);
        _repayFull(pid);

        vm.prank(support);
        managerRegistry.freeze(user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSignature("AccountFrozen(address)", user));
        fundraise.claim(pid, user);

        vm.prank(support);
        managerRegistry.unfreeze(user);
        vm.prank(user);
        fundraise.claim(pid, user);
    }

    /// @dev The admin is the only caller allowed to claim for someone else, so he is the one who
    ///      proves the freeze outranks that right — and the case a check written on msg.sender
    ///      would let through.
    function test_anAdminCannotClaimForAFrozenInvestor() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);
        _investAs(user, pid, 2_000e6, address(0));
        _fundProject(pid);
        _repayFull(pid);

        vm.prank(support);
        managerRegistry.freeze(user);

        // Allowed on a clean address — see Fundraise.t.sol — and refused on this one.
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("AccountFrozen(address)", user));
        fundraise.claim(pid, user);
    }

    /// @dev The freeze is read on the payout target, which is computed after the route, so an
    ///      unrouted project is turned away for the reason it actually has. Where a route exists
    ///      the target is the owner's own escrow, never a wallet: the freeze stops the money
    ///      leaving on the escrow's own way out, not landing there.
    function test_aFrozenInvestorIsTurnedAwayByTheRoutingCheck() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);

        vm.prank(support);
        managerRegistry.freeze(user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSignature("ProjectNotRouted(uint256)", pid));
        fundraise.claimForMandate(pid, user, bytes32(0));
    }

    function test_frozenInvestorCannotWithdrawBeforeFunding() public {
        uint256 pid = _createProject(5_000e6, 10_000e6);
        _investAs(user, pid, 1_000e6, address(0));

        vm.prank(support);
        managerRegistry.freeze(user);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSignature("AccountFrozen(address)", user));
        fundraise.withdrawInvestment(pid, user);
    }

    // ── How it ends ──

    /// @dev Naming a recovery address supersedes the freeze: payouts already go elsewhere, and
    ///      holding the old address only blocks what the recovery redirects.
    function test_namingARecoveryAddressLiftsTheFreeze() public {
        vm.prank(support);
        managerRegistry.freeze(user);

        address recovery = makeAddr("recovery");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user, recovery);

        assertFalse(managerRegistry.isFrozen(user));
        assertTrue(managerRegistry.isCompromised(user));
    }

    function test_aFrozenAddressIsRefusedAsTheRecoveryTarget() public {
        address recovery = makeAddr("recovery");
        vm.prank(support);
        managerRegistry.freeze(recovery);

        vm.prank(owner);
        vm.expectRevert("Claim address is frozen");
        managerRegistry.setInvestorClaimAddress(user, recovery);
    }

    /// @dev If the new wallet is stolen too, the same button has to work on it.
    function test_theLiveEndOfARecoveryChainCanBeFrozen() public {
        address recovery = makeAddr("recovery");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user, recovery);

        vm.prank(support);
        managerRegistry.freeze(recovery);
        assertTrue(managerRegistry.isFrozen(recovery));
    }

    // ── What it stops in the reward contracts ──

    /// @dev Every claim in RewardSystem funnels through three internals, so the flag is read once
    ///      per payout path rather than once per entry point. The user's own door first.
    function test_frozenUserCannotClaimRewardSystemVesting() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);
        _investAs(user, pid, 2_000e6, address(0));
        _seedVesting(user, pid, 10_000e18);
        _fundProject(pid);

        vm.warp(block.timestamp + 5 weeks);

        vm.prank(support);
        managerRegistry.freeze(user);

        vm.prank(user);
        vm.expectRevert("Account frozen");
        rewardSystem.claimVestingTokensForProject(pid);

        vm.prank(support);
        managerRegistry.unfreeze(user);
        vm.prank(user);
        rewardSystem.claimVestingTokensForProject(pid);
        assertGt(token.balanceOf(user), 0, "the lift has to let the claim through");
    }

    /// @dev The support button is the one a check on msg.sender would let through: the admin is
    ///      not frozen, the user is, and the money is the user's.
    function test_anAdminCannotSendAFrozenUsersVesting() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);
        _investAs(user, pid, 2_000e6, address(0));
        _seedVesting(user, pid, 10_000e18);
        _fundProject(pid);

        vm.warp(block.timestamp + 5 weeks);

        vm.prank(support);
        managerRegistry.freeze(user);

        vm.prank(admin);
        vm.expectRevert("Account frozen");
        rewardSystem.sendVestingTokensForProjectToUser(user, pid);
    }

    /// @dev The inviter's USDC is a separate path with its own internal, and it is read on the
    ///      inviter — whose money it is — not on the investor who earned it for them.
    function test_aFrozenInviterCannotTakeTheReferralUsdc() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);
        _investAs(user, pid, 2_000e6, inviter);
        _fundProject(pid);

        vm.prank(support);
        managerRegistry.freeze(inviter);

        vm.prank(inviter);
        vm.expectRevert("Account frozen");
        rewardSystem.claimUSDCForProject(pid);

        vm.prank(admin);
        vm.expectRevert("Account frozen");
        rewardSystem.sendUSDCForProjectToUser(inviter, pid);
    }

    /// @dev Rewards2 pays on its own schedule and has to refuse the same way. The fixture puts
    ///      the cutover at the very beginning, so what a holder is owed here is the USDC half.
    function test_frozenUserCannotClaimRewards2() public {
        _seedRewards2(user, 10_000e18);
        vm.warp(block.timestamp + 5 weeks);

        vm.prank(support);
        managerRegistry.freeze(user);

        vm.prank(user);
        vm.expectRevert("Account frozen");
        rewards2.claimUsdc();

        vm.prank(support);
        managerRegistry.unfreeze(user);
        uint256 before = usdc.balanceOf(user);
        vm.prank(user);
        rewards2.claimUsdc();
        assertGt(usdc.balanceOf(user), before, "the lift has to let the claim through");
    }

    /// @dev The batches skip whoever they cannot pay rather than reverting, and a freeze is one
    ///      more reason they cannot: the frozen holder keeps the vesting, the other one is paid.
    function test_theRewards2BatchSkipsAFrozenUserAndPaysTheRest() public {
        address other = makeAddr("otherHolder");
        _seedRewards2(user, 10_000e18);
        _seedRewards2(other, 10_000e18);

        vm.warp(block.timestamp + 5 weeks);

        vm.prank(support);
        managerRegistry.freeze(user);

        address[] memory users = new address[](2);
        users[0] = user;
        users[1] = other;

        uint256 frozenBefore = usdc.balanceOf(user);

        vm.prank(admin);
        rewards2.claimUsdcBatch(users);

        assertEq(usdc.balanceOf(user), frozenBefore, "the frozen holder was paid");
        assertGt(usdc.balanceOf(other), 0, "and the batch stopped on them instead of going on");
        (, uint256 claimed,,) = rewards2.vestings(user, 0);
        assertEq(claimed, 0, "a skipped holder must keep the vesting");
    }

    /// @dev The flag is read on the address the money reaches, so a recovery lifts the block even
    ///      while the old wallet stays flagged — the chain, not the freeze, decides where it goes.
    function test_aRecoveryAddressIsPaidThoughTheOldWalletWasFrozen() public {
        uint256 pid = _createProject(1_000e6, 10_000e6);
        _investAs(user, pid, 2_000e6, address(0));
        _seedVesting(user, pid, 10_000e18);
        _fundProject(pid);

        vm.warp(block.timestamp + 5 weeks);

        vm.prank(support);
        managerRegistry.freeze(user);

        address recovery = makeAddr("recoveryWallet");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user, recovery);

        vm.prank(admin);
        rewardSystem.sendVestingTokensForProjectToUser(user, pid);
        assertGt(token.balanceOf(recovery), 0, "the payout must follow the chain");
    }

    /// @dev A Rewards2 grant with the money and the rate behind it, which is what a claim needs.
    function _seedRewards2(address _user, uint256 _amount) internal {
        address[] memory users = new address[](1);
        users[0] = _user;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = _amount;

        vm.startPrank(owner);
        rewards2.seedVestings(users, amounts);
        usdc.mint(address(rewards2), 1_000_000e6);
        vm.stopPrank();

        if (rewards2.redemptionRate() == 0) {
            vm.prank(admin);
            rewards2.setRedemptionRate(20_000);
        }
    }
}
