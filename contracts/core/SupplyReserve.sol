// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title SupplyReserve
 * @notice Holds the 8LNDS outside the denominator and lets it out only through an allowance to
 *         one recipient.
 * @dev Not upgradeable and with no transfer function, so the inventory has no other way out. A
 *      mistake is fixed by deploying a new reserve and pulling the inventory into it.
 */
contract SupplyReserve is Ownable {
    using SafeERC20 for IERC20;

    IERC20 public immutable token;

    /// @notice The one address allowed to pull inventory — the seller, or a successor reserve
    ///         during a migration.
    address public recipient;

    event RecipientSet(address indexed previous, address indexed recipient);
    event AllowanceSet(address indexed recipient, uint256 amount);
    event Rescued(address indexed asset, address indexed to, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error CannotRescueInventory();

    constructor(address _token) Ownable(msg.sender) {
        if (_token == address(0)) revert ZeroAddress();
        token = IERC20(_token);
    }

    // ── Recipient ──

    /// @dev The outgoing recipient's allowance is revoked here, so that two never hold one at once.
    function setRecipient(address _recipient) external onlyOwner {
        if (_recipient == address(0)) revert ZeroAddress();
        address previous = recipient;

        recipient = _recipient;

        if (previous != address(0)) {
            token.approve(previous, 0);
            emit AllowanceSet(previous, 0);
        }

        emit RecipientSet(previous, _recipient);
    }

    // ── Allowance ──

    /// @notice The cap on how fast inventory leaves: lowering it is the brake, raising it the
    ///         budget for the next period.
    function setAllowance(uint256 _amount) external onlyOwner {
        address to = recipient;

        token.approve(to, _amount);

        emit AllowanceSet(to, _amount);
    }

    // ── Rescue ──

    /// @dev The inventory itself is not rescuable: an exception for it would be a second way out,
    ///      which is the one thing this contract exists to prevent.
    function rescue(address _asset, address _to, uint256 _amount) external onlyOwner {
        if (_asset == address(token)) revert CannotRescueInventory();
        if (_to == address(0)) revert ZeroAddress();
        if (_amount == 0) revert ZeroAmount();

        IERC20(_asset).safeTransfer(_to, _amount);

        emit Rescued(_asset, _to, _amount);
    }

    // ── Views ──

    function inventory() external view returns (uint256) {
        return token.balanceOf(address(this));
    }

    function allowance() external view returns (uint256) {
        return token.allowance(address(this), recipient);
    }
}
