// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../EscrowSetup.sol";
import {AmlEscrow} from "../../../contracts/escrow/AmlEscrow.sol";

contract AllTimeInvestedUSDFuzz is EscrowSetup {
    // ─────────────────────────────────────────────────────────────────────────
    // GAP-071: Fuzz: escrow invests add up; direct invests never touch allTimeInvestedUSD
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP071_fuzz_allTimeInvestedUSD_monotonic(uint256 amount1, uint256 amount2, uint256 direct) public {
        amount1 = bound(amount1, 1e6, 250e6);
        amount2 = bound(amount2, 1e6, 250e6);
        direct = bound(direct, 1e6, 1_000_000e6);

        uint256 pid = _createProject(1e6, type(uint128).max);
        AmlEscrow escrow = _createEscrow(investor);

        uint256 reqId = _escrowInvest(escrow, investor, pid, amount1, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);
        assertEq(fundraise.allTimeInvestedUSD(investor), amount1, "should match first invest");

        _investAs(investor, pid, direct, inviter);
        assertEq(fundraise.allTimeInvestedUSD(investor), amount1, "a direct invest does not count");

        reqId = _escrowInvest(escrow, investor, pid, amount2, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);
        assertEq(fundraise.allTimeInvestedUSD(investor), amount1 + amount2, "should equal sum");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-072: Fuzz: withdrawInvestment never underflows allTimeInvestedUSD
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP072_fuzz_withdrawNeverUnderflows(uint256 amount) public {
        amount = bound(amount, 1e6, 500e6);

        uint256 pid = _createProject(1e6, type(uint128).max);
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, amount, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);

        uint256 usdBefore = fundraise.allTimeInvestedUSD(investor);
        assertGt(usdBefore, 0);

        vm.prank(manager);
        fundraise.cancelProject(pid);

        vm.prank(investor);
        fundraise.withdrawInvestment(pid, investor);

        uint256 usdAfter = fundraise.allTimeInvestedUSD(investor);
        assertLe(usdAfter, usdBefore, "should not increase after withdraw");
        // With USDC 1:1 and no oracle, it should be exactly 0
        assertEq(usdAfter, 0, "should be 0 for USDC 1:1 withdraw");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-073: Fuzz: investFromEscrow random amounts vs KYC cap
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP073_fuzz_investFromEscrow_kycCap(uint256 amount) public {
        // GAP-073: Fuzz: investFromEscrow random amounts vs KYC cap
        // Factory limits: min=1e6, max=500e6
        amount = bound(amount, 1e6, 500e6);

        uint256 pid = _createProject(1e6, type(uint128).max);
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, amount, inviter);

        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);

        assertEq(fundraise.allTimeInvestedUSD(investor), amount);
    }
}
