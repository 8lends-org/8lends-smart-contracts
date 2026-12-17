// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../EscrowSetup.sol";
import {AmlEscrow} from "../../../contracts/escrow/AmlEscrow.sol";

contract FundraiseOracleSetterTest is EscrowSetup {
    // ─────────────────────────────────────────────────────────────────────────
    // GAP-040: setOracle(0) → revert ZeroAddress
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP040_setOracle_zeroAddress_reverts() public {
        // GAP-040: setOracle(0) → revert ZeroAddress
        vm.prank(owner);
        vm.expectRevert(Fundraise.ZeroAddress.selector);
        fundraise.setOracle(address(0));
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-041: setOracle non-owner → revert
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP041_setOracle_nonOwner_reverts() public {
        // GAP-041: setOracle non-owner → revert
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        fundraise.setOracle(address(mockOracle));
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-042: setOracle happy: stores, emits OracleUpdated
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP042_setOracle_happyPath() public {
        // GAP-042: setOracle happy: stores, emits OracleUpdated
        vm.expectEmit(false, false, false, true, address(fundraise));
        emit Fundraise.OracleUpdated(address(mockOracle));

        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));

        assertEq(fundraise.oracle(), address(mockOracle), "oracle should be set");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-043: invest after setOracle: allTimeInvestedUSD calculated via oracle
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP043_investAfterSetOracle_usesOracle() public {
        // GAP-043: invest after setOracle: allTimeInvestedUSD calculated via oracle
        // mockOracle has USDC price = 1e8 (1 USD)
        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));

        uint256 pid = _createProject(100e6, 10_000e6);

        // Invest via escrow
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 200e6, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);

        // _toUSD with oracle: mulDiv(200e6, 1e8 * 1e6, 10^14) = 200e6
        assertEq(fundraise.allTimeInvestedUSD(investor), 200e6, "should use oracle for USD conversion");
    }
}
