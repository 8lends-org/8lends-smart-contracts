// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "../interfaces/external/IAggregatorV3Interface.sol";
import "../interfaces/external/IUniswapV3Pool.sol";
import "./lib/TickMath.sol";
import "./lib/FullMath.sol";

/// @title Oracle: USD price from Chainlink, else Uniswap V3 TWAP
/// @notice getPrice(token): Chainlink while its answer is within the token's max age, else Uniswap.
/// Pyth is not read; its storage is kept for upgrade safety.
/// @author 8lends team
contract Oracle is Initializable, UUPSUpgradeable, OwnableUpgradeable {
    enum PriceSource {
        None,
        Pyth,
        ChainLink,
        Uniswap
    }

    uint8 public priceDecimals;
    uint256 public pythMaxAgeSec;
    uint256 public chainLinkMaxAgeSec;

    struct PriceResult {
        uint256 pythPrice;
        uint256 chainLinkPrice;
        uint256 uniswapPrice;
        uint256 price;
        PriceSource priceSource;
        uint256 pythUpdatedAt;
        uint256 chainLinkUpdatedAt;
    }

    address public pyth;

    mapping(address => address) public chainlinkFeeds;
    mapping(address => bytes32) public pythPriceIds;
    /// @notice Only Uniswap V3 pools: the price is their TWAP, which a flash loan cannot move within one transaction.
    /// Anything else, a V2 pair included, reads as no price.
    mapping(address => address) public uniswapPools;
    uint256 public twapWindowSeconds;
    /// @dev Max allowed deviation between sources, in percent (e.g. 5 = 5%).
    uint256 public maxPriceChangePercent;
    /// @notice Per-token Chainlink max age in seconds; zero falls back to chainLinkMaxAgeSec.
    mapping(address => uint256) public chainLinkMaxAgeOf;
    /// @notice Chainlink L2 sequencer uptime feed; zero means no sequencer to watch.
    address public sequencerUptimeFeed;
    /// @notice The dollar stablecoin a Uniswap pool must quote in: the pool's price in it is taken as USD.
    address public usdc;

    /// @notice After the sequencer comes back, prices are not trusted for solvency for as long as it was down,
    /// but at least MIN_SEQUENCER_GRACE and at most MAX_SEQUENCER_GRACE.
    uint256 public constant MIN_SEQUENCER_GRACE = 10 minutes;
    uint256 public constant MAX_SEQUENCER_GRACE = 1 hours;

    event ChainlinkFeedSet(address indexed token, address feed);
    event UniswapPoolSet(address indexed token, address pool);
    event TwapWindowSecondsSet(uint256 sec);
    event PriceDecimalsSet(uint8 decimals);
    event ChainLinkMaxAgeSecSet(uint256 sec);
    event MaxPriceChangePercentSet(uint256 percent);
    event ChainLinkMaxAgeOfSet(address indexed token, uint256 sec);
    event SequencerUptimeFeedSet(address feed);
    event UsdcSet(address token);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @param _owner Owner address
    function initialize(address _owner) public initializer {
        __Ownable_init(_owner);
        __UUPSUpgradeable_init();
        priceDecimals = 8;
        pythMaxAgeSec = 60;
        chainLinkMaxAgeSec = 60 * 60 * 24; // 24 hours
        twapWindowSeconds = 60 * 5; // 5 min; smaller window avoids 'OLD' on pools with short history
        maxPriceChangePercent = 5; // 5% max deviation
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    /// @notice Zero removes the pool. A non-zero pool must pair the token with usdc.
    function setUniswapPool(address _token, address _pool) external onlyOwner {
        if (_pool != address(0)) {
            require(_pool.code.length > 0, "Oracle: pool has no code");
            address quote = usdc;
            require(quote != address(0), "Oracle: USDC not set");
            address token0 = IUniswapV3Pool(_pool).token0();
            address token1 = IUniswapV3Pool(_pool).token1();
            require(
                (token0 == _token && token1 == quote) || (token0 == quote && token1 == _token),
                "Oracle: pool is not token/USDC"
            );
        }
        uniswapPools[_token] = _pool;
        emit UniswapPoolSet(_token, _pool);
    }

    /// @notice Pools set earlier against another token read as no price once this changes.
    function setUsdc(address _usdc) external onlyOwner {
        usdc = _usdc;
        emit UsdcSet(_usdc);
    }

    function setTwapWindowSeconds(uint256 _sec) external onlyOwner {
        twapWindowSeconds = _sec;
        emit TwapWindowSecondsSet(_sec);
    }

    function setChainlinkFeed(address _token, address _feed) external onlyOwner {
        chainlinkFeeds[_token] = _feed;
        emit ChainlinkFeedSet(_token, _feed);
    }

    function setPriceDecimals(uint8 _decimals) external onlyOwner {
        priceDecimals = _decimals;
        emit PriceDecimalsSet(_decimals);
    }

    function setChainLinkMaxAgeSec(uint256 _sec) external onlyOwner {
        chainLinkMaxAgeSec = _sec;
        emit ChainLinkMaxAgeSecSet(_sec);
    }

    /// @notice Chainlink max age for one token: its feed's heartbeat plus a margin. Zero restores the default.
    function setChainLinkMaxAgeOf(address _token, uint256 _sec) external onlyOwner {
        chainLinkMaxAgeOf[_token] = _sec;
        emit ChainLinkMaxAgeOfSet(_token, _sec);
    }

    /// @notice Zero feed turns the sequencer check off.
    function setSequencerUptimeFeed(address _feed) external onlyOwner {
        sequencerUptimeFeed = _feed;
        emit SequencerUptimeFeedSet(_feed);
    }

    /// @notice False while the sequencer is down, within the grace period after it is back, or when its feed cannot
    /// be read. True when no feed is set.
    function sequencerReady() external view returns (bool) {
        address feed = sequencerUptimeFeed;
        if (feed == address(0)) return true;
        try IAggregatorV3Interface(feed).latestRoundData() returns (
            uint80 roundId, int256 answer, uint256 startedAt, uint256, uint80
        ) {
            // answer 0 = up; startedAt is when the current status began, zero for an unusable round.
            if (answer != 0 || startedAt == 0 || startedAt > block.timestamp) return false;
            return block.timestamp - startedAt >= _sequencerGrace(feed, roundId, startedAt);
        } catch {
            return false;
        }
    }

    /// @dev The outage length read from the previous round, clamped to [MIN, MAX]. When that round cannot be read
    /// or is not an outage, MAX.
    function _sequencerGrace(address _feed, uint80 _roundId, uint256 _upSince) internal view returns (uint256) {
        if (_roundId == 0) return MAX_SEQUENCER_GRACE;
        try IAggregatorV3Interface(_feed).getRoundData(_roundId - 1) returns (
            uint80, int256 answer, uint256 downSince, uint256, uint80
        ) {
            if (answer != 1 || downSince == 0 || downSince > _upSince) return MAX_SEQUENCER_GRACE;
            uint256 outage = _upSince - downSince;
            if (outage < MIN_SEQUENCER_GRACE) return MIN_SEQUENCER_GRACE;
            if (outage > MAX_SEQUENCER_GRACE) return MAX_SEQUENCER_GRACE;
            return outage;
        } catch {
            return MAX_SEQUENCER_GRACE;
        }
    }

    /// @param _percent Max deviation in percent (e.g. 5 = 5%), <= 100.
    function setMaxPriceChangePercent(uint256 _percent) external onlyOwner {
        require(_percent <= 100, "Oracle: percent > 100");
        maxPriceChangePercent = _percent;
        emit MaxPriceChangePercentSet(_percent);
    }

    /// @dev Returns true if _price is within maxPriceChangePercent of _reference (in both directions).
    /// maxPriceChangePercent is integer percent (e.g. 5 = 5%).
    function _isWithinDeviation(uint256 _price, uint256 _reference) internal view returns (bool) {
        if (_reference == 0) return true;
        if (maxPriceChangePercent >= 100) return true;
        uint256 minAllowed = (_reference * (100 - maxPriceChangePercent)) / 100;
        uint256 maxAllowed = (_reference * (100 + maxPriceChangePercent)) / 100;
        return _price >= minAllowed && _price <= maxAllowed;
    }

    /// @notice Returns source prices (priceDecimals), the chosen price and its source; pyth fields are always zero.
    /// Only fresh sources are compared: a stale Chainlink answer neither wins nor vetoes Uniswap. Two fresh sources
    /// more than maxPriceChangePercent apart give price 0. Uniswap is read from the current block and is always fresh.
    function getPrice(address _token) external view returns (PriceResult memory result) {
        (result.chainLinkPrice, result.chainLinkUpdatedAt) = _getChainlinkPriceAndTime(_token);
        result.uniswapPrice = _getUniswapTwapPrice(_token);
        if (_isChainLinkFresh(_token, result.chainLinkPrice, result.chainLinkUpdatedAt)) {
            if (result.uniswapPrice == 0 || _isWithinDeviation(result.chainLinkPrice, result.uniswapPrice)) {
                result.price = result.chainLinkPrice;
                result.priceSource = PriceSource.ChainLink;
            }
            return result;
        }
        if (result.uniswapPrice > 0) {
            result.price = result.uniswapPrice;
            result.priceSource = PriceSource.Uniswap;
        }
        return result;
    }

    /// @notice Price range for a token (priceDecimals); (0, 0) when no source is fresh.
    /// A fresh Chainlink answer is the price, collapsed to one point, unless a fresh Uniswap price lies more than
    /// maxPriceChangePercent away; then the range spans both. Without a fresh Chainlink answer, Uniswap alone.
    /// Unlike getPrice, sources that disagree do not cancel each other: the caller takes the side that is safe for
    /// its action, so a gap between sources never stops it.
    function getPriceRange(address _token) external view returns (uint256 low, uint256 high) {
        (uint256 chainLinkPrice, uint256 updatedAt) = _getChainlinkPriceAndTime(_token);
        uint256 uniswapPrice = _getUniswapTwapPrice(_token);
        if (!_isChainLinkFresh(_token, chainLinkPrice, updatedAt)) return (uniswapPrice, uniswapPrice);
        if (uniswapPrice == 0 || _isWithinDeviation(uniswapPrice, chainLinkPrice)) return (chainLinkPrice, chainLinkPrice);
        return chainLinkPrice < uniswapPrice ? (chainLinkPrice, uniswapPrice) : (uniswapPrice, chainLinkPrice);
    }

    function _isChainLinkFresh(address _token, uint256 _price, uint256 _updatedAt) internal view returns (bool) {
        if (_price == 0 || _updatedAt == 0) return false;
        // A timestamp ahead of the block is not stale: accept it rather than underflow.
        if (_updatedAt >= block.timestamp) return true;
        uint256 maxAge = chainLinkMaxAgeOf[_token];
        if (maxAge == 0) maxAge = chainLinkMaxAgeSec;
        return block.timestamp - _updatedAt <= maxAge;
    }

    /// @dev Price and updatedAt from Chainlink (8 decimals); (0, 0) if not set or error.
    function _getChainlinkPriceAndTime(address _token) internal view returns (uint256 price, uint256 updatedAt) {
        address feed = chainlinkFeeds[_token];
        if (feed == address(0)) return (0, 0);
        try IAggregatorV3Interface(feed).latestRoundData() returns (
            uint80,
            int256 answer,
            uint256,
            uint256 updatedAt_,
            uint80
        ) {
            if (answer <= 0) return (0, 0);
            uint8 feedDecimals = IAggregatorV3Interface(feed).decimals();
            return (_toDecimals(uint256(answer), feedDecimals, priceDecimals), updatedAt_);
        } catch {
            return (0, 0);
        }
    }

    /// @dev Uniswap V3 TWAP over twapWindowSeconds (priceDecimals); 0 when no pool is set, the window is zero, the
    /// pool is not token/usdc or cannot be consulted. Never a spot price.
    function _getUniswapTwapPrice(address _token) internal view returns (uint256) {
        address poolAddr = uniswapPools[_token];
        if (poolAddr == address(0) || twapWindowSeconds == 0) return 0;
        try IUniswapV3Pool(poolAddr).token0() returns (address token0) {
            address token1 = IUniswapV3Pool(poolAddr).token1();
            address quoteToken = _token == token0 ? token1 : token0;
            if ((_token != token0 && _token != token1) || quoteToken != usdc) return 0;
            address baseToken = _token;
            uint8 baseDecimals = IERC20Metadata(baseToken).decimals();
            uint128 baseAmount = uint128(10 ** baseDecimals);
            (int24 arithmeticMeanTick, bool consultOk) = _consultV3Pool(poolAddr, uint32(twapWindowSeconds));
            if (!consultOk) return 0;
            uint256 quoteAmount = _getQuoteAtTick(arithmeticMeanTick, baseAmount, baseToken, quoteToken);
            if (quoteAmount == 0) return 0;
            uint8 quoteDecimals = IERC20Metadata(quoteToken).decimals();
            return _toDecimals(quoteAmount, quoteDecimals, priceDecimals);
        } catch {
            return 0;
        }
    }

    /// @dev Returns (arithmetic mean tick, true) or (0, false) if observe reverts (e.g. 'OLD' when window too large).
    function _consultV3Pool(address _pool, uint32 _secondsAgo) internal view returns (int24 arithmeticMeanTick, bool success) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = _secondsAgo;
        secondsAgos[1] = 0;
        try IUniswapV3Pool(_pool).observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            int56 delta = tickCumulatives[1] - tickCumulatives[0];
            arithmeticMeanTick = int24(delta / int56(int32(_secondsAgo)));
            if (delta < 0 && (delta % int56(int32(_secondsAgo)) != 0)) arithmeticMeanTick--;
            return (arithmeticMeanTick, true);
        } catch {
            return (0, false);
        }
    }

    function _getQuoteAtTick(int24 tick, uint128 baseAmount, address baseToken, address quoteToken)
        internal
        pure
        returns (uint256 quoteAmount)
    {
        uint160 sqrtRatioX96 = TickMath.getSqrtRatioAtTick(tick);
        if (sqrtRatioX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtRatioX96) * uint256(sqrtRatioX96);
            quoteAmount = baseToken < quoteToken
                ? FullMath.mulDiv(ratioX192, baseAmount, 1 << 192)
                : FullMath.mulDiv(1 << 192, baseAmount, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtRatioX96, sqrtRatioX96, 1 << 64);
            quoteAmount = baseToken < quoteToken
                ? FullMath.mulDiv(ratioX128, baseAmount, 1 << 128)
                : FullMath.mulDiv(1 << 128, baseAmount, ratioX128);
        }
    }

    function _toDecimals(uint256 _value, uint8 _from, uint8 _to) internal pure returns (uint256) {
        if (_from == _to) return _value;
        if (_from > _to) return _value / (10 ** (_from - _to));
        return _value * (10 ** (_to - _from));
    }

}
