// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../ReferralsSetup.sol";
import {Referrals} from "../../../contracts/core/Referrals.sol";
import {Fundraise} from "../../../contracts/core/Fundraise.sol";

contract ReferralsTest is ReferralsSetup {
    address referralA;
    address referralB;

    function setUp() public override {
        super.setUp();
        referralA = makeAddr("referralA");
        referralB = makeAddr("referralB");
    }

    // ── Binding ──

    function test_investorBinding_accruesInvestorRate() public {
        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, inviter);

        (address bound, IReferrals.Kind kind) = referrals.inviterOf(investor);
        assertEq(bound, inviter);
        assertEq(uint8(kind), uint8(IReferrals.Kind.Investor));
        (uint256 owed, bool activated) = referrals.getProjectRewards(inviter, pid);
        assertEq(owed, 400e6);
        assertFalse(activated);
    }

    function test_partnerBinding_accruesPartnerRate() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);

        (, IReferrals.Kind kind) = referrals.inviterOf(referralA);
        assertEq(uint8(kind), uint8(IReferrals.Kind.Partner));
        assertEq(_accrued(partner, pid, referralA), 100e6);
        assertEq(_payable(partner, pid), 100e6);
        (uint256 investorSide,) = referrals.getProjectRewards(partner, pid);
        assertEq(investorSide, 0, "a partner referral never accrues on the investor side while the partner stands");
    }

    function test_binding_isNeverRebound() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 1_000e6, partner);
        _investAs(referralA, pid, 1_000e6, inviter);

        assertEq(referrals.getUserInfo(referralA), partner);
        (uint256 investorSide,) = referrals.getProjectRewards(inviter, pid);
        assertEq(investorSide, 0, "an inviter that does not match the binding earns nothing");
        assertEq(_accrued(partner, pid, referralA), 10e6);
    }

    function test_rateChange_appliesToLaterInvestmentsOnly() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        vm.prank(manager);
        referrals.setPartnerRate(partner, 5_000);
        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_accrued(partner, pid, referralA), 150e6);
    }

    // ── Investor payouts ──

    function test_claim_revertsUntilActivated_thenPays() public {
        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, inviter);

        vm.prank(inviter);
        vm.expectRevert(abi.encodeWithSelector(Referrals.ClaimRefused.selector, IReferrals.SkipReason.NotActivated));
        referrals.claimUSDCForProject(pid);

        _fundProject(pid);
        vm.prank(inviter);
        referrals.claimUSDCForProject(pid);
        assertEq(usdc.balanceOf(inviter), 400e6);

        vm.prank(inviter);
        vm.expectRevert(abi.encodeWithSelector(Referrals.ClaimRefused.selector, IReferrals.SkipReason.NothingToPay));
        referrals.claimUSDCForProject(pid);
    }

    function test_claimBatch_isAllOrNothing() public {
        uint256 funded = _project();
        uint256 open = _project();
        _investAs(investor, funded, 10_000e6, inviter);
        _investAs(investor, open, 1_000e6, inviter);
        _fundProject(funded);

        uint256[] memory pids = new uint256[](2);
        pids[0] = funded;
        pids[1] = open;
        vm.prank(inviter);
        vm.expectRevert(abi.encodeWithSelector(Referrals.ClaimRefused.selector, IReferrals.SkipReason.NotActivated));
        referrals.claimUSDCForProjectBatch(pids);
        (uint256 owed,) = referrals.getProjectRewards(inviter, funded);
        assertEq(owed, 400e6);
    }

    function test_payInvestors_skipsAndPaysTheRest() public {
        uint256 funded = _project();
        uint256 open = _project();
        address frozen = makeAddr("frozenInviter");
        _investAs(investor, funded, 10_000e6, inviter);
        _investAs(investor2, funded, 10_000e6, frozen);
        _investAs(investor, open, 1_000e6, inviter);
        _fundProject(funded);
        vm.prank(frozen);
        managerRegistry.freeze(frozen);

        address[] memory inviters = new address[](4);
        uint256[] memory pids = new uint256[](4);
        (inviters[0], pids[0]) = (inviter, open);
        (inviters[1], pids[1]) = (frozen, funded);
        (inviters[2], pids[2]) = (inviter, funded);
        (inviters[3], pids[3]) = (inviter, funded);

        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.InvestorPaymentSkipped(inviter, open, IReferrals.SkipReason.NotActivated);
        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.InvestorPaymentSkipped(frozen, funded, IReferrals.SkipReason.Frozen);
        vm.expectEmit(true, false, false, true, address(referrals));
        emit IReferrals.BonusUSDCClaimed(inviter, 400e6, funded);
        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.InvestorPaymentSkipped(inviter, funded, IReferrals.SkipReason.NothingToPay);
        vm.prank(admin);
        referrals.payInvestors(inviters, pids);
        assertEq(usdc.balanceOf(inviter), 400e6);
    }

    function test_payInvestors_skipsOnShortBalance() public {
        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, inviter);
        _fundProject(pid);
        _drainReferrals();

        address[] memory inviters = new address[](1);
        uint256[] memory pids = new uint256[](1);
        (inviters[0], pids[0]) = (inviter, pid);
        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.InvestorPaymentSkipped(inviter, pid, IReferrals.SkipReason.InsufficientBalance);
        vm.prank(admin);
        referrals.payInvestors(inviters, pids);
    }

    // ── Partner payouts ──

    function test_payPartners_paysOnceAndSkipsRepeat() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        _investAs(referralB, pid, 20_000e6, partner);
        _fundProject(pid);

        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner), 300e6);
        assertEq(_payable(partner, pid), 0);
        assertEq(_accrued(partner, pid, referralA), 0, "a paid triple counts as zero");

        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.PartnerPaymentSkipped(partner, pid, IReferrals.SkipReason.NothingToPay);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner), 300e6);
    }

    function test_payPartners_skipReasons() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);

        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.PartnerPaymentSkipped(partner, pid, IReferrals.SkipReason.NotActivated);
        _payOne(partner, pid);

        _fundProject(pid);
        vm.prank(manager);
        referrals.setPartnerStatus(partner, IReferrals.AccrualStatus.Paused);
        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.PartnerPaymentSkipped(partner, pid, IReferrals.SkipReason.PartnerPaused);
        _payOne(partner, pid);

        vm.startPrank(manager);
        referrals.setPartnerStatus(partner, IReferrals.AccrualStatus.Active);
        referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Paused);
        vm.stopPrank();
        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.PartnerPaymentSkipped(partner, pid, IReferrals.SkipReason.PayoutPaused);
        _payOne(partner, pid);

        vm.prank(manager);
        referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Active);
        vm.prank(partner);
        managerRegistry.freeze(partner);
        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.PartnerPaymentSkipped(partner, pid, IReferrals.SkipReason.Frozen);
        _payOne(partner, pid);

        assertEq(_payable(partner, pid), 100e6, "skipped pairs keep what they owe");
    }

    function test_payPartners_skipsOnShortBalance() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        _fundProject(pid);
        _drainReferrals();
        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.PartnerPaymentSkipped(partner, pid, IReferrals.SkipReason.InsufficientBalance);
        _payOne(partner, pid);
    }

    function _drainReferrals() internal {
        uint256 balance = usdc.balanceOf(address(referrals));
        vm.prank(owner);
        referrals.withdraw(address(usdc), balance, owner);
    }

    // ── Funding from the platform fee ──

    /// @dev PLATFORM_FEE is 3% of the pool and the fixture's vault takes nothing, so the fee is
    ///      what Referrals and Treasury share.
    /// @dev Both programmes on a 20 000 pool: 100 at the partner's 1% and 400 at the investor's 4%,
    ///      against a 600 fee.
    function test_funding_paysAccruedFromFee_restToTreasury() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        _investAs(investor, pid, 10_000e6, inviter);
        uint256 referralsBefore = usdc.balanceOf(address(referrals));
        uint256 treasuryBefore = usdc.balanceOf(address(treasury));
        assertEq(referrals.projectAccrued(pid), 500e6);

        vm.expectEmit(true, false, false, true, address(fundraise));
        emit Fundraise.PlatformFeeToReferrals(pid, 500e6);
        _fundProject(pid);
        assertEq(usdc.balanceOf(address(referrals)) - referralsBefore, 500e6);
        assertEq(usdc.balanceOf(address(treasury)) - treasuryBefore, 100e6);
    }

    function test_funding_capsAtTheFee() public {
        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, inviter); // 400 accrued at 4%, against a 300 fee
        uint256 referralsBefore = usdc.balanceOf(address(referrals));
        uint256 treasuryBefore = usdc.balanceOf(address(treasury));
        _fundProject(pid);
        assertEq(usdc.balanceOf(address(referrals)) - referralsBefore, 300e6, "the fee and no more");
        assertEq(usdc.balanceOf(address(treasury)), treasuryBefore);
    }

    // ── Accrual statuses ──

    function test_pausedTriple_survivesPayout_thenPaysNextTime() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        _investAs(referralB, pid, 20_000e6, partner);
        vm.prank(manager);
        referrals.setAccrualStatus(_key(partner, pid, referralB), IReferrals.AccrualStatus.Paused);
        assertEq(_payable(partner, pid), 100e6);

        _investAs(referralB, pid, 10_000e6, partner);
        assertEq(_accrued(partner, pid, referralB), 300e6, "later investments land paused too");

        _fundProject(pid);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner), 100e6);
        assertEq(_accrued(partner, pid, referralB), 300e6, "a paused triple survives the payout");

        vm.prank(manager);
        referrals.setAccrualStatus(_key(partner, pid, referralB), IReferrals.AccrualStatus.Active);
        assertEq(_payable(partner, pid), 300e6);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner), 400e6);
    }

    function test_annulTriple_thenActive_orPaused() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);

        vm.startPrank(manager);
        vm.expectEmit(true, true, true, true, address(referrals));
        emit IReferrals.AccrualsAnnulled(partner, pid, referralA, 100e6);
        referrals.setAccrualStatus(_key(partner, pid, referralA), IReferrals.AccrualStatus.Annulled);
        vm.stopPrank();
        assertEq(_payable(partner, pid), 0);

        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_accrued(partner, pid, referralA), 0, "annulled accrues nothing");

        vm.prank(manager);
        referrals.setAccrualStatus(_key(partner, pid, referralA), IReferrals.AccrualStatus.Paused);
        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_accrued(partner, pid, referralA), 100e6);
        assertEq(_payable(partner, pid), 0, "held, not payable");

        vm.prank(manager);
        referrals.setAccrualStatus(_key(partner, pid, referralA), IReferrals.AccrualStatus.Active);
        assertEq(_payable(partner, pid), 100e6);
    }

    function test_annulPair_zeroesPausedToo_andBlocksNewAccruals() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        _investAs(referralB, pid, 20_000e6, partner);
        vm.startPrank(manager);
        referrals.setAccrualStatus(_key(partner, pid, referralB), IReferrals.AccrualStatus.Paused);
        vm.expectEmit(true, true, true, true, address(referrals));
        emit IReferrals.AccrualsAnnulled(partner, pid, address(0), 300e6);
        referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Annulled);
        vm.stopPrank();

        assertEq(_accrued(partner, pid, referralB), 0);
        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_payable(partner, pid), 0);

        vm.prank(manager);
        referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Active);
        _investAs(referralA, pid, 10_000e6, partner);
        _investAs(referralB, pid, 10_000e6, partner);
        assertEq(_payable(partner, pid), 100e6, "referralB keeps its own Paused");
        assertEq(_accrued(partner, pid, referralB), 100e6);
    }

    function test_annulPartner_zeroesEveryProject() public {
        uint256 p1 = _project();
        uint256 p2 = _project();
        _investAs(referralA, p1, 10_000e6, partner);
        _investAs(referralB, p2, 20_000e6, partner);
        vm.startPrank(manager);
        referrals.setAccrualStatus(_key(partner, p2, referralB), IReferrals.AccrualStatus.Paused);
        vm.expectEmit(true, false, false, true, address(referrals));
        emit IReferrals.PartnerAccrualsAnnulled(partner, 300e6);
        referrals.setPartnerStatus(partner, IReferrals.AccrualStatus.Annulled);
        vm.stopPrank();

        assertEq(_payable(partner, p1), 0);
        assertEq(_accrued(partner, p2, referralB), 0);
        _investAs(referralA, p1, 10_000e6, partner);
        assertEq(_payable(partner, p1), 0, "no accruals while annulled");

        vm.prank(manager);
        referrals.setPartnerStatus(partner, IReferrals.AccrualStatus.Active);
        _investAs(referralA, p1, 10_000e6, partner);
        assertEq(_payable(partner, p1), 100e6);

        vm.prank(manager);
        referrals.setAccrualStatus(_key(partner, p2, referralB), IReferrals.AccrualStatus.Active);
        assertEq(_payable(partner, p2), 0, "nothing comes back from before the annulment");
    }

    function test_partnerPaused_keepsAccruing() public {
        uint256 pid = _project();
        vm.prank(manager);
        referrals.setPartnerStatus(partner, IReferrals.AccrualStatus.Paused);
        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_payable(partner, pid), 100e6);
    }

    // ── Termination ──

    function test_termination_oldReferralsStop_newOnesAreInvestors() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        vm.prank(manager);
        referrals.terminatePartner(partner, uint64(block.timestamp + 1 days));

        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_accrued(partner, pid, referralA), 200e6, "still a partner before the date");

        vm.warp(block.timestamp + 1 days);
        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_accrued(partner, pid, referralA), 200e6, "nothing at the partner rate after the date");
        (uint256 investorSide,) = referrals.getProjectRewards(partner, pid);
        assertEq(investorSide, 0, "nor at the investor rate for a referral bound as a partner's");

        _investAs(referralB, pid, 10_000e6, partner);
        (, IReferrals.Kind kind) = referrals.inviterOf(referralB);
        assertEq(uint8(kind), uint8(IReferrals.Kind.Investor), "a user bound after the date is an investor's");
        (investorSide,) = referrals.getProjectRewards(partner, pid);
        assertEq(investorSide, 400e6, "and earns the former partner the investor rate");
    }

    function test_termination_isFinal_andCancellableBeforeTheDate() public {
        vm.startPrank(manager);
        referrals.terminatePartner(partner, uint64(block.timestamp + 1 days));
        referrals.terminatePartner(partner, uint64(block.timestamp + 2 days));
        (,,, uint256 moved) = referrals.partnerInfo(partner);
        assertEq(moved, block.timestamp + 2 days, "a second call moves the date");
        referrals.cancelTermination(partner);
        (,,, uint256 terminatedAt) = referrals.partnerInfo(partner);
        assertEq(terminatedAt, 0);

        referrals.terminatePartner(partner, 0);
        (,,, terminatedAt) = referrals.partnerInfo(partner);
        assertEq(terminatedAt, block.timestamp, "a past date terminates at once");

        vm.expectRevert(Referrals.TerminationInForce.selector);
        referrals.cancelTermination(partner);
        vm.expectRevert(Referrals.TerminationInForce.selector);
        referrals.terminatePartner(partner, 0);
        vm.expectRevert(Referrals.PartnerExists.selector);
        referrals.addPartner(partner, PARTNER_RATE);
        vm.stopPrank();
    }

    function test_terminatedPartner_stillPaidWhatItEarned() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 10_000e6, partner);
        vm.prank(manager);
        referrals.terminatePartner(partner, 0);
        _fundProject(pid);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner), 100e6);
    }

    // ── Roles and limits ──

    function test_roles() public {
        vm.prank(attacker);
        vm.expectRevert(Referrals.NotManager.selector);
        referrals.addPartner(attacker, 1);

        IReferrals.PayoutKey[] memory keys = new IReferrals.PayoutKey[](0);
        vm.prank(manager);
        vm.expectRevert(Referrals.NotPayer.selector);
        referrals.payPartners(keys);

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        referrals.setPayer(attacker, true);

        vm.prank(attacker);
        vm.expectRevert(Referrals.NotFundraise.selector);
        referrals.recordInvestment(attacker, 1, partner, 0, address(0));

        vm.prank(manager);
        vm.expectRevert(Referrals.NotAdminOrOwner.selector);
        referrals.setParameters(1);

        address[] memory inviters = new address[](1);
        vm.prank(payer);
        vm.expectRevert(Referrals.NotAdmin.selector);
        referrals.payInvestors(inviters, new uint256[](1));
        vm.prank(admin);
        vm.expectRevert(Referrals.LengthMismatch.selector);
        referrals.payInvestors(inviters, new uint256[](0));
    }

    function test_setAccrualStatus_revertsForSomeoneElsesReferral() public {
        uint256 pid = _project();
        _investAs(investor, pid, 1_000e6, inviter);
        vm.startPrank(manager);
        vm.expectRevert(Referrals.NotPartnerReferral.selector);
        referrals.setAccrualStatus(_key(partner, pid, investor), IReferrals.AccrualStatus.Paused);
        vm.expectRevert(Referrals.NotPartnerReferral.selector);
        referrals.setAccrualStatus(_key(partner, pid, referralA), IReferrals.AccrualStatus.Paused);
        vm.stopPrank();
    }

    function test_sameStatus_reverts() public {
        uint256 pid = _project();
        _investAs(referralA, pid, 1_000e6, partner);
        vm.startPrank(manager);
        vm.expectRevert(Referrals.SameStatus.selector);
        referrals.setAccrualStatus(_key(partner, pid, referralA), IReferrals.AccrualStatus.Active);
        vm.expectRevert(Referrals.SameStatus.selector);
        referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Active);
        vm.expectRevert(Referrals.SameStatus.selector);
        referrals.setPartnerStatus(partner, IReferrals.AccrualStatus.Active);
        vm.stopPrank();
    }

    function test_limits() public {
        vm.startPrank(manager);
        vm.expectRevert(Referrals.RateTooHigh.selector);
        referrals.addPartner(makeAddr("p2"), 10_001);
        vm.expectRevert(Referrals.RateTooHigh.selector);
        referrals.setPartnerRate(partner, 10_001);
        vm.expectRevert(Referrals.UnknownPartner.selector);
        referrals.setPartnerStatus(attacker, IReferrals.AccrualStatus.Paused);
        vm.stopPrank();

        vm.prank(admin);
        vm.expectRevert(Referrals.RateTooHigh.selector);
        referrals.setParameters(50_001);
    }

    function test_activation_isRecordedOnce() public {
        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, inviter);
        _fundProject(pid);
        uint256 at = referrals.projectActivatedAt(pid);
        assertEq(at, block.timestamp);
        (, bool activated) = referrals.getProjectRewards(inviter, pid);
        assertTrue(activated);

        vm.warp(block.timestamp + 1 days);
        vm.prank(address(fundraise));
        referrals.activateProjectRewards(pid, 0, 0);
        assertEq(referrals.projectActivatedAt(pid), at, "a second call keeps the first time");
    }

    function test_recordInvestment_ignoresBadInput_withoutReverting() public {
        vm.startPrank(address(fundraise));
        referrals.recordInvestment(investor, 0, inviter, 0, address(0));
        referrals.recordInvestment(investor, 1_000e6, investor, 0, address(0));
        referrals.recordInvestment(investor, 1_000e6, address(0), 0, address(0));
        vm.stopPrank();
        assertEq(referrals.getUserInfo(investor), address(0), "nothing binds on a zero amount, self or no inviter");
    }

    function test_binding_emitsByKind() public {
        uint256 pid = _project();
        vm.recordLogs();
        _investAs(investor, pid, 1_000e6, inviter);
        _investAs(referralA, pid, 1_000e6, partner);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool investorBound;
        bool partnerBound;
        bool partnerAccrued;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(referrals)) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == IReferrals.UserRegistered.selector) {
                investorBound = address(uint160(uint256(logs[i].topics[1]))) == investor;
            } else if (sig == IReferrals.PartnerReferralRegistered.selector) {
                partnerBound = address(uint160(uint256(logs[i].topics[1]))) == referralA;
            } else if (sig == IReferrals.PartnerAccrualRecorded.selector) {
                (uint256 amount, uint256 rate) = abi.decode(logs[i].data, (uint256, uint256));
                partnerAccrued = amount == 10e6 && rate == PARTNER_RATE;
            }
        }
        assertTrue(investorBound, "an investor binding emits UserRegistered");
        assertTrue(partnerBound, "a partner binding emits PartnerReferralRegistered");
        assertTrue(partnerAccrued, "the partner accrual carries amount and rate");
    }

    function test_getProjectsRewardsTotal_sumsProjects() public {
        uint256 p1 = _project();
        uint256 p2 = _project();
        _investAs(investor, p1, 1_000e6, inviter);
        _investAs(investor, p2, 2_000e6, inviter);
        uint256[] memory pids = new uint256[](2);
        (pids[0], pids[1]) = (p1, p2);
        assertEq(referrals.getProjectsRewardsTotal(inviter, pids), 120e6);
    }

    function test_claim_refusedWithReason() public {
        uint256 pid = _project();
        _investAs(investor, pid, 10_000e6, inviter);
        _fundProject(pid);
        vm.prank(inviter);
        managerRegistry.freeze(inviter);
        vm.prank(inviter);
        vm.expectRevert(abi.encodeWithSelector(Referrals.ClaimRefused.selector, IReferrals.SkipReason.Frozen));
        referrals.claimUSDCForProject(pid);

        vm.prank(inviter);
        vm.expectRevert(Referrals.BadBatch.selector);
        referrals.claimUSDCForProjectBatch(new uint256[](0));
    }

    function test_payPartners_paysTheRecoveryAddress() public {
        uint256 pid = _project();
        address recovery = makeAddr("recovery");
        _investAs(referralA, pid, 10_000e6, partner);
        _fundProject(pid);
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(partner, recovery);

        vm.expectEmit(true, true, false, true, address(referrals));
        emit IReferrals.PartnerPaid(partner, pid, recovery, 100e6);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(recovery), 100e6);
    }

    function test_pausedPair_accruesIntoPayout_paidOnceActive() public {
        uint256 pid = _project();
        vm.prank(manager);
        referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Paused);
        _investAs(referralA, pid, 10_000e6, partner);
        assertEq(_payable(partner, pid), 100e6, "a paused pair keeps accruing");

        _fundProject(pid);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner), 0);

        vm.prank(manager);
        referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Active);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner), 100e6);
    }

    function test_withdraw() public {
        vm.expectEmit(true, false, false, true, address(referrals));
        emit IReferrals.Withdrawn(address(usdc), 1e6, owner);
        vm.prank(owner);
        referrals.withdraw(address(usdc), 1e6, owner);

        vm.prank(owner);
        vm.expectRevert(Referrals.ZeroAddress.selector);
        referrals.withdraw(address(usdc), 1e6, address(0));

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        referrals.withdraw(address(usdc), 1e6, attacker);
    }
}
