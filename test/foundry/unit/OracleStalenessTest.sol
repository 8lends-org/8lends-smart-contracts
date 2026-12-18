// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "../EscrowSetup.sol";
import {AmlEscrow} from "../../../contracts/escrow/AmlEscrow.sol";
import {IOracle} from "../../../contracts/interfaces/protocol/IOracle.sol";

/// @notice Mock oracle that allows configuring priceSource and updatedAt timestamps
contract MockOracleWithStaleness {
    uint8 public constant priceDecimals = 8;

    struct Config {
        uint256 price;
        IOracle.PriceSource priceSource;
        uint256 pythUpdatedAt;
        uint256 chainLinkUpdatedAt;
    }

    mapping(address => Config) public configs;

    function setConfig(
        address _token,
        uint256 _price,
        IOracle.PriceSource _priceSource,
        uint256 _pythUpdatedAt,
        uint256 _chainLinkUpdatedAt
    ) external {
        configs[_token] = Config(_price, _priceSource, _pythUpdatedAt, _chainLinkUpdatedAt);
    }

    function getPrice(address _token) external view returns (IOracle.PriceResult memory result) {
        Config memory c = configs[_token];
        result.price = c.price;
        result.priceSource = c.priceSource;
        result.pythUpdatedAt = c.pythUpdatedAt;
        result.chainLinkUpdatedAt = c.chainLinkUpdatedAt;
        result.pythPrice = c.priceSource == IOracle.PriceSource.Pyth ? c.price : 0;
        result.chainLinkPrice = c.priceSource == IOracle.PriceSource.ChainLink ? c.price : 0;
        result.uniswapPrice = c.priceSource == IOracle.PriceSource.Uniswap ? c.price : 0;
    }
}

contract OracleStalenessTest is EscrowSetup {
    MockOracleWithStaleness public staleOracle;

    function setUp() public override {
        super.setUp();
        staleOracle = new MockOracleWithStaleness();
    }

    // ─────────────────────────────────────────────────────────────────────────
    // No source answers: investing and refunds go on with USDC 1:1, the KYC-less cap refuses
    // ─────────────────────────────────────────────────────────────────────────

    function _investSigned(uint256 pid, uint256 amount) internal {
        vm.prank(owner);
        usdc.mint(investor, amount);
        vm.prank(investor);
        usdc.approve(address(fundraise), amount);
        uint256 nonce = fundraise.userNonces(investor) + 1;
        bytes memory sig = _signInvest(investor, pid, amount, nonce, inviter);
        vm.prank(investor);
        fundraise.investUpdateV2(pid, amount, nonce, sig, inviter);
    }

    function test_noPrice_investAndRefund_goOn() public {
        uint256 pid = _createProject(100e6, 10_000e6);

        // Counted while a price was there; the refund comes after every source went quiet.
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 300e6, inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(investor, reqId);
        assertEq(fundraise.allTimeInvestedUSD(investor), 300e6);

        vm.prank(owner);
        fundraise.setOracle(address(staleOracle));
        staleOracle.setConfig(address(usdc), 0, IOracle.PriceSource.None, 0, 0);

        _investSigned(pid, 200e6);
        assertEq(fundraise.allTimeInvestedUSD(investor), 300e6, "a direct invest is not counted");

        vm.prank(manager);
        fundraise.cancelProject(pid);
        vm.prank(investor);
        fundraise.withdrawInvestment(pid, investor);
        assertEq(fundraise.allTimeInvestedUSD(investor), 0, "the refund takes it back 1:1");
    }

    function test_noPrice_investFromEscrow_reverts() public {
        vm.prank(owner);
        fundraise.setOracle(address(staleOracle));
        staleOracle.setConfig(address(usdc), 0, IOracle.PriceSource.None, 0, 0);

        uint256 pid = _createProject(100e6, 10_000e6);
        AmlEscrow escrow = _createEscrow(investor);
        uint256 reqId = _escrowInvest(escrow, investor, pid, 100e6, inviter);

        vm.prank(backend);
        vm.expectRevert(Fundraise.LoanTokenPriceZero.selector);
        escrowFactory.approveInvest(investor, reqId);
    }

    function test_noPrice_kycLessInvestable_reverts() public {
        vm.prank(owner);
        fundraise.setOracle(address(staleOracle));
        staleOracle.setConfig(address(usdc), 0, IOracle.PriceSource.None, 0, 0);
        uint256 pid = _createProject(100e6, 10_000e6);

        vm.expectRevert(Fundraise.LoanTokenPriceZero.selector);
        fundraise.kycLessInvestable(pid, investor, 100e6);
    }
}
