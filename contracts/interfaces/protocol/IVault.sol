// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

interface IVault {
    function contribute(uint256 _amount) external;
    function floor() external view returns (uint256);
}
