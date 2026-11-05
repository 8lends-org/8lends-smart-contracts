// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {MaclearBonus} from "../../../contracts/bonus/MaclearBonus.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

contract MaclearBonusTest is Setup {
    MaclearBonus public maclear;

    uint256 constant BONUS = 20e6; // 20 USDC
    address user1;
    address user2;
    address notManager;

    function setUp() public override {
        super.setUp();

        MaclearBonus impl = new MaclearBonus();
        bytes memory data = abi.encodeCall(MaclearBonus.initialize, (address(managerRegistry), address(usdc), BONUS));
        maclear = MaclearBonus(address(new ERC1967Proxy(address(impl), data)));

        usdc.mint(address(maclear), 1_000e6);

        user1 = makeAddr("user1");
        user2 = makeAddr("user2");
        notManager = makeAddr("notManager");
    }

    // ── initialize ──

    function test_initialize_setsBonusAmount() public view {
        assertEq(maclear.bonusAmount(), BONUS);
        assertEq(address(maclear.usdc()), address(usdc));
        assertEq(address(maclear.managerRegistry()), address(managerRegistry));
    }

    function test_initialize_revert_zeroManager() public {
        MaclearBonus impl = new MaclearBonus();
        bytes memory data = abi.encodeCall(MaclearBonus.initialize, (address(0), address(usdc), BONUS));
        vm.expectRevert("Invalid managerRegistry");
        new ERC1967Proxy(address(impl), data);
    }

    function test_initialize_revert_zeroUsdc() public {
        MaclearBonus impl = new MaclearBonus();
        bytes memory data = abi.encodeCall(MaclearBonus.initialize, (address(managerRegistry), address(0), BONUS));
        vm.expectRevert("Invalid usdc");
        new ERC1967Proxy(address(impl), data);
    }

    // ── sendBonus ──

    function test_sendBonus_success() public {
        vm.prank(operator);
        maclear.sendBonus(user1);

        assertEq(usdc.balanceOf(user1), BONUS);
        assertTrue(maclear.isClaimed(user1));
        assertEq(maclear.totalPaid(), BONUS);
        assertEq(maclear.totalBonusCount(), 1);
    }

    function test_sendBonus_revert_doubleClaim() public {
        vm.prank(operator);
        maclear.sendBonus(user1);

        vm.prank(operator);
        vm.expectRevert("Bonus already claimed");
        maclear.sendBonus(user1);
    }

    function test_sendBonus_revert_notOperator() public {
        vm.prank(notManager);
        vm.expectRevert("Not an operator");
        maclear.sendBonus(user1);
    }

    function test_sendBonus_revert_killSwitch() public {
        maclear.setKillSwitch(true);

        vm.prank(operator);
        vm.expectRevert("Kill switch is active");
        maclear.sendBonus(user1);
    }

    function test_sendBonus_revert_zeroAddress() public {
        vm.prank(operator);
        vm.expectRevert("Invalid address");
        maclear.sendBonus(address(0));
    }

    function test_sendBonus_revert_insufficientBalance() public {
        maclear.withdraw(address(usdc), usdc.balanceOf(address(maclear)), owner);

        vm.prank(operator);
        vm.expectRevert("Insufficient USDC balance");
        maclear.sendBonus(user1);
    }

    // ── sendBonusBatch ──

    function test_sendBonusBatch_skipsClaimed() public {
        vm.prank(operator);
        maclear.sendBonus(user1); // pre-claim user1

        address[] memory users = new address[](3);
        users[0] = user1; // already claimed → skipped
        users[1] = user2;
        users[2] = makeAddr("user3");

        vm.prank(operator);
        maclear.sendBonusBatch(users);

        assertEq(usdc.balanceOf(user1), BONUS, "user1 not double-paid");
        assertEq(usdc.balanceOf(user2), BONUS);
        assertEq(maclear.totalBonusCount(), 3); // user1 (single) + user2 + user3
    }

    function test_sendBonusBatch_revert_empty() public {
        address[] memory users = new address[](0);
        vm.prank(operator);
        vm.expectRevert("Empty array");
        maclear.sendBonusBatch(users);
    }

    function test_sendBonusBatch_revert_tooMany() public {
        address[] memory users = new address[](201);
        vm.prank(operator);
        vm.expectRevert("Too many users");
        maclear.sendBonusBatch(users);
    }

    // ── admin ──

    function test_setBonusAmount_success() public {
        vm.prank(admin);
        maclear.setBonusAmount(25e6);
        assertEq(maclear.bonusAmount(), 25e6);
    }

    function test_setBonusAmount_revert_zero() public {
        vm.prank(admin);
        vm.expectRevert("Amount must be greater than 0");
        maclear.setBonusAmount(0);
    }

    /// @dev The amount is a platform parameter and moved to the admin; the owner lost it with
    ///      everyone else.
    function test_setBonusAmount_revert_notAdmin() public {
        vm.prank(notManager);
        vm.expectRevert("Not an admin");
        maclear.setBonusAmount(25e6);

        vm.prank(owner);
        vm.expectRevert("Not an admin");
        maclear.setBonusAmount(25e6);
    }

    function test_setKillSwitch_success() public {
        maclear.setKillSwitch(true);
        assertTrue(maclear.killSwitch());
    }

    function test_withdraw_success() public {
        address recipient = makeAddr("recipient");
        uint256 bal = usdc.balanceOf(address(maclear));
        maclear.withdraw(address(usdc), bal, recipient);
        assertEq(usdc.balanceOf(recipient), bal);
        assertEq(usdc.balanceOf(address(maclear)), 0);
    }

    function test_withdraw_revert_notOwner() public {
        vm.prank(notManager);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", notManager));
        maclear.withdraw(address(usdc), 1e6, notManager);
    }

    function test_withdraw_revert_zeroRecipient() public {
        vm.expectRevert("Invalid recipient");
        maclear.withdraw(address(usdc), 1e6, address(0));
    }

    function test_getStats() public {
        vm.prank(operator);
        maclear.sendBonus(user1);

        (uint256 paid, uint256 count, uint256 balance) = maclear.getStats();
        assertEq(paid, BONUS);
        assertEq(count, 1);
        assertEq(balance, 1_000e6 - BONUS);
    }

    /// @dev Once per person, not per wallet. After a recovery A -> B both resolve to the same
    ///      head, so the replacement wallet cannot collect the bonus a second time.
    function test_aRecoveryWalletCannotTakeTheBonusAgain() public {
        vm.prank(operator);
        maclear.sendBonus(user1);
        assertTrue(maclear.isClaimed(user1));

        address recovery = makeAddr("recoveryWallet");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user1, recovery);

        assertTrue(maclear.isClaimed(recovery), "the record follows the person, not the wallet");

        vm.prank(operator);
        vm.expectRevert("Bonus already claimed");
        maclear.sendBonus(recovery);
    }

    /// @dev And the batch skips them rather than reverting, the way it skips anyone already paid.
    function test_theBatchSkipsARecoveryWalletOfSomeoneAlreadyPaid() public {
        vm.prank(operator);
        maclear.sendBonus(user1);

        address recovery = makeAddr("recoveryWallet");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user1, recovery);

        address[] memory users = new address[](2);
        users[0] = recovery;
        users[1] = user2;

        vm.prank(operator);
        maclear.sendBonusBatch(users);

        assertEq(usdc.balanceOf(recovery), 0, "the replacement wallet was paid a second time");
        assertEq(usdc.balanceOf(user2), BONUS, "and the batch stopped instead of going on");
    }

    /// @dev Paying a superseded wallet sends the money to the recovery address, not to the wallet
    ///      named in the call: the chain decides where it lands.
    function test_theBonusFollowsTheChainToTheRecoveryWallet() public {
        address recovery = makeAddr("recoveryWallet");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user1, recovery);

        vm.prank(operator);
        maclear.sendBonus(user1);

        assertEq(usdc.balanceOf(user1), 0, "the superseded wallet was paid");
        assertEq(usdc.balanceOf(recovery), BONUS, "the recovery address got nothing");
        assertTrue(maclear.isClaimed(user1), "and the record was still written");
    }

    /// @dev A frozen account takes no money out, and a bonus is money out.
    function test_aFrozenAccountIsRefused() public {
        vm.prank(operator);
        managerRegistry.freeze(user1);

        vm.prank(operator);
        vm.expectRevert("Account frozen");
        maclear.sendBonus(user1);

        assertFalse(maclear.isClaimed(user1), "and nothing was written against them");
    }

    /// @dev Read on the address the money reaches, not on the one named in the call: the live end
    ///      of a recovery chain is what gets frozen, while the superseded wallet is cleared.
    function test_aFrozenRecoveryWalletBlocksTheBonusForTheOldOne() public {
        address recovery = makeAddr("recoveryWallet");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(user1, recovery);

        vm.prank(operator);
        managerRegistry.freeze(recovery);

        vm.prank(operator);
        vm.expectRevert("Account frozen");
        maclear.sendBonus(user1);
    }
}
