// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title SupplyReserve
 * @notice Holds the 8LNDS that are not in anybody's wallet — the inventory the floor is computed
 *         against — and lets it out by one route only: an allowance to a single recipient.
 * @dev Not upgradeable, and that is the whole point. The floor is `totalSupply` minus the
 *      addresses of this reserve, so a transfer out to an address outside that list raises the
 *      denominator and drops the floor for every holder. A Safe marked `isPool` can do that with
 *      one signature; a contract with no transfer function cannot do it at all. An upgradeable
 *      contract would fail the other way round — the upgrade key would be worth the inventory.
 *
 *      What that costs: a mistake here is not fixed by an upgrade. It is fixed by deploying a new
 *      reserve and moving the inventory, which is why `Vault` keeps the list of reserve addresses
 *      mutable. The move itself goes through this same recipient slot — the new reserve is set as
 *      the recipient and pulls the balance — so there is still no second way out.
 *
 *      No delay on the recipient change, on purpose. The recipient is the owner's own contract,
 *      and the owner can upgrade it and raise the allowance in the same breath; a delay on the
 *      one path the owner does not need protects nothing and costs a transaction on every move.
 *      What the inventory is protected by is the allowance: who may pull, and how much.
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
