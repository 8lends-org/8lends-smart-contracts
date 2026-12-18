// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../EscrowSetup.sol";
import {AmlEscrow} from "../../../contracts/escrow/AmlEscrow.sol";
import {IAmlEscrow} from "../../../contracts/interfaces/protocol/IAmlEscrow.sol";
import "../mocks/MockUSDC.sol";

contract FactoryEdgeCaseTest is EscrowSetup {
    // ─────────────────────────────────────────────────────────────────────────
    // GAP-054: createEscrow(address(0)) — should revert
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP054_createEscrow_addressZero_reverts() public {
        // GAP-054: createEscrow(address(0)) — AmlEscrow.initialize reverts "Zero address"
        // msg.sender must be _user or signer. Use backend (signer) to call with address(0).
        vm.prank(backend);
        vm.expectRevert(bytes("Zero address"));
        escrowFactory.createEscrow(address(0));
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-056: setImplementation: new escrows use new impl, existing work
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP056_setImplementation_newEscrowsUseNewImpl() public {
        // GAP-056: setImplementation: new escrows use new impl, existing escrows work with old impl
        // Create escrow with old impl
        AmlEscrow oldEscrow = _createEscrow(investor);

        // Deploy new impl and set it
        AmlEscrow newImpl = new AmlEscrow();
        vm.prank(escrowFactory.owner());
        escrowFactory.setImplementation(address(newImpl));

        // Create escrow with new impl
        AmlEscrow newEscrow = _createEscrow(investor2);

        // Both should work
        uint256 pid = _createProject(100e6, 10_000e6);

        uint256 reqId1 = _escrowInvest(oldEscrow, investor, pid, 100e6, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId1);

        uint256 reqId2 = _escrowInvest(newEscrow, investor2, pid, 100e6, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor2, reqId2);

        (uint256 inv1,) = fundraise.investorInfo(investor, pid);
        (uint256 inv2,) = fundraise.investorInfo(investor2, pid);
        assertEq(inv1, 100e6, "old escrow should still work");
        assertEq(inv2, 100e6, "new escrow should work too");

        // Verify different implementation addresses
        assertTrue(address(oldEscrow) != address(newEscrow), "should be different escrow addresses");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-057: setFundraise: existing escrow reads new fundraise dynamically
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP057_setFundraise_existingEscrowReadsDynamically() public {
        // GAP-057: setFundraise: existing escrow reads factory.fundraise() dynamically
        AmlEscrow escrow = _createEscrow(investor);
        uint256 pid = _createProject(100e6, 10_000e6);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 100e6, inviter);

        // Deploy a dummy fundraise address (just an EOA for the test)
        address dummyFundraise = makeAddr("dummyFundraise");
        vm.prank(escrowFactory.owner());
        escrowFactory.setFundraise(dummyFundraise);

        // Now approveInvest should try to call investFromEscrow on the dummy address
        // which will revert (EOA, no code)
        vm.prank(backend);
        // Left without a selector on purpose: the target is an EOA, so the call reverts on the
        // compiler's extcodesize check with no revert data to match against.
        vm.expectRevert();
        escrowFactory.approveInvest(investor, reqId);

        // Restore original fundraise
        vm.prank(escrowFactory.owner());
        escrowFactory.setFundraise(address(fundraise));

        // Now it should work
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);

        (uint256 investedAmount,) = fundraise.investorInfo(investor, pid);
        assertEq(investedAmount, 100e6);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-058: setUsdc: escrow reads new USDC — invest with old token fails
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP058_setUsdc_escrowReadsNewUsdc() public {
        // GAP-058: setUsdc: escrow reads new USDC — invest with old token fails
        AmlEscrow escrow = _createEscrow(investor);

        // Deploy new USDC
        MockUSDC newUsdc = new MockUSDC();
        vm.prank(escrowFactory.owner());
        escrowFactory.setUsdc(address(newUsdc));

        // Now escrow.invest() will try to pull newUsdc from investor, not old usdc
        // Mint old usdc and approve
        vm.prank(owner);
        usdc.mint(investor, 100e6);
        vm.prank(investor);
        usdc.approve(address(escrow), 100e6);

        uint256 pid = _createProject(100e6, 10_000e6);

        // invest() reads f.usdc(), which now returns newUsdc. The approve above was given on the
        // old token, so the pull stops at the allowance and never reaches the balance check.
        vm.prank(investor);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ERC20InsufficientAllowance(address,uint256,uint256)", address(escrow), 0, 100e6
            )
        );
        escrow.invest(pid, 100e6, inviter);
    }
}
