// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../EscrowSetup.sol";
import {AmlEscrow} from "../../../contracts/escrow/AmlEscrow.sol";
import {IOracle} from "../../../contracts/interfaces/protocol/IOracle.sol";
import "../mocks/MockUSDC.sol";

contract TryToUSDTest is EscrowSetup {
    // ─────────────────────────────────────────────────────────────────────────
    // GAP-017: _tryToUSD oracle set → the refund takes back the oracle's value
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP017_tryToUSD_oracleSet_returnsValue() public {
        uint256 pid = _createProject(100e6, 10_000e6);
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 400e6, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);

        // At 0.5 USD the refund of 400 USDC is worth 200 USD, so 200 of the 400 stay counted.
        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));
        mockOracle.setPrice(address(usdc), 5e7);

        vm.prank(manager);
        fundraise.cancelProject(pid);
        vm.prank(investor);
        fundraise.withdrawInvestment(pid, investor);

        assertEq(fundraise.allTimeInvestedUSD(investor), 200e6);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-018: _tryToUSD no oracle, USDC → the refund takes back the amount
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP018_tryToUSD_noOracle_USDC_returnsAmount() public {
        uint256 pid = _createProject(100e6, 10_000e6);
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 250e6, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);
        assertEq(fundraise.allTimeInvestedUSD(investor), 250e6);

        vm.prank(manager);
        fundraise.cancelProject(pid);
        vm.prank(investor);
        fundraise.withdrawInvestment(pid, investor);

        assertEq(fundraise.allTimeInvestedUSD(investor), 0, "should be 0 (1:1)");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-021: _toUSD oracle price == 0 → revert LoanTokenPriceZero
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP021_toUSD_oraclePriceZero_reverts() public {
        // GAP-021: _toUSD: oracle price == 0 → revert LoanTokenPriceZero
        // Set oracle with zero price for USDC
        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));
        mockOracle.setPrice(address(usdc), 0);

        uint256 pid = _createProject(100e6, 10_000e6);
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 100e6, inviter);

        // investFromEscrow calls _toUSD which should revert
        vm.prank(backend);
        vm.expectRevert(Fundraise.LoanTokenPriceZero.selector);
        escrowFactory.approveInvest(investor, reqId);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-022: _toUSD Math.mulDiv with large values — no overflow
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP022_toUSD_largeValues_noOverflow() public {
        // GAP-022: _toUSD: Math.mulDiv with large values — no overflow
        // Set oracle with very high price
        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));
        mockOracle.setPrice(address(usdc), type(uint128).max); // huge price

        uint256 pid = _createProject(100e6, 10_000e6);

        // This should not overflow thanks to Math.mulDiv
        // investFromEscrow path will compute _toUSD and either succeed or revert due to limit,
        // but should NOT revert with arithmetic overflow
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 1e6, inviter);

        // The computation: mulDiv(1e6, uint128.max * 1e6, 1e14)
        // = 1e6 * uint128.max * 1e6 / 1e14 = uint128.max / 1e2
        // This is a huge number, so it will exceed KYC limit, but no overflow
        vm.prank(backend);
        vm.expectRevert(Fundraise.KycLessLimitExceeded.selector);
        escrowFactory.approveInvest(investor, reqId);
        // If we get here (revert with KycLessLimitExceeded, not overflow), the test passes
    }
}
