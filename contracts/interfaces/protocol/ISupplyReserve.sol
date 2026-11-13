// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

/**
 * @title ISupplyReserve
 * @notice Holds the 8LNDS that are out of circulation — the part of the supply the floor is not
 *         spread over — and lets it out by one route only: an allowance to a single recipient.
 * @dev The contract has no transfer function and cannot be upgraded. Everything that leaves does so
 *      because the recipient pulled it within its allowance, so two settings are the whole security
 *      model: who may pull, and how much. Neither waits: the recipient is the owner's own contract,
 *      so a delay on changing it would protect nothing, and lowering the allowance is the brake.
 */
interface ISupplyReserve {
    // ── Events ──

    /// @notice The recipient's allowance was rewritten — by `setAllowance`, or to zero for the
    ///         outgoing recipient when the recipient changes.
    event AllowanceSet(address indexed recipient, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event RecipientSet(address indexed previous, address indexed recipient);
    event Rescued(address indexed asset, address indexed to, uint256 amount);

    // ── Functions ──

    function allowance() external view returns (uint256);
    function inventory() external view returns (uint256);
    function owner() external view returns (address);
    /// @notice The one address allowed to pull inventory: the seller, or a successor reserve while
    ///         the inventory is being moved to it.
    function recipient() external view returns (address);
    function renounceOwnership() external;
    /// @dev Refuses the inventory token itself: an exception for it would be a second way out,
    ///      which is the one thing this contract exists to prevent.
    function rescue(address _asset, address _to, uint256 _amount) external;
    function setAllowance(uint256 _amount) external;
    /// @dev Sets the outgoing recipient's allowance to zero, so that two never hold one at once.
    function setRecipient(address _recipient) external;
    function token() external view returns (address);
    function transferOwnership(address newOwner) external;
}
