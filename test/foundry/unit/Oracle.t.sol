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

/// @dev Uniswap V3 pool that reports a constant tick over any window.
contract PoolMock {
    address public token0;
    address public token1;
    int24 public tick;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function setTick(int24 _tick) external {
        tick = _tick;
    }

    function observe(uint32[] calldata secondsAgos) external view returns (int56[] memory cumulatives, uint160[] memory) {
        cumulatives = new int56[](secondsAgos.length);
        for (uint256 i; i < secondsAgos.length; i++) {
            cumulatives[i] = int56(tick) * int56(int64(1_000_000 - uint64(secondsAgos[i])));
        }
        return (cumulatives, new uint160[](secondsAgos.length));
    }
}

/// @dev V2-shaped pair: the same tokens and reserves, but no observe().
contract V2PairMock {
    address public token0;
    address public token1;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function getReserves() external pure returns (uint112, uint112, uint32) {
        return (1e18, 110e6, 0);
    }
}

contract OracleTest is Test {
    Oracle oracle;
    FeedMock feed;
    PoolMock pool;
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
        pool = new PoolMock(address(token), address(usd));
        oracle.setUsdc(address(usd));
    }

    function _chainlink(int256 price8, uint256 age) internal {
        feed.set(price8, block.timestamp - age, block.timestamp - age);
        oracle.setChainlinkFeed(address(token), address(feed));
    }

    /// @dev USD per token as a pool tick: log base 1.0001 of the raw usd/token ratio (1e-12 scale), signed by
    /// which of the two is token0. 103 USD and 110 USD are the only prices the tests need.
    function _uniswap(uint256 priceUsd6) internal {
        int24 t;
        if (priceUsd6 == 90e6) t = -231_323;
        else if (priceUsd6 == 103e6) t = -229_974;
        else if (priceUsd6 == 104e6) t = -229_877;
        else if (priceUsd6 == 110e6) t = -229_317;
        else revert("no tick for this price");
        pool.setTick(address(token) < address(usd) ? t : -t);
        oracle.setUniswapPool(address(token), address(pool));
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
        assertApproxEqRel(price, 110e8, 1e14);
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

    function _range() internal view returns (uint256 low, uint256 high) {
        return oracle.getPriceRange(address(token));
    }

    function test_range_twoFreshSourcesApart_spansBoth() public {
        _chainlink(100e8, 60);
        _uniswap(110e6);
        (uint256 low, uint256 high) = _range();
        assertEq(low, 100e8);
        assertApproxEqRel(high, 110e8, 1e14);
    }

    function test_range_uniswapWithinDeviation_isChainlink() public {
        _chainlink(100e8, 60);
        _uniswap(104e6);
        (uint256 low, uint256 high) = _range();
        assertEq(low, 100e8);
        assertEq(high, 100e8);
    }

    function test_range_uniswapBelowPastDeviation_spansBoth() public {
        _chainlink(100e8, 60);
        _uniswap(90e6);
        (uint256 low, uint256 high) = _range();
        assertApproxEqRel(low, 90e8, 1e14);
        assertEq(high, 100e8);
    }

    function test_range_staleChainlink_isLeftOut() public {
        _chainlink(100e8, 2 * DAY);
        _uniswap(110e6);
        (uint256 low, uint256 high) = _range();
        assertApproxEqRel(low, 110e8, 1e14);
        assertEq(high, low);
    }

    function test_range_oneSource_collapses() public {
        _chainlink(100e8, 60);
        (uint256 low, uint256 high) = _range();
        assertEq(low, 100e8);
        assertEq(high, 100e8);
    }

    function test_range_noFreshSource_isZero() public {
        _chainlink(100e8, 2 * DAY);
        (uint256 low, uint256 high) = _range();
        assertEq(low, 0);
        assertEq(high, 0);
    }

    function test_v2Pair_givesNoUniswapPrice() public {
        _chainlink(100e8, 2 * DAY);
        oracle.setUniswapPool(address(token), address(new V2PairMock(address(token), address(usd))));
        (uint256 price,) = _price();
        assertEq(price, 0);
    }

    /// @dev Uniswap orders a pool's tokens by address, so USDC is token0 or token1 depending on the other token.
    function test_usdcAsEitherPoolToken_givesUsdPrice() public {
        address[2] memory usdcAt = [address(0x1000), address(type(uint160).max - 0x1000)];
        for (uint256 i; i < 2; i++) {
            vm.etch(usdcAt[i], address(usd).code);
            oracle.setUsdc(usdcAt[i]);
            PoolMock p = new PoolMock(address(token), usdcAt[i]);
            p.setTick(address(token) < usdcAt[i] ? int24(-229_317) : int24(229_317));
            oracle.setUniswapPool(address(token), address(p));
            (uint256 price, Oracle.PriceSource source) = _price();
            assertApproxEqRel(price, 110e8, 1e14);
            assertEq(uint8(source), uint8(Oracle.PriceSource.Uniswap));
        }
    }

    function test_setUniswapPool_rejectsPoolNotAgainstUsdc() public {
        TokenMock weth = new TokenMock(18);
        PoolMock tokenWeth = new PoolMock(address(token), address(weth));
        PoolMock usdWeth = new PoolMock(address(usd), address(weth));

        vm.expectRevert("Oracle: pool is not token/USDC");
        oracle.setUniswapPool(address(token), address(tokenWeth));
        vm.expectRevert("Oracle: pool is not token/USDC");
        oracle.setUniswapPool(address(token), address(usdWeth));
    }

    function test_setUniswapPool_needsUsdc() public {
        oracle.setUsdc(address(0));
        vm.expectRevert("Oracle: USDC not set");
        oracle.setUniswapPool(address(token), address(pool));
    }

    function test_changedUsdc_poolGivesNoPrice() public {
        _chainlink(100e8, 2 * DAY);
        _uniswap(110e6);
        oracle.setUsdc(address(new TokenMock(6)));
        (uint256 price,) = _price();
        assertEq(price, 0);
    }

    function test_setUniswapPool_rejectsAddressWithoutCode() public {
        vm.expectRevert("Oracle: pool has no code");
        oracle.setUniswapPool(address(token), address(1));

        oracle.setUniswapPool(address(token), address(pool));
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
