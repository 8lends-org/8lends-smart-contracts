// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../Setup.sol";
import {AmlEscrow} from "../../../contracts/escrow/AmlEscrow.sol";
import {EscrowFactory} from "../../../contracts/escrow/EscrowFactory.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

contract FundraiseUpgradeAmlTest is Setup {
    AmlEscrow public escrowImpl;
    EscrowFactory public escrowFactory;

    function setUp() public override {
        super.setUp();

        escrowImpl = new AmlEscrow();
        EscrowFactory factoryImpl = new EscrowFactory();
        bytes memory initData = abi.encodeCall(
            EscrowFactory.initialize,
            (address(escrowImpl), address(fundraise), address(usdc), address(managerRegistry))
        );
        ERC1967Proxy proxy = new ERC1967Proxy(address(factoryImpl), initData);
        escrowFactory = EscrowFactory(address(proxy));
        vm.prank(owner);
        managerRegistry.setOperatorStatus(backend, true);

        vm.prank(owner);
        fundraise.setAmlGateway(address(escrowFactory));
    }

    /// @dev The one path that counts: an escrow request the backend approves.
    function _kycLessInvest(address _user, uint256 _pid, uint256 _amount) internal {
        vm.prank(_user);
        AmlEscrow esc = AmlEscrow(escrowFactory.createEscrow(_user));
        vm.prank(owner);
        usdc.mint(_user, _amount);
        vm.prank(_user);
        usdc.approve(address(esc), _amount);
        uint256 reqId = esc.getRequestCount();
        vm.prank(_user);
        esc.invest(_pid, _amount, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(_user, reqId);
    }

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
