// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { ReentrancyGuardUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import { IManagerRegistry } from "../interfaces/protocol/IManagerRegistry.sol";
import { IERC3009 } from "../interfaces/token/IERC3009.sol";

/// @title Easy Start
/// @notice A training product on real money: a fixed deposit comes back over one term along with a
///         gift paid by the platform. No borrower, no yield.
contract EasyStart is Initializable, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20 for IERC20;

    uint256 public constant version = 1;

    /// @notice The largest deposit the product takes. In USDC units, which carry six decimals.
    uint128 public constant MAX_DEPOSIT = 500e6;
    /// @notice The gift, as a share of the deposit, in basis points.
    uint16 public constant MAX_REWARD_BPS = 1500;

    IERC20 public usdc;
    IManagerRegistry public managerRegistry;

    /// @notice Passed to the authorization from here, so one signed for any other amount fails.
    uint128 public depositAmount;
    /// @notice The whole gift, not one payout.
    uint128 public rewardAmount;

    uint64 public term;
    uint32 public payoutCount;

    bool public killSwitch;

    struct Participation {
        uint64 start;
        uint64 term;
        uint32 payoutCount;
        bool principalPaid;
        uint128 deposit;
        uint128 reward;
        uint128 rewardPaid;
    }

    /// @notice Filed under the head of the wallet's chain at entry. A wallet that entered before
    ///         it was linked to an older one keeps its record under itself until `sync` moves it.
    mapping(address => Participation) public participations;

    event Deposited(address indexed participant, uint256 amount, uint64 start);
    event RewardPaid(address indexed participant, address indexed to, uint256 amount);
    event PrincipalReturned(address indexed participant, address indexed to, uint256 amount);
    event ParametersSet(uint128 depositAmount, uint64 term, uint32 payoutCount, uint128 rewardAmount);
    event KillSwitchSet(bool enabled);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event ParticipationMoved(address indexed from, address indexed to);
    event DepositRescued(address indexed wallet, address indexed to, uint256 amount);

    error ZeroAddress();
    error NotOperator();
    error NotAllowed();
    error NotAuthorized();
    error AlreadyParticipated();
    error AccountCompromised();
    error NotAParticipant();
    error AccountFrozen(address participant);
    error NothingToClaim();
    error InvalidParameters();
    error AboveLimit();
    error DepositsAreClosed();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _managerRegistry,
        address _usdc,
        uint128 _depositAmount,
        uint64 _term,
        uint32 _payoutCount,
        uint128 _rewardAmount
    ) external initializer {
        if (_managerRegistry == address(0) || _usdc == address(0)) revert ZeroAddress();

        __Ownable_init(msg.sender);
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        managerRegistry = IManagerRegistry(_managerRegistry);
        usdc = IERC20(_usdc);
        _setParameters(_depositAmount, _term, _payoutCount, _rewardAmount);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    // ── entry ───────────────────────────────────────────────────────────────────

    /// @dev The operator gate stands in for a backend signature: the backend sends the transaction
    ///      anyway. The participant signs only the EIP-3009 authorization and needs no ETH; its own
    ///      nonce is the replay protection, and USDC's `msg.sender == to` keeps it unusable
    ///      anywhere but here.
    function deposit(
        address _participant,
        uint256 _validAfter,
        uint256 _validBefore,
        bytes32 _nonce,
        bytes calldata _signature
    ) external nonReentrant {
        if (killSwitch) revert DepositsAreClosed();
        if (!managerRegistry.isOperator(msg.sender)) revert NotOperator();
        if (_participant == address(0)) revert ZeroAddress();

        // A replaced wallet enters nothing: whatever it is owed already goes to its replacement.
        if (managerRegistry.isCompromised(_participant)) revert AccountCompromised();

        if (participated(_participant)) revert AlreadyParticipated();
        address canonical = managerRegistry.headOf(_participant);

        uint128 amount = depositAmount;
        participations[canonical] = Participation({
            start: uint64(block.timestamp),
            term: term,
            payoutCount: payoutCount,
            principalPaid: false,
            deposit: amount,
            reward: rewardAmount,
            rewardPaid: 0
        });

        // From the wallet that signed, which need not be the head of the chain.
        IERC3009(address(usdc)).receiveWithAuthorization(
            _participant,
            address(this),
            amount,
            _validAfter,
            _validBefore,
            _nonce,
            _signature
        );

        emit Deposited(_participant, amount, uint64(block.timestamp));
    }

    // ── payouts ─────────────────────────────────────────────────────────────────

    /// @dev Separate from the deposit even on the last payout, where both fall due at once: one is
    ///      a payout and the other a return, and a merged transfer could not be told apart after.
    /// @dev The operator may press it for the gas — the participant entered without ETH. It picks
    ///      only the moment: amount and recipient both come from state.
    function claimReward(address _participant) external nonReentrant {
        sync(_participant);
        (Participation storage p, address to) = _openClaim(_participant);

        uint256 reward = _vestedReward(p) - p.rewardPaid;
        if (reward == 0) revert NothingToClaim();

        p.rewardPaid += uint128(reward);
        usdc.safeTransfer(to, reward);
        emit RewardPaid(_participant, to, reward);
    }

    function claimPrincipal(address _participant) external nonReentrant {
        sync(_participant);
        (Participation storage p, address to) = _openClaim(_participant);

        if (p.principalPaid || block.timestamp < uint256(p.start) + p.term) revert NothingToClaim();

        p.principalPaid = true;
        uint256 principal = p.deposit;
        usdc.safeTransfer(to, principal);
        emit PrincipalReturned(_participant, to, principal);
    }

    function _openClaim(address _participant) private view returns (Participation storage p, address to) {
        address key = _keyOf(_participant);
        p = participations[key];
        if (p.start == 0) revert NotAParticipant();

        // The recipient, not the address named: on a chain the head is the wallet that was taken,
        // and it must not be able to press anything.
        to = managerRegistry.recipientOf(key);
        if (!managerRegistry.isOperator(msg.sender) && msg.sender != to) revert NotAllowed();
        if (managerRegistry.isFrozen(to)) revert AccountFrozen(to);
    }

    /// @dev The wallet's own record only where the head has none: one that entered before the link
    ///      and has not been synced. Either key is of the same chain, so the money goes to the same
    ///      recipient.
    function _keyOf(address _wallet) private view returns (address) {
        address head = managerRegistry.headOf(_wallet);
        return participations[head].start != 0 ? head : _wallet;
    }

    /// @notice Moves a record from the wallet to the head of its chain, where every later wallet of
    ///         the chain finds it and a second entry from any of them is refused. Anyone may call:
    ///         the recipient is the same before and after.
    /// @dev A head that holds a record of its own keeps it, and the wallet's stays where it is.
    function sync(address _wallet) public {
        address head = managerRegistry.headOf(_wallet);
        if (head == _wallet) return;
        if (participations[_wallet].start == 0 || participations[head].start != 0) return;

        participations[head] = participations[_wallet];
        delete participations[_wallet];
        emit ParticipationMoved(_wallet, head);
    }

    /// @notice Returns the deposit of a record no claim reaches: one under a wallet whose head holds
    ///         a record of its own. The gift is not paid on a second entry.
    function rescueDeposit(address _wallet) external nonReentrant {
        if (!managerRegistry.isSupport(msg.sender) && !managerRegistry.isAdmin(msg.sender)) {
            revert NotAuthorized();
        }
        Participation storage p = participations[_wallet];
        if (p.start == 0 || _keyOf(_wallet) == _wallet) revert NotAParticipant();
        if (p.principalPaid) revert NothingToClaim();
        address to = managerRegistry.recipientOf(_wallet);
        if (managerRegistry.isFrozen(to)) revert AccountFrozen(to);

        p.principalPaid = true;
        p.rewardPaid = p.reward;
        uint256 principal = p.deposit;
        usdc.safeTransfer(to, principal);
        emit DepositRescued(_wallet, to, principal);
    }

    /// @dev Dividing before multiplying would floor every payout to the same value and pile the
    ///      whole remainder on the last one; this way no two differ by more than a unit.
    function _vestedReward(Participation storage p) private view returns (uint256) {
        uint256 elapsed = block.timestamp - p.start;
        if (elapsed >= p.term) return p.reward;
        uint256 matured = (elapsed * p.payoutCount) / p.term;
        return (uint256(p.reward) * matured) / p.payoutCount;
    }

    // ── views ───────────────────────────────────────────────────────────────────

    function participated(address _participant) public view returns (bool) {
        return participations[_keyOf(_participant)].start != 0;
    }

    /// @notice What `rescueDeposit` would return for the wallet: zero for a record the claims reach
    ///         and for one already returned.
    function rescuable(address _wallet) external view returns (uint256) {
        Participation storage p = participations[_wallet];
        if (p.start == 0 || p.principalPaid || _keyOf(_wallet) == _wallet) return 0;
        return p.deposit;
    }

    function claimable(address _participant) external view returns (uint256 reward, uint256 principal) {
        Participation storage p = participations[_keyOf(_participant)];
        if (p.start == 0) return (0, 0);
        reward = _vestedReward(p) - p.rewardPaid;
        principal = (!p.principalPaid && block.timestamp >= uint256(p.start) + p.term) ? p.deposit : 0;
    }

    /// @notice The `_index`-th payout, counting from one: when it unlocks and how much it is.
    /// @dev The moment is rounded up, because maturity is counted the other way round:
    ///      `elapsed * count / term` reaches `_index` only once the division comes out whole.
    ///      Rounding down would advertise a moment at which the claim still reverts. The last one
    ///      lands exactly on `start + term`, alongside the principal.
    /// @dev The amount is the step between two vested totals rather than a share computed on its
    ///      own, so the whole schedule sums to the gift.
    function payoutAt(address _participant, uint256 _index)
        external
        view
        returns (uint256 dueAt, uint256 amount)
    {
        Participation storage p = participations[_keyOf(_participant)];
        if (p.start == 0) revert NotAParticipant();
        if (_index == 0 || _index > p.payoutCount) revert InvalidParameters();

        uint256 count = p.payoutCount;
        uint256 reward = p.reward;
        dueAt = uint256(p.start) + (uint256(p.term) * _index + count - 1) / count;
        amount = (reward * _index) / count - (reward * (_index - 1)) / count;
    }

    // ── administration ──────────────────────────────────────────────────────────

    /// @notice Shuts the door on new entries. Claims are untouched: the people inside were promised
    ///         a schedule, and the switch is for the entrance.
    /// @dev Stopping has to work within the minute an incident lasts, so one key is enough.
    ///      Restarting is a decision, so it takes the multisig.
    function setKillSwitch(bool _enabled) external {
        if (_enabled) {
            if (msg.sender != owner() && !managerRegistry.isAdmin(msg.sender)) revert NotAuthorized();
        } else {
            if (msg.sender != owner()) revert NotAuthorized();
        }

        killSwitch = _enabled;
        emit KillSwitchSet(_enabled);
    }

    /// @notice Applies to everyone who enters from now on; those already in keep their terms.
    function setParameters(
        uint128 _depositAmount,
        uint64 _term,
        uint32 _payoutCount,
        uint128 _rewardAmount
    ) external {
        if (msg.sender != owner() && !managerRegistry.isAdmin(msg.sender)) revert NotAuthorized();
        _setParameters(_depositAmount, _term, _payoutCount, _rewardAmount);
    }

    /// @dev The bounds hold for everyone who can set parameters, the owner and the initializer
    ///      included: one key should not be able to make a single entry worth more than the
    ///      product is for, and moving the ceiling is an upgrade. The term is left unbounded — it
    ///      decides when money leaves, not how much.
    function _setParameters(
        uint128 _depositAmount,
        uint64 _term,
        uint32 _payoutCount,
        uint128 _rewardAmount
    ) private {
        if (_depositAmount == 0 || _term == 0 || _payoutCount == 0 || _rewardAmount == 0) {
            revert InvalidParameters();
        }
        if (_depositAmount > MAX_DEPOSIT) revert AboveLimit();
        if (uint256(_rewardAmount) * 10_000 > uint256(_depositAmount) * MAX_REWARD_BPS) {
            revert AboveLimit();
        }

        depositAmount = _depositAmount;
        term = _term;
        payoutCount = _payoutCount;
        rewardAmount = _rewardAmount;

        emit ParametersSet(_depositAmount, _term, _payoutCount, _rewardAmount);
    }

    function withdraw(address _token, address _to, uint256 _amount) external onlyOwner {
        if (_to == address(0)) revert ZeroAddress();
        IERC20(_token).safeTransfer(_to, _amount);
        emit Withdrawn(_token, _to, _amount);
    }
}
