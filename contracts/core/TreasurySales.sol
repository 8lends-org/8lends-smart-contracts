// SPDX-License-Identifier: MIT
// Compatible with OpenZeppelin Contracts ^5.0.0
pragma solidity ^0.8.23;

import "./Treasury.sol";

/// @dev Same logic as Treasury, separate instance for the markup from token sales. Name only differs.
contract TreasurySales is Treasury {}
