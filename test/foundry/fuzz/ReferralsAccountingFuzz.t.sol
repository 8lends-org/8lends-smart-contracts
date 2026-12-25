// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../ReferralsSetup.sol";

/// @dev Whatever order statuses are set in, every partner accrual ends up paid, annulled or still
///      owed — never lost, never paid twice. The test keeps its own tally and compares it with
///      what the contract reports.
contract ReferralsAccountingFuzz is ReferralsSetup {
    address[3] refs;
    uint256 accrued;
    uint256 annulled;

    function setUp() public override {
        super.setUp();
        refs = [makeAddr("r0"), makeAddr("r1"), makeAddr("r2")];
    }

    /// @dev Partner and pair back to Active, each only if it is not already.
    function _activate(uint256 pid) internal {
        (, IReferrals.AccrualStatus ps,,) = referrals.partnerInfo(partner);
        vm.startPrank(manager);
        if (ps != IReferrals.AccrualStatus.Active) referrals.setPartnerStatus(partner, IReferrals.AccrualStatus.Active);
        (,, IReferrals.AccrualStatus pairStatus) = referrals.partnerPayout(_pair(partner, pid));
        if (pairStatus != IReferrals.AccrualStatus.Active) {
            referrals.setPayoutStatus(_pair(partner, pid), IReferrals.AccrualStatus.Active);
        }
        vm.stopPrank();
    }

    function _owedNow(uint256 pid) internal view returns (uint256 total) {
        for (uint256 i; i < 3; ++i) total += _accrued(partner, pid, refs[i]);
    }

    function testFuzz_partnerSumsBalance(uint8[12] calldata ops, uint32[12] calldata amounts) public {
        uint256 pid = _project();
        for (uint256 i; i < 3; ++i) _investAs(refs[i], pid, 100e6, partner); // bind all three first
        accrued = _owedNow(pid);
        for (uint256 i; i < ops.length; ++i) {
            address r = refs[ops[i] % 3];
            uint8 action = (ops[i] / 3) % 8;
            if (action < 3) {
                uint256 amount = bound(amounts[i], 100e6, 5_000e6);
                uint256 before = _owedNow(pid);
                _investAs(r, pid, amount, partner);
                accrued += _owedNow(pid) - before;
            } else if (action < 6) {
                IReferrals.AccrualStatus s = IReferrals.AccrualStatus(action - 3);
                (, IReferrals.AccrualStatus cur) = referrals.partnerAccrual(_key(partner, pid, r));
                if (cur == s) continue;
                uint256 before = _owedNow(pid);
                vm.prank(manager);
                referrals.setAccrualStatus(_key(partner, pid, r), s);
                annulled += before - _owedNow(pid);
            } else if (action == 6) {
                IReferrals.AccrualStatus s = IReferrals.AccrualStatus(amounts[i] % 3);
                (,, IReferrals.AccrualStatus cur) = referrals.partnerPayout(_pair(partner, pid));
                if (cur == s) continue;
                uint256 before = _owedNow(pid);
                vm.prank(manager);
                referrals.setPayoutStatus(_pair(partner, pid), s);
                annulled += before - _owedNow(pid);
            } else {
                IReferrals.AccrualStatus s = IReferrals.AccrualStatus(amounts[i] % 3);
                (, IReferrals.AccrualStatus cur,,) = referrals.partnerInfo(partner);
                if (cur == s) continue;
                uint256 before = _owedNow(pid);
                vm.prank(manager);
                referrals.setPartnerStatus(partner, s);
                annulled += before - _owedNow(pid);
            }
        }

        uint256 owedBefore = _owedNow(pid);
        assertEq(accrued, owedBefore + annulled, "accrued = owed + annulled");

        uint256 payableNow = _payable(partner, pid);
        assertLe(payableNow, owedBefore, "the pair never offers more than its triples hold");

        _investAs(investor, pid, 10_000e6, address(0)); // reach the soft cap without touching the sums
        _fundProject(pid);
        _activate(pid);
        payableNow = _payable(partner, pid);
        uint256 balanceBefore = usdc.balanceOf(partner);
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner) - balanceBefore, payableNow);
        assertEq(_owedNow(pid), owedBefore - payableNow, "only what was paid left the books");

        for (uint256 i; i < 3; ++i) {
            (, IReferrals.AccrualStatus cur) = referrals.partnerAccrual(_key(partner, pid, refs[i]));
            if (cur == IReferrals.AccrualStatus.Active) continue;
            vm.prank(manager);
            referrals.setAccrualStatus(_key(partner, pid, refs[i]), IReferrals.AccrualStatus.Active);
        }
        assertEq(_payable(partner, pid), owedBefore - payableNow, "unpaused triples all come back");
        _payOne(partner, pid);
        assertEq(usdc.balanceOf(partner) - balanceBefore, owedBefore, "everything owed is paid exactly once");
        assertEq(_owedNow(pid), 0);
    }
}
