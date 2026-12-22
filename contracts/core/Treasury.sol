// SPDX-License-Identifier: MIT
// Compatible with OpenZeppelin Contracts ^5.0.0
pragma solidity ^0.8.23;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../interfaces/protocol/IManagerRegistry.sol";
import {ITreasuryReferrals} from "../interfaces/protocol/ITreasuryReferrals.sol";

/// @dev Holds the platform's fees and tokens. Only the owner moves them out, except fundReferrals.
contract Treasury is Initializable, OwnableUpgradeable, UUPSUpgradeable, ITreasuryReferrals {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_REFERRALS_LIMIT = 3_000e6;

    IManagerRegistry public managerRegistry;
    IERC20 public usdc;
    address public referrals;
    uint256 public referralsLimit;
    /// @notice The calendar month referralsSentInMonth belongs to, as year * 12 + month - 1.
    uint256 public referralsMonth;
    uint256 public referralsSentInMonth;

    event Withdrawn(address indexed token, uint256 amount, address recipient);

    error NotOperator();
    error ZeroAddress();
    error AboveMonthlyLimit();
    error AboveMaxLimit();
    error NotAdminOrOwner();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize() public initializer {
        __UUPSUpgradeable_init();
        __Ownable_init(msg.sender);
    }

    /// @notice Wires the registry that names the operator and the token fundReferrals sends.
    ///         Called by the owner inside upgradeToAndCall.
    function initializeReferrals(address _managerRegistry, address _usdc) external reinitializer(2) onlyOwner {
        if (_managerRegistry == address(0) || _usdc == address(0)) revert ZeroAddress();
        managerRegistry = IManagerRegistry(_managerRegistry);
        usdc = IERC20(_usdc);
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    function withdraw(address _token, uint256 _amount, address _recepient) external onlyOwner {
        IERC20(_token).safeTransfer(_recepient, _amount);
        emit Withdrawn(_token, _amount, _recepient);
    }

    function fundReferrals(uint256 _amount) external {
        if (!managerRegistry.isOperator(msg.sender)) revert NotOperator();
        if (referrals == address(0)) revert ZeroAddress();

        uint256 month = _monthOf(block.timestamp);
        // The first funding of a month starts its count afresh.
        if (month != referralsMonth) {
            referralsMonth = month;
            referralsSentInMonth = 0;
        }
        uint256 sent = referralsSentInMonth + _amount;
        if (sent > referralsLimit) revert AboveMonthlyLimit();
        referralsSentInMonth = sent;

        usdc.safeTransfer(referrals, _amount);

        emit ReferralsFunded(_amount, month, sent);
    }

    function referralsAvailable() external view returns (uint256) {
        uint256 sent = _monthOf(block.timestamp) == referralsMonth ? referralsSentInMonth : 0;
        // The limit may have been lowered below what was already sent.
        return sent >= referralsLimit ? 0 : referralsLimit - sent;
    }

    function setReferralsLimit(uint256 _limit) external {
        if (!managerRegistry.isAdmin(msg.sender) && msg.sender != owner()) revert NotAdminOrOwner();
        if (_limit > MAX_REFERRALS_LIMIT) revert AboveMaxLimit();

        referralsLimit = _limit;
        emit ReferralsLimitSet(_limit);
    }

    function setReferrals(address _referrals) external onlyOwner {
        if (_referrals == address(0)) revert ZeroAddress();
        referrals = _referrals;
        emit ReferralsSet(_referrals);
    }

    /// @dev Calendar month in UTC as year * 12 + month - 1, from Howard Hinnant's civil_from_days.
    function _monthOf(uint256 _timestamp) internal pure returns (uint256) {
        uint256 z = _timestamp / 1 days + 719_468;
        uint256 era = z / 146_097;
        uint256 doe = z - era * 146_097;
        uint256 yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        uint256 m = mp < 10 ? mp + 3 : mp - 9;
        uint256 y = yoe + era * 400 + (m <= 2 ? 1 : 0);
        return y * 12 + m - 1;
    }
}
