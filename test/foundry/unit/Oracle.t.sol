// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import { Oracle } from "../../../contracts/oracle/Oracle.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

contract FeedMock {
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;
    bool public broken;

    function set(int256 _answer, uint256 _startedAt, uint256 _updatedAt) external {
        (answer, startedAt, updatedAt) = (_answer, _startedAt, _updatedAt);
    }

    function setBroken(bool _broken) external {
        broken = _broken;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "broken");
        return (1, answer, startedAt, updatedAt, 1);
    }
}

/// @dev Uptime feed with history: getRoundData serves earlier rounds, as the real proxy does.
contract UptimeFeedMock {
    struct Round {
        int256 answer;
        uint256 startedAt;
    }

    mapping(uint80 => Round) internal rounds;
    uint80 public latest;
    bool public broken;
    bool public historyBroken;

    /// @param _answer 0 = up, 1 = down; each call opens the next round.
    function push(int256 _answer, uint256 _startedAt) external {
        rounds[++latest] = Round(_answer, _startedAt);
    }

    function setBroken(bool _broken, bool _historyBroken) external {
        (broken, historyBroken) = (_broken, _historyBroken);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "broken");
        Round memory r = rounds[latest];
        return (latest, r.answer, r.startedAt, r.startedAt, latest);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!historyBroken && id != 0 && id <= latest, "no round");
        Round memory r = rounds[id];
        return (id, r.answer, r.startedAt, r.startedAt, id);
    }
}

contract TokenMock {
    uint8 public immutable decimals;

    constructor(uint8 _decimals) {
        decimals = _decimals;
    }
}

/// @dev V2-shaped pair: no observe(), so the oracle falls through to getReserves.
contract PairMock {
    address public token0;
    address public token1;
    uint112 internal r0;
    uint112 internal r1;

    constructor(address _token0, address _token1) {
        (token0, token1) = (_token0, _token1);
    }

    function setReserves(uint112 _r0, uint112 _r1) external {
        (r0, r1) = (_r0, _r1);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (r0, r1, uint32(block.timestamp));
    }
}

contract OracleTest is Test {
    Oracle oracle;
    FeedMock feed;
    PairMock pair;
    TokenMock token; // 18 decimals
    TokenMock usd; // 6 decimals

    uint256 constant DAY = 86_400;

    function setUp() public {
        vm.warp(10 * DAY);
        oracle = Oracle(
            address(new ERC1967Proxy(address(new Oracle()), abi.encodeCall(Oracle.initialize, (address(this)))))
        );
        token = new TokenMock(18);
        usd = new TokenMock(6);
        feed = new FeedMock();
        pair = new PairMock(address(token), address(usd));
        oracle.setTwapWindowSeconds(0);
    }

    function _chainlink(int256 price8, uint256 age) internal {
        feed.set(price8, block.timestamp - age, block.timestamp - age);
        oracle.setChainlinkFeed(address(token), address(feed));
    }

    function _uniswap(uint256 priceUsd6) internal {
        pair.setReserves(1e18, uint112(priceUsd6));
        oracle.setUniswapPool(address(token), address(pair));
    }

    function _price() internal view returns (uint256 price, Oracle.PriceSource source) {
        Oracle.PriceResult memory r = oracle.getPrice(address(token));
        return (r.price, r.priceSource);
    }

    function test_freshChainlinkAlone_wins() public {
        _chainlink(100e8, 60);
        (uint256 price, Oracle.PriceSource source) = _price();
        assertEq(price, 100e8);
        assertEq(uint8(source), uint8(Oracle.PriceSource.ChainLink));
    }

    function test_freshChainlinkAgreeingWithUniswap_wins() public {
        _chainlink(100e8, 60);
        _uniswap(103e6);
        (uint256 price, Oracle.PriceSource source) = _price();
        assertEq(price, 100e8);
        assertEq(uint8(source), uint8(Oracle.PriceSource.ChainLink));
    }

    function test_twoFreshSourcesApart_giveNoPrice() public {
        _chainlink(100e8, 60);
        _uniswap(110e6);
        (uint256 price, Oracle.PriceSource source) = _price();
        assertEq(price, 0);
        assertEq(uint8(source), uint8(Oracle.PriceSource.None));
    }

    function test_staleChainlink_doesNotVetoUniswap() public {
        _chainlink(100e8, 2 * DAY);
        _uniswap(110e6);
        (uint256 price, Oracle.PriceSource source) = _price();
        assertEq(price, 110e8);
        assertEq(uint8(source), uint8(Oracle.PriceSource.Uniswap));
    }

    function test_staleChainlinkAlone_givesNoPrice() public {
        _chainlink(100e8, 2 * DAY);
        (uint256 price,) = _price();
        assertEq(price, 0);
    }

    function test_perTokenMaxAge_overridesDefault() public {
        _chainlink(100e8, 2 * DAY);
        oracle.setChainLinkMaxAgeOf(address(token), 3 * DAY);
        (uint256 price,) = _price();
        assertEq(price, 100e8);

        oracle.setChainLinkMaxAgeOf(address(token), 0);
        (price,) = _price();
        assertEq(price, 0);
    }

    function test_setUniswapPool_rejectsAddressWithoutCode() public {
        vm.expectRevert("Oracle: pool has no code");
        oracle.setUniswapPool(address(token), address(1));

        oracle.setUniswapPool(address(token), address(pair));
        oracle.setUniswapPool(address(token), address(0));
        assertEq(oracle.uniswapPools(address(token)), address(0));
    }

    function test_chainlinkTimestampAheadOfBlock_isAccepted() public {
        feed.set(100e8, block.timestamp + 30, block.timestamp + 30);
        oracle.setChainlinkFeed(address(token), address(feed));
        (uint256 price,) = _price();
        assertEq(price, 100e8);
    }

    function test_sequencerReady_noFeed_isReady() public view {
        assertTrue(oracle.sequencerReady());
    }

    /// @dev Up since `upAgo` seconds after an outage of `outage` seconds.
    function _afterOutage(uint256 outage, uint256 upAgo) internal returns (UptimeFeedMock seq) {
        seq = new UptimeFeedMock();
        oracle.setSequencerUptimeFeed(address(seq));
        seq.push(0, block.timestamp - 5 * DAY);
        seq.push(1, block.timestamp - upAgo - outage);
        seq.push(0, block.timestamp - upAgo);
    }

    function test_sequencer_down_isNotReady() public {
        UptimeFeedMock seq = new UptimeFeedMock();
        oracle.setSequencerUptimeFeed(address(seq));
        seq.push(0, block.timestamp - 5 * DAY);
        seq.push(1, block.timestamp - DAY);
        assertFalse(oracle.sequencerReady());
    }

    function test_sequencer_graceEqualsOutage() public {
        _afterOutage(30 minutes, 30 minutes);
        assertTrue(oracle.sequencerReady(), "waited as long as it was down");

        _afterOutage(30 minutes, 30 minutes - 1);
        assertFalse(oracle.sequencerReady(), "one second short");
    }

    function test_sequencer_shortOutage_waitsTheMinimum() public {
        // A 2.5-minute outage still waits the 10-minute minimum.
        _afterOutage(150, 10 minutes - 1);
        assertFalse(oracle.sequencerReady());
        _afterOutage(150, 10 minutes);
        assertTrue(oracle.sequencerReady());
    }

    function test_sequencer_longOutage_waitsAtMostAnHour() public {
        _afterOutage(3 hours, 1 hours - 1);
        assertFalse(oracle.sequencerReady());
        _afterOutage(3 hours, 1 hours);
        assertTrue(oracle.sequencerReady());
    }

    function test_sequencer_unreadableHistory_waitsAnHour() public {
        UptimeFeedMock seq = _afterOutage(5 minutes, 30 minutes);
        seq.setBroken(false, true);
        assertFalse(oracle.sequencerReady(), "no history: the full hour");

        seq = _afterOutage(5 minutes, 1 hours);
        seq.setBroken(false, true);
        assertTrue(oracle.sequencerReady());
    }

    function test_sequencer_previousRoundNotAnOutage_waitsAnHour() public {
        // First round of a feed: nothing before it.
        UptimeFeedMock seq = new UptimeFeedMock();
        oracle.setSequencerUptimeFeed(address(seq));
        seq.push(0, block.timestamp - 30 minutes);
        assertFalse(oracle.sequencerReady());
    }

    function test_sequencer_unusableOrUnreadable_isNotReady() public {
        UptimeFeedMock seq = new UptimeFeedMock();
        oracle.setSequencerUptimeFeed(address(seq));
        seq.push(0, 0);
        assertFalse(oracle.sequencerReady(), "unusable round");

        seq.push(0, block.timestamp - DAY);
        seq.setBroken(true, false);
        assertFalse(oracle.sequencerReady(), "feed unreadable");
    }
}
