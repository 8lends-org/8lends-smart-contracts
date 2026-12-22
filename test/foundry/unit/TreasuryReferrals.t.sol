// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {ITreasuryReferrals} from "../../../contracts/interfaces/protocol/ITreasuryReferrals.sol";

contract TreasuryReferralsTest is Setup {
    address referralsAddr;

    function setUp() public override {
        super.setUp();
        referralsAddr = makeAddr("referrals");
        vm.startPrank(owner);
        treasury.initializeReferrals(address(managerRegistry), address(usdc));
        treasury.setReferrals(referralsAddr);
        treasury.setReferralsLimit(1_000e6);
        usdc.mint(address(treasury), 10_000e6);
        vm.stopPrank();
        vm.warp(1_797_292_800); // 15.12.2026 00:00 UTC
    }

    function test_setLimit_adminOrOwner_upToMax() public {
        vm.prank(admin);
        treasury.setReferralsLimit(3_000e6);
        assertEq(treasury.referralsLimit(), 3_000e6);

        vm.prank(owner);
        vm.expectRevert(Treasury.AboveMaxLimit.selector);
        treasury.setReferralsLimit(3_000e6 + 1);

        vm.prank(manager);
        vm.expectRevert(Treasury.NotAdminOrOwner.selector);
        treasury.setReferralsLimit(1);
    }

    function test_zeroLimit_stopsFunding() public {
        vm.prank(owner);
        treasury.setReferralsLimit(0);
        assertEq(treasury.referralsAvailable(), 0);
        vm.prank(operator);
        vm.expectRevert(Treasury.AboveMonthlyLimit.selector);
        treasury.fundReferrals(1);
    }

    function test_loweredLimit_belowSent_leavesNothing() public {
        vm.prank(operator);
        treasury.fundReferrals(800e6);
        vm.prank(owner);
        treasury.setReferralsLimit(500e6);
        assertEq(treasury.referralsAvailable(), 0);
    }

    function test_fund_withinLimit_andEventCarriesTheMonth() public {
        vm.expectEmit(false, false, false, true, address(treasury));
        emit ITreasuryReferrals.ReferralsFunded(600e6, 24_323, 600e6);
        vm.prank(operator);
        treasury.fundReferrals(600e6);
        assertEq(usdc.balanceOf(referralsAddr), 600e6);
        assertEq(treasury.referralsAvailable(), 400e6);

        vm.prank(operator);
        vm.expectRevert(Treasury.AboveMonthlyLimit.selector);
        treasury.fundReferrals(401e6);
    }

    function test_limit_resetsOnTheFirstOfTheMonth() public {
        vm.prank(operator);
        treasury.fundReferrals(1_000e6);

        vm.warp(1_798_761_599); // 31.12.2026 23:59:59
        assertEq(treasury.referralsAvailable(), 0);
        vm.warp(1_798_761_600); // 01.01.2027 00:00:00
        assertEq(treasury.referralsAvailable(), 1_000e6);

        vm.expectEmit(false, false, false, true, address(treasury));
        emit ITreasuryReferrals.ReferralsFunded(1_000e6, 24_324, 1_000e6);
        vm.prank(operator);
        treasury.fundReferrals(1_000e6);
    }

    function test_month_acrossLeapYears() public {
        uint256[2][3] memory cases = [
            [uint256(1_835_395_200), 2028 * 12 + 1], // 29.02.2028
            [uint256(1_709_251_200), 2024 * 12 + 2], // 01.03.2024
            [uint256(1_798_761_599), 2026 * 12 + 11]
        ];
        for (uint256 i; i < cases.length; ++i) {
            vm.warp(cases[i][0]);
            vm.prank(operator);
            treasury.fundReferrals(1);
            assertEq(treasury.referralsMonth(), cases[i][1]);
        }
    }

    function test_withdraw_emits() public {
        vm.expectEmit(true, false, false, true, address(treasury));
        emit Treasury.Withdrawn(address(usdc), 1e6, owner);
        vm.prank(owner);
        treasury.withdraw(address(usdc), 1e6, owner);
    }

    function test_roles() public {
        vm.prank(manager);
        vm.expectRevert(Treasury.NotOperator.selector);
        treasury.fundReferrals(1);

        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        treasury.setReferrals(attacker);
        vm.stopPrank();

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        treasury.initializeReferrals(address(managerRegistry), address(usdc));
    }

    function test_zeroAddresses_revert() public {
        vm.startPrank(owner);
        vm.expectRevert(Treasury.ZeroAddress.selector);
        treasury.setReferrals(address(0));
        Treasury fresh = _freshTreasury();
        vm.expectRevert(Treasury.ZeroAddress.selector);
        fresh.initializeReferrals(address(0), address(usdc));
        vm.stopPrank();
    }

    function test_noRecipient_reverts() public {
        Treasury fresh = _freshTreasury();
        fresh.initializeReferrals(address(managerRegistry), address(usdc));
        fresh.setReferralsLimit(1);
        vm.prank(operator);
        vm.expectRevert(Treasury.ZeroAddress.selector);
        fresh.fundReferrals(1);
    }

    function _freshTreasury() internal returns (Treasury) {
        bytes memory init = abi.encodeCall(Treasury.initialize, ());
        return Treasury(address(new ERC1967Proxy(address(new Treasury()), init)));
    }
}
