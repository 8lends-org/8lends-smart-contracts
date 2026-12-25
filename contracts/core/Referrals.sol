// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "../interfaces/protocol/IManagerRegistry.sol";
import {IReferrals} from "../interfaces/protocol/IReferrals.sol";

/// @dev Partner sums are reset lazily, so pausing, annulling and paying never walk referrals or
///      projects. A pair keeps the sum it can pay and the sum held by paused referrals; a triple
///      keeps its own amount. Three counters decide whether a stored amount still counts:
///      - a pair's payoutEpoch moves on every payout, voiding what its active triples held;
///      - a pair's annulEpoch moves when the pair is annulled, voiding every triple, paused too;
///      - a partner's annulEpoch moves when the partner is annulled, voiding every pair.
///      A triple's payoutEpoch and annulEpoch are compared with its pair's fields of the same
///      name, a pair's partnerAnnulEpoch with its partner's annulEpoch.
contract Referrals is Initializable, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuardUpgradeable, IReferrals {
    using SafeERC20 for IERC20;

    uint256 public constant BASIS_POINTS = 1e6;
    uint256 public constant MAX_REFERRAL_PERCENTAGE = 50_000;
    uint256 public constant MAX_PARTNER_RATE = 10_000;
    uint256 private constant MAX_BATCH = 500;

    /// @dev The only caller of the imports. Fixed per network at deploy, so it takes no storage.
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address public immutable REWARD_SYSTEM;

    struct Binding {
        address inviter;
        Kind kind;
    }

    struct Partner {
        bool exists;
        AccrualStatus status;
        uint64 terminatedAt;
        uint64 annulEpoch;
        uint256 rate;
        /// @dev Unpaid on every project, paused included; what annulling the partner reports.
        uint256 unpaid;
    }

    struct Pair {
        uint256 toPay;
        uint256 paused;
        uint64 payoutEpoch;
        uint64 annulEpoch;
        uint64 partnerAnnulEpoch;
    }

    struct Accrual {
        uint256 amount;
        uint64 payoutEpoch;
        uint64 annulEpoch;
    }

    IManagerRegistry public managerRegistry;
    IERC20 public usdc;
    uint256 public referralPercentage;

    mapping(address => Binding) private _bindings;
    mapping(address => mapping(uint256 => uint256)) private _investorAccrued;
    mapping(uint256 => uint256) public projectActivatedAt;
    mapping(uint256 => uint256) public projectAccrued;

    mapping(address => Partner) private _partners;
    mapping(address => mapping(uint256 => Pair)) private _pairs;
    mapping(address => mapping(uint256 => AccrualStatus)) private _pairStatus;
    mapping(address => mapping(uint256 => mapping(address => Accrual))) private _accruals;
    mapping(address => mapping(uint256 => mapping(address => AccrualStatus))) private _accrualStatus;

    mapping(address => bool) public isPayer;

    error NotFundraise();
    error NotManager();
    error NotAdmin();
    error NotPayer();
    error NotAdminOrOwner();
    error ZeroAddress();
    error RateTooHigh();
    error PartnerExists();
    error UnknownPartner();
    error TerminationInForce();
    error NoTerminationPending();
    error LengthMismatch();
    error BadBatch();
    error ClaimRefused(SkipReason reason);
    error NotPartnerReferral();
    error SameStatus();
    error NotRewardSystem();

    modifier onlyFundraise() {
        if (!managerRegistry.isFundraise(msg.sender)) revert NotFundraise();
        _;
    }

    modifier onlyManager() {
        if (!managerRegistry.isManager(msg.sender)) revert NotManager();
        _;
    }

    modifier onlyAdmin() {
        if (!managerRegistry.isAdmin(msg.sender)) revert NotAdmin();
        _;
    }

    modifier onlyPayer() {
        if (!isPayer[msg.sender]) revert NotPayer();
        _;
    }

    modifier onlyRewardSystem() {
        if (msg.sender != REWARD_SYSTEM) revert NotRewardSystem();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _rewardSystem) {
        if (_rewardSystem == address(0)) revert ZeroAddress();
        REWARD_SYSTEM = _rewardSystem;
        _disableInitializers();
    }

    function initialize(address _managerRegistry, address _usdc, uint256 _referralPercentage)
        external
        initializer
    {
        if (_managerRegistry == address(0) || _usdc == address(0)) revert ZeroAddress();
        if (_referralPercentage > MAX_REFERRAL_PERCENTAGE) revert RateTooHigh();

        __Ownable_init(msg.sender);
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();
        managerRegistry = IManagerRegistry(_managerRegistry);
        usdc = IERC20(_usdc);
        referralPercentage = _referralPercentage;
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    // ── Fundraise ──

    function recordInvestment(address _user, uint256 _amount, address _inviter, uint256 _projectId, address)
        external
        onlyFundraise
    {
        emit InvestmentRecorded(_user, _amount, _projectId);
        // Never reverts past the caller check: an investment goes through whatever is passed here.
        if (_inviter == address(0) || _inviter == _user || _amount == 0) return;

        Binding storage b = _bindings[_user];
        if (b.inviter == address(0)) {
            b.inviter = _inviter;
            // A partner whose termination is in force binds new users as an investor would.
            Partner storage p = _partners[_inviter];
            if (p.exists && !_terminated(p)) {
                b.kind = Kind.Partner;
                emit PartnerReferralRegistered(_user, _inviter);
            } else {
                b.kind = Kind.Investor;
                emit UserRegistered(_user, _inviter);
            }
        }
        // Bound once: another inviter on a later investment earns nothing.
        if (b.inviter != _inviter) return;

        if (b.kind == Kind.Partner) {
            // Referrals bound while the partner stood accrue nothing once it is terminated.
            if (!_terminated(_partners[_inviter])) _accruePartner(_inviter, _projectId, _user, _amount);
        } else {
            uint256 bonus = (_amount * referralPercentage) / BASIS_POINTS;
            if (bonus == 0) return;
            _investorAccrued[_inviter][_projectId] += bonus;
            projectAccrued[_projectId] += bonus;

            emit ReferralBonusRecorded(_inviter, bonus, _user, _projectId);
        }
    }

    function activateProjectRewards(uint256 _projectId, uint256, uint256) external onlyFundraise {
        if (projectActivatedAt[_projectId] != 0) return;
        projectActivatedAt[_projectId] = block.timestamp;

        emit ProjectRewardsActivated(_projectId, block.timestamp);
    }

    // ── Investor programme ──

    function claimUSDCForProject(uint256 _projectId) external nonReentrant {
        _claimInvestor(msg.sender, _projectId);
    }

    function claimUSDCForProjectBatch(uint256[] calldata _projectIds) external nonReentrant {
        if (_projectIds.length == 0 || _projectIds.length > MAX_BATCH) revert BadBatch();
        for (uint256 i; i < _projectIds.length; ++i) {
            _claimInvestor(msg.sender, _projectIds[i]);
        }
    }

    function payInvestors(address[] calldata _inviters, uint256[] calldata _projectIds)
        external
        nonReentrant
        onlyAdmin
    {
        if (_inviters.length != _projectIds.length) revert LengthMismatch();

        for (uint256 i; i < _inviters.length; ++i) {
            (SkipReason reason, bool ok, address to, uint256 amount) = _investorPayable(_inviters[i], _projectIds[i]);
            if (!ok) {
                emit InvestorPaymentSkipped(_inviters[i], _projectIds[i], reason);
                continue;
            }
            _investorAccrued[_inviters[i]][_projectIds[i]] = 0;
            usdc.safeTransfer(to, amount);
            emit BonusUSDCClaimed(_inviters[i], amount, _projectIds[i]);
        }
    }

    function setParameters(uint256 _referralPercentage) external {
        if (!managerRegistry.isAdmin(msg.sender) && msg.sender != owner()) revert NotAdminOrOwner();
        if (_referralPercentage > MAX_REFERRAL_PERCENTAGE) revert RateTooHigh();
        referralPercentage = _referralPercentage;
    }

    function getUserInfo(address _user) external view returns (address inviter) {
        return _bindings[_user].inviter;
    }

    function inviterOf(address _user) external view returns (address inviter, Kind kind) {
        Binding storage b = _bindings[_user];
        return (b.inviter, b.kind);
    }

    function getProjectRewards(address _user, uint256 _projectId)
        external
        view
        returns (uint256 totalUSDC, bool isActivated)
    {
        return (_investorAccrued[_user][_projectId], projectActivatedAt[_projectId] != 0);
    }

    function getProjectsRewardsTotal(address _user, uint256[] calldata _projectIds)
        external
        view
        returns (uint256 totalUSDC)
    {
        for (uint256 i; i < _projectIds.length; ++i) {
            totalUSDC += _investorAccrued[_user][_projectIds[i]];
        }
    }

    // ── Partners ──

    function addPartner(address _partner, uint256 _rate) external onlyManager {
        if (_partner == address(0)) revert ZeroAddress();
        if (_rate > MAX_PARTNER_RATE) revert RateTooHigh();
        Partner storage p = _partners[_partner];
        if (p.exists) revert PartnerExists();
        p.exists = true;
        p.rate = _rate;
        emit PartnerAdded(_partner, _rate);
    }

    function setPartnerRate(address _partner, uint256 _rate) external onlyManager {
        if (_rate > MAX_PARTNER_RATE) revert RateTooHigh();
        _existing(_partner).rate = _rate;
        emit PartnerRateSet(_partner, _rate);
    }

    function setPartnerStatus(address _partner, AccrualStatus _status) external onlyManager {
        Partner storage p = _existing(_partner);
        if (p.status == _status) revert SameStatus();
        if (_status == AccrualStatus.Annulled) {
            uint256 amount = p.unpaid;
            p.unpaid = 0;
            ++p.annulEpoch; // voids every pair of the partner on its next touch, see _syncedPair
            emit PartnerAccrualsAnnulled(_partner, amount);
        }
        p.status = _status;
        emit PartnerStatusSet(_partner, _status);
    }

    function terminatePartner(address _partner, uint64 _at) external onlyManager {
        Partner storage p = _existing(_partner);
        if (_terminated(p)) revert TerminationInForce();
        // A date already past terminates at once.
        uint64 at = _at < block.timestamp ? uint64(block.timestamp) : _at;
        p.terminatedAt = at;
        emit PartnerTerminated(_partner, at);
    }

    function cancelTermination(address _partner) external onlyManager {
        Partner storage p = _existing(_partner);
        if (p.terminatedAt == 0) revert NoTerminationPending();
        if (_terminated(p)) revert TerminationInForce();
        p.terminatedAt = 0;
        emit PartnerTerminationCanceled(_partner);
    }

    // ── Partner accruals ──

    function setAccrualStatus(AccrualKey calldata _key, AccrualStatus _status) external onlyManager {
        Partner storage p = _existing(_key.partner);
        Binding storage b = _bindings[_key.referral];

        if (b.inviter != _key.partner || b.kind != Kind.Partner) revert NotPartnerReferral();
        AccrualStatus old = _accrualStatus[_key.partner][_key.projectId][_key.referral];
        if (old == _status) revert SameStatus();

        (Pair storage pair, Accrual storage a) = _syncedAccrual(p, _key.partner, _key.projectId, _key.referral);
        uint256 amount = a.amount; // 0 if it was Annulled, so nothing moves below
        bool wasPaused = old == AccrualStatus.Paused;

        if (_status == AccrualStatus.Annulled) {
            if (wasPaused) {
                pair.paused -= amount;
            } else {
                pair.toPay -= amount;
            }
            p.unpaid -= amount;
            a.amount = 0;
            emit AccrualsAnnulled(_key.partner, _key.projectId, _key.referral, amount);
        } else if (_status == AccrualStatus.Paused) {
            pair.toPay -= amount;
            pair.paused += amount;
        } else {
            pair.toPay += amount;
            pair.paused -= amount;
        }
        _accrualStatus[_key.partner][_key.projectId][_key.referral] = _status;
        emit AccrualStatusSet(_key.partner, _key.projectId, _key.referral, _status, msg.sender);
    }

    function setPayoutStatus(PayoutKey calldata _key, AccrualStatus _status) external onlyManager {
        Partner storage p = _existing(_key.partner);
        if (_pairStatus[_key.partner][_key.projectId] == _status) revert SameStatus();
        Pair storage pair = _syncedPair(p, _key.partner, _key.projectId);
        if (_status == AccrualStatus.Annulled) {
            uint256 amount = pair.toPay + pair.paused;
            p.unpaid -= amount;
            pair.toPay = 0;
            pair.paused = 0;
            ++pair.annulEpoch; // voids every triple of the pair, paused ones too
            emit AccrualsAnnulled(_key.partner, _key.projectId, address(0), amount);
        }
        _pairStatus[_key.partner][_key.projectId] = _status;
        emit AccrualStatusSet(_key.partner, _key.projectId, address(0), _status, msg.sender);
    }

    function payPartners(PayoutKey[] calldata _keys) external nonReentrant onlyPayer {
        for (uint256 i; i < _keys.length; ++i) {
            PayoutKey calldata k = _keys[i];
            (SkipReason reason, bool ok, address to, uint256 amount) = _partnerPayable(k.partner, k.projectId);
            if (!ok) {
                emit PartnerPaymentSkipped(k.partner, k.projectId, reason);
                continue;
            }
            Partner storage p = _partners[k.partner];
            Pair storage pair = _syncedPair(p, k.partner, k.projectId);
            pair.toPay = 0;
            ++pair.payoutEpoch; // voids the active triples just paid; paused ones keep their amount
            p.unpaid -= amount;

            usdc.safeTransfer(to, amount);

            emit PartnerPaid(k.partner, k.projectId, to, amount);
        }
    }

    function partnerInfo(address _partner)
        external
        view
        returns (bool isPartner, AccrualStatus status, uint256 rate, uint256 terminatedAt)
    {
        Partner storage p = _partners[_partner];
        return (p.exists, p.status, p.rate, p.terminatedAt);
    }

    function partnerAccrual(AccrualKey calldata _key) external view returns (uint256 amount, AccrualStatus status) {
        status = _accrualStatus[_key.partner][_key.projectId][_key.referral];
        amount = _accrualAmount(_key, status);
    }

    function partnerPayout(PayoutKey calldata _key)
        external
        view
        returns (uint256 amount, bool activated, AccrualStatus status)
    {
        amount = _payableOf(_key.partner, _key.projectId);
        activated = projectActivatedAt[_key.projectId] != 0;
        status = _pairStatus[_key.partner][_key.projectId];
    }

    // ── Migration ──
    //
    // TODO: remove in the next upgrade after the move from RewardSystem — the imports,
    // REWARD_SYSTEM and its constructor argument, Migrated and BindingMigrated. They hold no storage.

    function importInvestorAccruals(
        address[] calldata _inviters,
        uint256[] calldata _projectIds,
        uint256[] calldata _amounts,
        uint256[] calldata _activatedAt
    ) external onlyRewardSystem {
        uint256 n = _inviters.length;
        if (_projectIds.length != n || _amounts.length != n || _activatedAt.length != n) revert LengthMismatch();

        for (uint256 i; i < n; ++i) {
            uint256 amount = _amounts[i];
            if (amount == 0) continue;
            uint256 pid = _projectIds[i];

            _investorAccrued[_inviters[i]][pid] += amount;
            projectAccrued[pid] += amount;
            if (_activatedAt[i] != 0 && projectActivatedAt[pid] == 0) {
                projectActivatedAt[pid] = _activatedAt[i];
                emit ProjectRewardsActivated(pid, _activatedAt[i]);
            }

            emit Migrated(_inviters[i], pid, amount);
        }
    }

    function importBindings(address[] calldata _users, address[] calldata _inviters) external onlyRewardSystem {
        if (_inviters.length != _users.length) revert LengthMismatch();

        for (uint256 i; i < _users.length; ++i) {
            address user = _users[i];
            address inviter = _inviters[i];
            if (inviter == address(0) || inviter == user) continue;

            Binding storage b = _bindings[user];
            if (b.inviter != address(0)) continue;
            b.inviter = inviter;
            b.kind = Kind.Investor;

            emit BindingMigrated(user, inviter);
        }
    }

    // ── Owner ──

    function withdraw(address _token, uint256 _amount, address _recipient) external onlyOwner {
        if (_recipient == address(0)) revert ZeroAddress();
        IERC20(_token).safeTransfer(_recipient, _amount);
        emit Withdrawn(_token, _amount, _recipient);
    }

    function setPayer(address _payer, bool _status) external onlyOwner {
        if (_payer == address(0)) revert ZeroAddress();
        isPayer[_payer] = _status;
        emit PayerSet(_payer, _status);
    }

    // ── Internals ──

    function _existing(address _partner) private view returns (Partner storage p) {
        p = _partners[_partner];
        if (!p.exists) revert UnknownPartner();
    }

    function _terminated(Partner storage p) private view returns (bool) {
        return p.terminatedAt != 0 && block.timestamp >= p.terminatedAt;
    }

    function _stricter(AccrualStatus a, AccrualStatus b) private pure returns (AccrualStatus) {
        return uint8(a) > uint8(b) ? a : b; // declared in order Active < Paused < Annulled
    }

    function _accruePartner(address _partner, uint256 _projectId, address _referral, uint256 _amount) private {
        Partner storage p = _partners[_partner];
        AccrualStatus own = _accrualStatus[_partner][_projectId][_referral];
        // The strictest of the partner's, the pair's and the referral's own status decides.
        if (_stricter(_stricter(p.status, _pairStatus[_partner][_projectId]), own) == AccrualStatus.Annulled) return;

        uint256 accrued = (_amount * p.rate) / BASIS_POINTS;
        if (accrued == 0) return;

        (Pair storage pair, Accrual storage a) = _syncedAccrual(p, _partner, _projectId, _referral);
        a.amount += accrued;
        // Only the referral's own pause moves money aside; a paused pair or partner just holds the payout.
        if (own == AccrualStatus.Paused) pair.paused += accrued;
        else pair.toPay += accrued;
        p.unpaid += accrued;
        projectAccrued[_projectId] += accrued;
        emit PartnerAccrualRecorded(_partner, _projectId, _referral, accrued, p.rate);
    }

    /// @dev Brings a pair up to its partner's annul epoch, zeroing it if the partner was annulled.
    function _syncedPair(Partner storage p, address _partner, uint256 _projectId)
        private
        returns (Pair storage pair)
    {
        pair = _pairs[_partner][_projectId];
        if (pair.partnerAnnulEpoch != p.annulEpoch) {
            pair.toPay = 0;
            pair.paused = 0;
            pair.partnerAnnulEpoch = p.annulEpoch;
            ++pair.annulEpoch; // carries the partner's annulment down to the pair's triples
        }
    }

    /// @dev Syncs the pair first, then zeroes the triple if an annulment voided it or, unless it is
    ///      paused, a payout since it was written.
    function _syncedAccrual(Partner storage p, address _partner, uint256 _projectId, address _referral)
        private
        returns (Pair storage pair, Accrual storage a)
    {
        pair = _syncedPair(p, _partner, _projectId);
        a = _accruals[_partner][_projectId][_referral];
        bool paused = _accrualStatus[_partner][_projectId][_referral] == AccrualStatus.Paused;
        if (a.annulEpoch != pair.annulEpoch || (!paused && a.payoutEpoch != pair.payoutEpoch)) a.amount = 0;
        // A paused triple is never voided by a payout: it sits them out. Its epochs still catch
        // up, so once it is active again only payouts after that count against it.
        a.annulEpoch = pair.annulEpoch;
        a.payoutEpoch = pair.payoutEpoch;
    }

    function _payableOf(address _partner, uint256 _projectId) private view returns (uint256) {
        Pair storage pair = _pairs[_partner][_projectId];
        // A pair behind its partner's epoch was annulled with the partner and not touched since.
        return pair.partnerAnnulEpoch == _partners[_partner].annulEpoch ? pair.toPay : 0;
    }

    function _accrualAmount(AccrualKey calldata _key, AccrualStatus _status) private view returns (uint256) {
        Partner storage p = _partners[_key.partner];
        Pair storage pair = _pairs[_key.partner][_key.projectId];
        Accrual storage a = _accruals[_key.partner][_key.projectId][_key.referral];
        // A pair behind its partner's epoch counts as annulled, and so does every triple in it.
        if (pair.partnerAnnulEpoch != p.annulEpoch || a.annulEpoch != pair.annulEpoch) return 0;
        if (_status != AccrualStatus.Paused && a.payoutEpoch != pair.payoutEpoch) return 0;
        return a.amount;
    }

    function _investorPayable(address _inviter, uint256 _projectId)
        private
        view
        returns (SkipReason reason, bool ok, address to, uint256 amount)
    {
        if (projectActivatedAt[_projectId] == 0) return (SkipReason.NotActivated, false, address(0), 0);
        to = managerRegistry.recipientOf(_inviter);
        if (managerRegistry.isFrozen(to)) return (SkipReason.Frozen, false, to, 0);
        amount = _investorAccrued[_inviter][_projectId];
        if (amount == 0) return (SkipReason.NothingToPay, false, to, 0);
        if (usdc.balanceOf(address(this)) < amount) return (SkipReason.InsufficientBalance, false, to, amount);

        ok = true;
    }

    function _partnerPayable(address _partner, uint256 _projectId)
        private
        view
        returns (SkipReason reason, bool ok, address to, uint256 amount)
    {
        if (projectActivatedAt[_projectId] == 0) return (SkipReason.NotActivated, false, address(0), 0);
        if (_partners[_partner].status == AccrualStatus.Paused) {
            return (SkipReason.PartnerPaused, false, address(0), 0);
        }
        if (_pairStatus[_partner][_projectId] == AccrualStatus.Paused) {
            return (SkipReason.PayoutPaused, false, address(0), 0);
        }
        to = managerRegistry.recipientOf(_partner);
        if (managerRegistry.isFrozen(to)) return (SkipReason.Frozen, false, to, 0);
        amount = _payableOf(_partner, _projectId);
        if (amount == 0) return (SkipReason.NothingToPay, false, to, 0);
        if (usdc.balanceOf(address(this)) < amount) return (SkipReason.InsufficientBalance, false, to, amount);

        ok = true;
    }

    function _claimInvestor(address _inviter, uint256 _projectId) private {
        (SkipReason reason, bool ok, address to, uint256 amount) = _investorPayable(_inviter, _projectId);
        if (!ok) revert ClaimRefused(reason);

        _investorAccrued[_inviter][_projectId] = 0;

        usdc.safeTransfer(to, amount);
        emit BonusUSDCClaimed(_inviter, amount, _projectId);
    }
}
