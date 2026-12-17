// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {SupplyReserve} from "../../../contracts/core/SupplyReserve.sol";

contract SupplyReserveTest is Setup {
    SupplyReserve public reserve;

    address public seller;
    address public successor;

    uint256 public constant INVENTORY = 1_000_000e18;

    function setUp() public override {
        super.setUp();

        seller = makeAddr("seller");
        successor = makeAddr("successor");

        vm.startPrank(owner);
        reserve = new SupplyReserve(address(token));
        // Without the mark the token refuses to move to this address at all.
        managerRegistry.setPoolStatus(address(reserve), true);
        token.mint(address(reserve), INVENTORY);
        vm.stopPrank();
    }

    function _appoint(address _recipient, uint256 _allowance) internal {
        vm.startPrank(owner);
        reserve.setRecipient(_recipient);
        reserve.setAllowance(_allowance);
        vm.stopPrank();
    }

    // ── The one way out ──

    function test_recipientPullsWithinItsAllowance() public {
        _appoint(seller, 10_000e18);

        vm.prank(owner);
        managerRegistry.setPoolStatus(seller, true);

        vm.prank(seller);
        token.transferFrom(address(reserve), seller, 10_000e18);

        assertEq(token.balanceOf(seller), 10_000e18);
        assertEq(token.balanceOf(address(reserve)), INVENTORY - 10_000e18);
        assertEq(reserve.allowance(), 0, "the allowance is the cap, and it is spent");
    }

    function test_strangerCannotPull() public {
        _appoint(seller, 10_000e18);

        vm.prank(owner);
        managerRegistry.setPoolStatus(attacker, true);

        vm.prank(attacker);
        vm.expectRevert();
        token.transferFrom(address(reserve), attacker, 1e18);
    }

    function test_ownerHasNoTransferPath() public {
        vm.prank(owner);
        vm.expectRevert(SupplyReserve.CannotRescueInventory.selector);
        reserve.rescue(address(token), owner, 1e18);
    }

    // ── Recipient ──

    function test_theRecipientIsSetInOneCall() public {
        vm.expectEmit(true, true, false, true, address(reserve));
        emit SupplyReserve.RecipientSet(address(0), seller);
        vm.prank(owner);
        reserve.setRecipient(seller);

        assertEq(reserve.recipient(), seller);
        assertEq(reserve.allowance(), 0, "a new recipient starts with nothing");
    }

    function test_theOutgoingRecipientLosesItsAllowance() public {
        _appoint(seller, 10_000e18);
        assertEq(token.allowance(address(reserve), seller), 10_000e18);

        vm.expectEmit(true, false, false, true, address(reserve));
        emit SupplyReserve.AllowanceSet(seller, 0);
        vm.prank(owner);
        reserve.setRecipient(successor);

        assertEq(token.allowance(address(reserve), seller), 0, "two recipients never hold one at once");
        assertEq(reserve.recipient(), successor);
        assertEq(reserve.allowance(), 0);
    }

    function test_aZeroRecipientIsRefused() public {
        _appoint(seller, 10_000e18);

        vm.prank(owner);
        vm.expectRevert(SupplyReserve.ZeroAddress.selector);
        reserve.setRecipient(address(0));

        assertEq(reserve.allowance(), 10_000e18, "a refused change does not touch the allowance");
    }

    function test_loweringTheAllowanceIsImmediate() public {
        _appoint(seller, 10_000e18);

        vm.prank(owner);
        reserve.setAllowance(0);

        assertEq(reserve.allowance(), 0, "the brake is one call");
    }

    // ── Rescue ──

    function test_rescueReturnsSomethingSentByMistake() public {
        vm.prank(owner);
        usdc.mint(address(reserve), 500e6);

        vm.prank(owner);
        reserve.rescue(address(usdc), owner, 500e6);

        assertEq(usdc.balanceOf(owner), 500e6);
        assertEq(usdc.balanceOf(address(reserve)), 0);
    }

    // ── Access ──

    function test_onlyOwnerMoves() public {
        vm.startPrank(attacker);

        vm.expectRevert();
        reserve.setRecipient(attacker);

        vm.expectRevert();
        reserve.setAllowance(1e18);

        vm.expectRevert();
        reserve.rescue(address(usdc), attacker, 1);

        vm.stopPrank();
    }

    // ── Views ──

    function test_inventoryReportsTheBalance() public view {
        assertEq(reserve.inventory(), INVENTORY);
        assertEq(reserve.allowance(), 0, "nothing is pullable before a recipient exists");
    }
}
