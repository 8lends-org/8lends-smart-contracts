// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../EscrowSetup.sol";

contract FundraiseUpgradeAmlTest is EscrowSetup {
    // ─────────────────────────────────────────────────────────────────────────
    // GAP-063: upgrade preserves allTimeInvestedUSD
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP063_upgradePreserves_allTimeInvestedUSD() public {
        // GAP-063: upgrade preserves allTimeInvestedUSD
        uint256 pid = _createProject(100e6, 10_000e6);
        _kycLessInvest(investor, pid, 300e6);

        uint256 usdBefore = fundraise.allTimeInvestedUSD(investor);
        assertEq(usdBefore, 300e6);

        Fundraise newImpl = new Fundraise();
        vm.prank(owner);
        fundraise.upgradeToAndCall(address(newImpl), "");

        assertEq(fundraise.allTimeInvestedUSD(investor), usdBefore, "allTimeInvestedUSD must be preserved");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-064: upgrade preserves oracle
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP064_upgradePreserves_oracle() public {
        // GAP-064: upgrade preserves oracle
        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));

        address oracleBefore = fundraise.oracle();
        assertEq(oracleBefore, address(mockOracle));

        Fundraise newImpl = new Fundraise();
        vm.prank(owner);
        fundraise.upgradeToAndCall(address(newImpl), "");

        assertEq(fundraise.oracle(), oracleBefore, "oracle must be preserved");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-066: storage slot verification
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP066_storageSlotVerification() public {
        uint256 pid = _createProject(100e6, 10_000e6);
        _kycLessInvest(investor, pid, 100e6);

        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));

        Fundraise newImpl = new Fundraise();
        vm.prank(owner);
        fundraise.upgradeToAndCall(address(newImpl), "");

        assertEq(fundraise.oracle(), address(mockOracle), "oracle slot preserved");
        assertEq(fundraise.allTimeInvestedUSD(investor), 100e6, "allTimeInvestedUSD mapping preserved");
        assertEq(fundraise.amlGateway(), address(escrowFactory), "amlGateway slot preserved");
    }
}
