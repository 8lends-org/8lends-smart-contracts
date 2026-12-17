// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../Setup.sol";
import {AmlEscrow} from "../../../contracts/escrow/AmlEscrow.sol";
import {EscrowFactory} from "../../../contracts/escrow/EscrowFactory.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

contract AllTimeInvestedUSDTest is Setup {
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
        address existing = escrowFactory.getEscrowAddress(_user);
        AmlEscrow esc;
        if (existing.code.length == 0) {
            vm.prank(_user);
            esc = AmlEscrow(escrowFactory.createEscrow(_user));
        } else {
            esc = AmlEscrow(existing);
        }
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
    // GAP-010: investFromEscrow increments allTimeInvestedUSD; a direct invest does not
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP010_escrowInvest_incrementsAllTimeInvestedUSD() public {
        uint256 pid = _createProject(100e6, 10_000e6);

        assertEq(fundraise.allTimeInvestedUSD(investor), 0, "should start at 0");

        _kycLessInvest(investor, pid, 300e6);

        assertEq(fundraise.allTimeInvestedUSD(investor), 300e6, "allTimeInvestedUSD should be 300e6");
    }

    /// @dev The cap is for investors without KYC only, so a KYC investment leaves it alone.
    function test_GAP010_directInvest_doesNotCount() public {
        uint256 pid = _createProject(100e6, 10_000e6);

        _investAs(investor, pid, 300e6, inviter);

        assertEq(fundraise.allTimeInvestedUSD(investor), 0);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-012: withdrawInvestment: allTimeInvestedUSD decremented correctly
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP012_withdrawInvestment_decrementsAllTimeInvestedUSD() public {
        // GAP-012: withdrawInvestment: allTimeInvestedUSD decremented correctly
        uint256 pid = _createProject(100e6, 10_000e6);
        _kycLessInvest(investor, pid, 300e6);
        assertEq(fundraise.allTimeInvestedUSD(investor), 300e6);

        // Cancel the project
        vm.prank(manager);
        fundraise.cancelProject(pid);

        // Withdraw
        vm.prank(investor);
        fundraise.withdrawInvestment(pid, investor);

        assertEq(fundraise.allTimeInvestedUSD(investor), 0, "allTimeInvestedUSD should be 0 after withdraw");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-013: withdrawInvestment: underflow protection
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP013_withdrawInvestment_underflowProtection() public {
        // GAP-013: withdrawInvestment: underflow protection — allTimeInvestedUSD < usdValue → clamp to 0
        // Invest at a low oracle price, then raise it before the withdrawal, so the withdrawal is
        // worth more USD than was counted in.

        // Step 1: Set oracle with low price (0.5 USD = 5e7 in 8 decimals)
        vm.startPrank(owner);
        fundraise.setOracle(address(mockOracle));
        vm.stopPrank();
        mockOracle.setPrice(address(usdc), 5e7); // 0.5 USD

        uint256 pid = _createProject(100e6, 10_000e6);
        _kycLessInvest(investor, pid, 300e6);

        // allTimeInvestedUSD = mulDiv(300e6, 5e7 * 1e6, 10^14) = mulDiv(300e6, 5e13, 1e14) = 150e6
        assertEq(fundraise.allTimeInvestedUSD(investor), 150e6, "should be 150e6 at 0.5 price");

        // Step 2: Change price to 2 USD before withdraw
        mockOracle.setPrice(address(usdc), 2e8); // 2 USD

        // Cancel and withdraw
        vm.prank(manager);
        fundraise.cancelProject(pid);

        vm.prank(investor);
        fundraise.withdrawInvestment(pid, investor);

        // _tryToUSD at 2 USD: mulDiv(300e6, 2e8 * 1e6, 1e14) = mulDiv(300e6, 2e14, 1e14) = 600e6
        // 150e6 < 600e6 → clamp to 0
        assertEq(fundraise.allTimeInvestedUSD(investor), 0, "should clamp to 0 on underflow");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-014: withdrawInvestment: oracle price changed — asymmetric
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP014_withdrawInvestment_priceChanged_asymmetric() public {
        // GAP-014: withdrawInvestment: oracle price changed between invest and withdraw
        vm.prank(owner);
        fundraise.setOracle(address(mockOracle));

        // Invest at price = 1 USD
        mockOracle.setPrice(address(usdc), 1e8);
        uint256 pid = _createProject(100e6, 10_000e6);
        _kycLessInvest(investor, pid, 200e6);
        assertEq(fundraise.allTimeInvestedUSD(investor), 200e6);

        // Change price to 0.8 USD before withdraw
        mockOracle.setPrice(address(usdc), 8e7); // 0.8 USD

        vm.prank(manager);
        fundraise.cancelProject(pid);

        vm.prank(investor);
        fundraise.withdrawInvestment(pid, investor);

        // _tryToUSD at 0.8: mulDiv(200e6, 8e7 * 1e6, 1e14) = mulDiv(200e6, 8e13, 1e14) = 160e6
        // 200e6 - 160e6 = 40e6 remaining
        assertEq(fundraise.allTimeInvestedUSD(investor), 40e6, "asymmetric: should have 40e6 remaining");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // GAP-016: transferPosition: allTimeInvestedUSD not affected
    // ─────────────────────────────────────────────────────────────────────────

    function test_GAP016_transferPosition_allTimeInvestedUSD_notAffected() public {
        // GAP-016: transferPosition: same — allTimeInvestedUSD not affected
        uint256 pid = _createProject(100e6, 10_000e6);
        _kycLessInvest(investor, pid, 300e6);
        _investAs(investor2, pid, 9700e6, inviter);
        _fundProject(pid);

        uint256 usdBefore = fundraise.allTimeInvestedUSD(investor);
        assertEq(usdBefore, 300e6);

        address market = makeAddr("market2");
        vm.prank(owner);
        managerRegistry.setMarketAddress(market);

        vm.prank(market);
        fundraise.transferPosition(pid, investor, attacker, 0, 1);

        assertEq(fundraise.allTimeInvestedUSD(investor), usdBefore, "from: allTimeInvestedUSD unchanged");
        assertEq(fundraise.allTimeInvestedUSD(attacker), 0, "to: allTimeInvestedUSD should be 0");
    }
}
