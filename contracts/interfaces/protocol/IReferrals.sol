// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

/// @notice Both referral programmes in one contract: investors invite investors, partners bring in
///         people by promo code. One inviter per user, bound on the first investment that names one
///         and never rebound. The binding's kind, not the inviter's address, picks the rate.
///         The investor programme keeps RewardSystem's claim, rate and event names; no vesting here.
/// @dev Fundraise calls recordInvestment and activateProjectRewards inside an investment and a pool
///      transfer, so neither reverts on any partner, accrual or balance state.
///      Both programmes pay from the contract's USDC balance. Fundraise fills it out of the
///      platform fee as each pool goes to the borrower, up to projectAccrued; the owner tops up
///      whatever the fee does not cover, and RewardSystem sends what it migrates for projects
///      already activated.
interface IReferrals {
    enum Kind {
        None,
        Investor,
        Partner
    }

    /// @dev Why a pair was left out of payPartners or payInvestors; what it owes stays as it was.
    ///      PartnerPaused and PayoutPaused never come from payInvestors.
    enum SkipReason {
        NotActivated,
        PartnerPaused,
        Frozen,
        NothingToPay,
        InsufficientBalance,
        PayoutPaused
    }

    /// @dev Set on a partner, a pair and a triple; the strictest of the three applies, Annulled over
    ///      Paused over Active. Paused holds what is accrued and what comes later; Annulled zeroes
    ///      what is accrued, paused included, and later investments accrue nothing; Active accrues
    ///      and pays. Termination is separate: a date, not a status. Setting the status already
    ///      in place reverts.
    enum AccrualStatus {
        Active,
        Paused,
        Annulled
    }

    /// @dev What a payout settles: everything one partner earned on one project, paused accruals aside.
    struct PayoutKey {
        address partner;
        uint256 projectId;
    }

    struct AccrualKey {
        address partner;
        uint256 projectId;
        address referral;
    }

    // ── Investor programme, as in RewardSystem ──
    /// @notice An investor binding; a partner binding emits PartnerReferralRegistered instead.
    event UserRegistered(address indexed user, address indexed inviter);
    event InvestmentRecorded(address indexed user, uint256 amount, uint256 projectId);
    /// @param user The inviter credited.
    /// @param child The investor whose investment earned it.
    event ReferralBonusRecorded(address indexed user, uint256 amount, address indexed child, uint256 projectId);
    event BonusUSDCClaimed(address indexed user, uint256 amount, uint256 projectId);
    event InvestorPaymentSkipped(address indexed inviter, uint256 indexed projectId, SkipReason reason);
    /// @notice Emitted for every project, whichever programme its accruals belong to.
    event ProjectRewardsActivated(uint256 indexed projectId, uint256 timestamp);

    // ── Partner programme ──
    event PartnerReferralRegistered(address indexed user, address indexed partner);
    /// @param rate Basis points of 1e6, fixed at the investment.
    event PartnerAccrualRecorded(
        address indexed partner, uint256 indexed projectId, address indexed referral, uint256 amount, uint256 rate
    );
    /// @param referral Zero when the status is set on the pair.
    event AccrualStatusSet(
        address indexed partner, uint256 indexed projectId, address indexed referral, AccrualStatus status, address by
    );
    /// @param referral Zero for the pair.
    /// @param amount Everything zeroed, paused accruals included.
    event AccrualsAnnulled(address indexed partner, uint256 indexed projectId, address indexed referral, uint256 amount);
    /// @param to Where the money went: the partner's own address or its replacement in
    ///        ManagerRegistry.
    event PartnerPaid(address indexed partner, uint256 indexed projectId, address to, uint256 amount);
    event PartnerPaymentSkipped(address indexed partner, uint256 indexed projectId, SkipReason reason);
    event PartnerAdded(address indexed partner, uint256 rate);
    event PartnerRateSet(address indexed partner, uint256 rate);
    event PartnerStatusSet(address indexed partner, AccrualStatus status);
    /// @param amount Everything zeroed on every project of the partner, paused accruals included.
    event PartnerAccrualsAnnulled(address indexed partner, uint256 amount);
    /// @param at When the termination takes effect: the call's time or a later date.
    event PartnerTerminated(address indexed partner, uint256 at);
    event PartnerTerminationCanceled(address indexed partner);

    // ── Migration and owner ──
    event Migrated(address indexed inviter, uint256 indexed projectId, uint256 amount);
    event BindingMigrated(address indexed user, address indexed inviter);
    event Withdrawn(address indexed token, uint256 amount, address recipient);
    event PayerSet(address indexed payer, bool status);

    // ── Fundraise ──
    /// @notice Binds the user on the first call with a non-zero inviter: a partner binding when the
    ///         inviter is a partner whose termination has not taken effect, an investor binding
    ///         otherwise, a terminated partner included. Accrues only when the inviter matches the
    ///         binding. Once a partner's termination is in force, the referrals bound to it as a
    ///         partner accrue nothing at either rate; those it binds afterwards earn it the
    ///         investor rate.
    /// @param _loanToken Ignored; kept so Fundraise calls the same signature as RewardSystem.
    function recordInvestment(address _user, uint256 _amount, address _inviter, uint256 _projectId, address _loanToken)
        external;
    function activateProjectRewards(uint256 _projectId, uint256 _totalInvested, uint256 _maxUSDNeeded) external;

    // ── Investor programme, as in RewardSystem ──
    /// @notice Reverts with the SkipReason when the pool has not gone to the borrower, nothing is
    ///         owed, the recipient is frozen or the balance falls short.
    function claimUSDCForProject(uint256 _projectId) external;
    /// @notice All or nothing: one project that would revert claimUSDCForProject reverts the batch.
    function claimUSDCForProjectBatch(uint256[] calldata _projectIds) external;
    /// @notice Admin. Pays each inviter their accrual on the paired project; the arrays run in
    ///         parallel. A pair that cannot be paid is skipped with InvestorPaymentSkipped; the rest
    ///         go through.
    function payInvestors(address[] calldata _inviters, uint256[] calldata _projectIds) external;
    /// @notice Admin or owner. Basis points of 1e6, up to MAX_REFERRAL_PERCENTAGE.
    function setParameters(uint256 _referralPercentage) external;

    function BASIS_POINTS() external view returns (uint256);
    function MAX_REFERRAL_PERCENTAGE() external view returns (uint256);
    function referralPercentage() external view returns (uint256);
    /// @notice The inviter of either kind; inviterOf also says which.
    function getUserInfo(address _user) external view returns (address inviter);
    /// @notice When the project's pool went to the borrower; 0 until then.
    function projectActivatedAt(uint256 _projectId) external view returns (uint256);
    /// @notice Everything accrued on the project at either rate, annulled accruals included. What
    ///         Fundraise sends here out of the platform fee when the pool goes to the borrower.
    function projectAccrued(uint256 _projectId) external view returns (uint256);
    function getProjectRewards(address _user, uint256 _projectId)
        external
        view
        returns (uint256 totalUSDC, bool isActivated);
    function getProjectsRewardsTotal(address _user, uint256[] calldata _projectIds)
        external
        view
        returns (uint256 totalUSDC);

    // ── Partners: a manager in ManagerRegistry ──
    /// @notice Reverts for an address ever added, terminated included: termination is final.
    /// @param _rate Basis points of 1e6, up to MAX_PARTNER_RATE.
    function addPartner(address _partner, uint256 _rate) external;
    /// @notice Applies to investments made after the call. Up to MAX_PARTNER_RATE.
    function setPartnerRate(address _partner, uint256 _rate) external;
    /// @notice Every project of the partner; a pair's or a referral's own status still applies when
    ///         it is stricter. Works whether a termination is scheduled, in force or neither.
    function setPartnerStatus(address _partner, AccrualStatus _status) external;
    /// @notice Final. From _at on, referrals bound as the partner's accrue nothing (see
    ///         recordInvestment); everything accrued before stays payable as its status allows.
    ///         An _at not after the call terminates at once; until a later _at the partner stays as
    ///         it is, and calling again moves the date. Reverts once the termination has taken
    ///         effect.
    function terminatePartner(address _partner, uint64 _at) external;
    /// @notice Drops a termination whose date has not come yet.
    function cancelTermination(address _partner) external;

    // ── Partner accruals ──
    /// @notice Manager. One referral's share of the pair; the pair's and the partner's statuses still
    ///         apply when stricter. Reverts unless the referral is bound to the partner. Annulled
    ///         followed by Active or Paused zeroes what is unpaid and then lets new investments
    ///         accrue or holds them.
    function setAccrualStatus(AccrualKey calldata _key, AccrualStatus _status) external;
    /// @notice Manager. The whole pair; the partner's and a referral's statuses still apply when
    ///         stricter.
    function setPayoutStatus(PayoutKey calldata _key, AccrualStatus _status) external;
    /// @notice Payer. Pays each listed pair what the partner earned on that project and is not
    ///         paused, once the project's pool went to the borrower. A pair that cannot be paid is
    ///         skipped with PartnerPaymentSkipped; the rest go through.
    function payPartners(PayoutKey[] calldata _keys) external;

    /// @notice 10 000, that is 1%: the most any partner's rate can be.
    function MAX_PARTNER_RATE() external view returns (uint256);
    function inviterOf(address _user) external view returns (address inviter, Kind kind);
    /// @notice The partner is terminated once terminatedAt is set and has come; before that it is
    ///         the scheduled date, 0 when none. status is the one set on the partner and says
    ///         nothing about termination.
    function partnerInfo(address _partner)
        external
        view
        returns (bool isPartner, AccrualStatus status, uint256 rate, uint256 terminatedAt);
    /// @notice The referral's accrual and the status set on this triple, without the pair's.
    function partnerAccrual(AccrualKey calldata _key)
        external
        view
        returns (uint256 amount, AccrualStatus status);
    /// @notice The pair's sum without paused referrals, whether the project's pool went to the
    ///         borrower, and the status set on the pair. The partner's own status is not applied:
    ///         read it from partnerInfo.
    function partnerPayout(PayoutKey calldata _key)
        external
        view
        returns (uint256 amount, bool activated, AccrualStatus status);

    // ── Migration ──
    /// @notice REWARD_SYSTEM only, from its migrateReferrals. Every amount adds to projectAccrued:
    ///         Fundraise reads it once, at the pool transfer, so the fee pays for a project not yet
    ///         activated on either side, and RewardSystem sends the USDC for the rest in the same
    ///         call. A non-zero _activatedAt is RewardSystem's activation time, kept here unless the
    ///         project is already activated. Zero amounts are skipped.
    function importInvestorAccruals(
        address[] calldata _inviters,
        uint256[] calldata _projectIds,
        uint256[] calldata _amounts,
        uint256[] calldata _activatedAt
    ) external;
    /// @notice REWARD_SYSTEM only, from its migrateBindings. Binds each user as an investor
    ///         referral, whatever the inviter is now; a user already bound here keeps that binding.
    function importBindings(address[] calldata _users, address[] calldata _inviters) external;
    function REWARD_SYSTEM() external view returns (address);

    // ── Owner ──
    function withdraw(address _token, uint256 _amount, address _recipient) external;
    /// @notice The payer role lives in this contract only, apart from ManagerRegistry: it runs
    ///         payPartners and nothing else.
    function setPayer(address _payer, bool _status) external;
    function isPayer(address _account) external view returns (bool);
}
