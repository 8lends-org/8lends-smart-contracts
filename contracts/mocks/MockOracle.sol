// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "./interfaces/IOracle.sol";

/// @notice Mock Oracle for tests: set price per token, getPrice returns it.
contract MockOracle {
    uint8 public constant priceDecimals = 8;
    mapping(address => uint256) public prices;

    bool public sequencerDown;

    function setPrice(address _token, uint256 _price) external {
        prices[_token] = _price;
    }

    function setSequencerDown(bool _down) external {
        sequencerDown = _down;
    }

    function sequencerReady() external view returns (bool) {
        return !sequencerDown;
    }

    /// @dev Second source per token; zero means the token has one source and the range collapses to its price.
    mapping(address => uint256) public secondPrices;

    function setSecondPrice(address _token, uint256 _price) external {
        secondPrices[_token] = _price;
    }

    function getPriceRange(address _token) external view returns (uint256 low, uint256 high) {
        (low, high) = (prices[_token], prices[_token]);
        uint256 second = secondPrices[_token];
        if (second > 0) {
            if (low == 0 || second < low) low = second;
            if (second > high) high = second;
        }
    }

    function getPrice(address _token) external view returns (IOracle.PriceResult memory result) {
        result.price = prices[_token];
        result.priceSource = IOracle.PriceSource.ChainLink;
        result.pythPrice = 0;
        result.chainLinkPrice = prices[_token];
        result.uniswapPrice = 0;
        result.pythUpdatedAt = 0;
        result.chainLinkUpdatedAt = block.timestamp;
    }
}
