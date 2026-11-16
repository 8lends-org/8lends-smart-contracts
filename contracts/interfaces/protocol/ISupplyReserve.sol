// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

interface ISupplyReserve {
    event AllowanceSet(address indexed recipient, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event RecipientSet(address indexed previous, address indexed recipient);
    event Rescued(address indexed asset, address indexed to, uint256 amount);

    function allowance() external view returns (uint256);
    function inventory() external view returns (uint256);
    function owner() external view returns (address);
    function recipient() external view returns (address);
    function renounceOwnership() external;
    function rescue(address _asset, address _to, uint256 _amount) external;
    function setAllowance(uint256 _amount) external;
    function setRecipient(address _recipient) external;
    function token() external view returns (address);
    function transferOwnership(address newOwner) external;
}
