// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "../interfaces/protocol/IManagerRegistry.sol";
import "../interfaces/protocol/IFundraise.sol";

contract WelcomeBonus is Initializable, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20 for IERC20;

    /// @notice What this implementation promises its callers, not a release number: it moves only
    ///         when a change breaks them. No version at all is an older deployment.
    uint256 public constant version = 1;

    IERC20 public usdc;
    IManagerRegistry public managerRegistry;
    IFundraise public fundraise;

    uint256 public bonusAmount; // e.g. 30 * 1e6 for 30 USDC
    uint256 public minInvestmentAmount; // minimum investment to qualify for bonus (0 = any)
    bool public killSwitch;

    /// @dev Keyed by the head of the chain: A -> B -> C is one person, and replacing a stolen
    ///      wallet must not hand out a second bonus.
    mapping(address => bool) public bonusClaimed;
    uint256 public totalPaid;
    uint256 public totalBonusCount;

    /// @notice `to` differs from `user` once a recovery address is named, and the registry state
    ///         that decided it is not recoverable from a later block.
    event BonusSent(address indexed user, address indexed to, uint256 amount, uint256 projectId);
    event KillSwitchSet(bool enabled);
    event BonusAmountSet(uint256 amount);
    event MinInvestmentAmountSet(uint256 amount);
    event ContractsUpdated(address managerRegistry, address fundraise, address usdc);

    modifier onlyOperator() {
        require(managerRegistry.isOperator(msg.sender), "Not an operator");
        _;
    }

    modifier onlyAdmin() {
        require(managerRegistry.isAdmin(msg.sender), "Not an admin");
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _managerRegistry,
        address _fundraise,
        address _usdc,
        uint256 _bonusAmount
    ) public initializer {
        require(_managerRegistry != address(0), "Invalid managerRegistry");
        require(_fundraise != address(0), "Invalid fundraise");
        require(_usdc != address(0), "Invalid usdc");

        __Ownable_init(msg.sender);
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        managerRegistry = IManagerRegistry(_managerRegistry);
        fundraise = IFundraise(_fundraise);
        usdc = IERC20(_usdc);
        bonusAmount = _bonusAmount;

        uint8 usdcDecimals = IERC20Metadata(_usdc).decimals();
        minInvestmentAmount = 100 * 10 ** usdcDecimals; // 100 USDC default
    }

    /// @notice Send welcome bonus to a user who made an investment
    /// @param _user User wallet address
    /// @param _projectId Project ID to verify investment on-chain
    function sendBonus(address _user, uint256 _projectId) external onlyOperator nonReentrant {
        _sendBonus(_user, _projectId, managerRegistry.headOf(_user));
    }

    /// @notice Send welcome bonus to multiple users (skips already claimed)
    /// @param _users Array of user wallet addresses
    /// @param _projectIds Array of project IDs for investment verification
    function sendBonusBatch(address[] calldata _users, uint256[] calldata _projectIds) external onlyOperator nonReentrant {
        require(_users.length == _projectIds.length, "Length mismatch");
        require(_users.length > 0, "Empty array");
        require(_users.length <= 200, "Too many users");

        for (uint256 i = 0; i < _users.length; i++) {
            address key = managerRegistry.headOf(_users[i]);
            if (bonusClaimed[key]) continue;
            _sendBonus(_users[i], _projectIds[i], key);
        }
    }

    /// @dev `_key` is the head of the user's chain, computed by the caller: the batch needs it for
    ///      its own skip check, and asking the registry twice for the same answer is pure gas.
    function _sendBonus(address _user, uint256 _projectId, address _key) internal {
        require(!killSwitch, "Kill switch is active");
        require(_user != address(0), "Invalid address");
        require(!bonusClaimed[_key], "Bonus already claimed");
        // Both read on the address the money reaches, never on the caller: a superseded wallet
        // must not be paid, and a frozen one must not be paid through.
        address to = managerRegistry.recipientOf(_user);
        require(!managerRegistry.isFrozen(to), "Account frozen");
        require(bonusAmount > 0, "Bonus amount is zero");

        // On-chain verification: user must have a qualifying investment in this project
        uint256 investedAmount = fundraise.investorInfo(_user, _projectId).investedAmount;
        require(investedAmount > 0, "No investment found");
        require(investedAmount >= minInvestmentAmount, "Investment below minimum");

        require(usdc.balanceOf(address(this)) >= bonusAmount, "Insufficient USDC balance");

        bonusClaimed[_key] = true;
        totalPaid += bonusAmount;
        totalBonusCount++;

        usdc.safeTransfer(to, bonusAmount);

        emit BonusSent(_user, to, bonusAmount, _projectId);
    }

    // --- Admin functions ---

    /// @dev Stopping has to work within the minute an incident lasts, so one key is enough.
    ///      Restarting is a decision, so it takes the multisig.
    function setKillSwitch(bool _enabled) external {
        if (_enabled) {
            if (msg.sender != owner()) require(managerRegistry.isAdmin(msg.sender), "Not an admin");
        } else {
            _checkOwner();
        }
        killSwitch = _enabled;
        emit KillSwitchSet(_enabled);
    }

    function setBonusAmount(uint256 _amount) external onlyAdmin {
        require(_amount > 0, "Amount must be greater than 0");
        bonusAmount = _amount;
        emit BonusAmountSet(_amount);
    }

    function setMinInvestmentAmount(uint256 _amount) external onlyAdmin {
        minInvestmentAmount = _amount;
        emit MinInvestmentAmountSet(_amount);
    }

    function updateContracts(address _managerRegistry, address _fundraise, address _usdc) external onlyOwner {
        if (_managerRegistry != address(0)) managerRegistry = IManagerRegistry(_managerRegistry);
        if (_fundraise != address(0)) fundraise = IFundraise(_fundraise);
        if (_usdc != address(0)) usdc = IERC20(_usdc);
        emit ContractsUpdated(_managerRegistry, _fundraise, _usdc);
    }

    function withdraw(address _token, uint256 _amount, address _recipient) external onlyOwner {
        require(_recipient != address(0), "Invalid recipient");
        IERC20(_token).safeTransfer(_recipient, _amount);
    }

    // --- View functions ---

    /// @notice Get stats for admin dashboard
    function getStats() external view returns (uint256 paid, uint256 count, uint256 balance) {
        return (totalPaid, totalBonusCount, usdc.balanceOf(address(this)));
    }

    /// @notice Whether this person already received the bonus, under any wallet of their chain.
    /// @dev The mapping answers about the head only, so a superseded address reads empty there.
    function isClaimed(address _user) external view returns (bool) {
        return bonusClaimed[managerRegistry.headOf(_user)];
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
