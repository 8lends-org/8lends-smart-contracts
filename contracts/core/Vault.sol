// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "../interfaces/protocol/IManagerRegistry.sol";

/**
 * @title Vault
 * @notice Holds the USDC that backs 8LNDS, publishes the floor and buys tokens back at it.
 * @dev `floor = backing / denominator`, the denominator being the supply minus what the reserve
 *      addresses hold and minus `LOST_TOKENS`, which sit on wallets we can no longer reach.
 *      `backing` is kept on the books: it grows only through `contribute` and falls only by
 *      payouts to holders, so a plain USDC transfer never raises the floor. What is out with the
 *      custodian is derived as `backing + queuedLiabilities - balance`.
 */
contract Vault is Initializable, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20 for IERC20;

    /// @dev No version() at all means a deployment older than this field.
    uint256 public constant version = 1;

    uint256 public constant BASIS_POINTS = 1e6;

    /// @notice The floor is priced per one whole 8LNDS, `10 ** TOKEN_DECIMALS` units.
    uint256 public constant TOKEN_DECIMALS = 18;

    /// @notice All of the window, as a share.
    /// @dev Far finer than `BASIS_POINTS`, so that a small sale still leaves a trace in the window.
    uint256 public constant WINDOW_FULL = 1e18;

    /// @notice The least of the backing that must still be on chain after a placement. Checked at
    ///         `placeFunds` and nowhere else: a buffer that buybacks later eat
    ///         into is restored by the custodian sending money back, not caught.
    /// @dev The whole backing, so nothing can be placed; a lower share takes an upgrade.
    uint256 public constant MIN_BUFFER = 1_000_000;

    /// @notice The window's share of the denominator: what can leave at the floor within it.
    uint256 public constant WINDOW_SHARE = 200_000;

    /// @notice How many calendar days (UTC) a sale stays in the window, its own day included. A
    ///         sale made on day `d` leaves it at the start of day `d + WINDOW_DAYS`, whole.
    uint256 public constant WINDOW_DAYS = 30;

    /// @notice What a token past the window is paid, as a share of the floor. Part of the public
    ///         promise, so it is not a parameter.
    uint256 public constant DISCOUNT_PRICE = 950_000;

    /// @notice 8LNDS on our own wallets whose keys are lost, as it stood when the list was taken.
    ///         Left out of the denominator, the wallets themselves are marked in `isLost`.
    /// @dev A constant rather than a loop over the wallets: the floor is read on every sale.
    ///      It rests on nothing leaving those wallets, so it is valid only while
    ///      `Token.buyingEnabled` is off: 8LNDS then moves only to a pool, and the ways out through
    ///      this contract (`sell`, `sellFor`) refuse a lost wallet.
    ///      Never above what the wallets hold: too high overstates the floor, too low only
    ///      understates it. What arrives on them later stays in the denominator, on the safe side.
    uint256 public constant LOST_TOKENS = 3_712_330e18;

    IERC20 public token;
    IERC20 public usdc;

    IManagerRegistry public managerRegistry;

    /// @notice Everything standing behind the tokens in wallets — the numerator of the floor.
    /// @dev Grows by `contribute`, falls by buybacks and by promises written to the queue. Nothing
    ///      the owner does moves it, in either direction.
    uint256 public backing;

    address public custodian;

    /// @dev A list rather than a constant: the reserve is not upgradeable, so a mistake in it is
    ///      fixed by deploying a new one and moving the inventory. While both addresses are on
    ///      the list that move does not touch the floor.
    address[] private _reserves;
    mapping(address => bool) public isReserve;

    /// @notice Which reserve address bought-back tokens are sent to. Always one of `_reserves`.
    address public reserve;

    uint256 public totalBoughtTokens;
    uint256 public totalPaidUsdc;

    /// @dev What each of the last `WINDOW_DAYS` days took of the window, as a share, in a ring:
    ///      day `d` sits at `d % WINDOW_DAYS`. A share rather than a token count: a change of the
    ///      float resizes the window without moving the day a sale leaves it.
    uint256[WINDOW_DAYS] private _windowDays;
    /// @dev The sum of `_windowDays` as of `_windowDay`.
    uint256 private _windowSum;
    /// @dev The last day the ring was brought up to.
    uint256 private _windowDay;

    struct Ticket {
        address holder;
        uint64 queuedAt;
        uint256 tokenAmount;
        uint256 usdcOwed;
        uint256 claimed;
        uint256 cumulativeBefore;
    }

    /// @dev The queue is one scale in USDC: each ticket occupies the stretch from `cumulativeBefore`
    ///      to `cumulativeBefore + usdcOwed`, and the level standing against that scale is
    ///      `queuePaid` plus the balance. A ticket is due the part of its own stretch under the
    ///      level, less what it has already taken, so order needs no checking.
    Ticket[] private _tickets;

    /// @notice USDC already owed to claims standing in the queue. Already taken out of `backing`
    ///         when the promise was written, so that a claim is not counted twice.
    uint256 public queuedLiabilities;

    /// @notice Everything the queue has ever been paid.
    uint256 public queuePaid;

    address public fundraise;

    /// @notice Our own wallets whose keys are lost. They neither sell back nor buy from `Seller`.
    /// @dev Only ever added to, since their balance sits in `LOST_TOKENS`.
    mapping(address => bool) public isLost;

    event Bought(address indexed seller, uint256 tokenAmount, uint256 usdcAmount, uint256 floor);
    event Contributed(address indexed from, uint256 amount);
    event FundsPlaced(address indexed custodian, uint256 amount, uint256 placedCost);
    event Swept(address indexed to, uint256 amount);
    event Rescued(address indexed asset, address indexed to, uint256 amount);
    event CustodianSet(address indexed custodian);
    event ReserveStatusSet(address indexed reserve, bool status);
    event ReserveSet(address indexed reserve);
    event MarkedLost(address indexed wallet);
    /// @notice The part of a buyback the free balance could not cover. `tokenAmount` is the whole
    ///         sale's, the part paid on the spot is in the `Bought` beside it.
    event Queued(
        address indexed holder,
        uint256 indexed ticketId,
        uint256 tokenAmount,
        uint256 usdcOwed,
        uint256 queuedAt
    );
    event Claimed(address indexed holder, uint256 indexed ticketId, uint256 usdcAmount);

    error ZeroAddress();
    error ZeroAmount();
    error AmountTooSmall();
    error NotAHolder();
    error NotFundraise();
    error AccountFrozen();
    error AccountCompromised();
    error AccountLost();
    error NotAReserve();
    error ReserveInUse();
    error BelowMinimum(uint256 offered, uint256 minimum);
    error NotEnoughUsdc(uint256 requested, uint256 available);
    error NoSuchTicket();
    error NothingToClaim();
    error NoCustodian();
    error QueueNotEmpty();
    error ExcessOnBalance(uint256 excess);
    error BufferBreached(uint256 left, uint256 required);
    error NotRescuable(address asset);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _token, address _usdc, address _managerRegistry, address _fundraise)
        external
        initializer
    {
        if (
            _token == address(0) || _usdc == address(0) || _managerRegistry == address(0)
                || _fundraise == address(0)
        ) revert ZeroAddress();

        __Ownable_init(msg.sender);
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        token = IERC20(_token);
        usdc = IERC20(_usdc);
        managerRegistry = IManagerRegistry(_managerRegistry);
        fundraise = _fundraise;
        _windowDay = block.timestamp / 1 days;
    }

    // ── The floor ──

    function denominator() public view returns (uint256) {
        uint256 supply = token.totalSupply();
        uint256 shelved = LOST_TOKENS;

        uint256 count = _reserves.length;
        for (uint256 i; i < count; ) {
            shelved += token.balanceOf(_reserves[i]);
            unchecked {
                ++i;
            }
        }

        return supply > shelved ? supply - shelved : 0;
    }

    /// @notice USDC paid for `1e18` tokens. Never cached:
    ///         a floor cached across a batch is a floor that can be sold against after it moved.
    function floor() public view returns (uint256) {
        uint256 den = denominator();
        if (den == 0) return 0;
        return Math.mulDiv(backing, 10 ** TOKEN_DECIMALS, den);
    }

    /// @notice What a buyback pays, split into USDC paid at the floor and USDC paid at the
    ///         discount. A buyback that spills over the window does not pay the same per token
    ///         across the whole amount, and the holder sees that before signing.
    /// @dev Down, always. At a buyback priced exactly at the floor there is no slack, so rounding
    ///      up would drop the floor on the second transaction.
    function quoteSplit(uint256 _tokenAmount)
        public
        view
        returns (uint256 usdcOut, uint256 atFloor, uint256 atDiscount)
    {
        (, atFloor, atDiscount, ) = _split(_tokenAmount, windowUsed());
        usdcOut = atFloor + atDiscount;
    }

    // ── The window ──

    /// @notice Tokens that can leave at the floor within one window, at today's float.
    function windowCapacity() public view returns (uint256) {
        return Math.mulDiv(denominator(), WINDOW_SHARE, BASIS_POINTS);
    }

    /// @notice Tokens that can be sold at the floor right now.
    function windowAvailable() public view returns (uint256) {
        return _room(windowCapacity(), windowUsed());
    }

    /// @notice How much of the window the last `WINDOW_DAYS` days took, `WINDOW_FULL` being all of
    ///         it. Can exceed it: every token presented counts, the discounted ones included.
    function windowUsed() public view returns (uint256 used) {
        uint256 today = block.timestamp / 1 days;
        uint256 last = _windowDay;
        if (today >= last + WINDOW_DAYS) return 0;

        used = _windowSum;
        for (uint256 d = last + 1; d <= today; ) {
            used -= _windowDays[d % WINDOW_DAYS];
            unchecked {
                ++d;
            }
        }
    }

    /// @dev The write-side twin of `windowUsed`: empties the slots of the days that left the window
    ///      since the last sale, at most `WINDOW_DAYS` of them, and returns what is left. The caller
    ///      writes the sum back, together with its own sale.
    function _advanceWindow() private returns (uint256 used) {
        uint256 today = block.timestamp / 1 days;
        uint256 last = _windowDay;
        used = _windowSum;
        if (today == last) return used;

        uint256 elapsed = today - last;
        if (elapsed > WINDOW_DAYS) elapsed = WINDOW_DAYS;
        for (uint256 d = today - elapsed + 1; d <= today; ) {
            uint256 slot = d % WINDOW_DAYS;
            uint256 leaving = _windowDays[slot];
            if (leaving != 0) {
                used -= leaving;
                delete _windowDays[slot];
            }
            unchecked {
                ++d;
            }
        }

        _windowDay = today;
    }

    function _room(uint256 _capacity, uint256 _used) private pure returns (uint256) {
        if (_used >= WINDOW_FULL) return 0;
        return Math.mulDiv(_capacity, WINDOW_FULL - _used, WINDOW_FULL);
    }

    /// @dev Everything is read before the sale: the capacity it is measured against is the one the
    ///      seller saw, even though the sale itself shrinks the denominator. The whole amount enters
    ///      the window, the part past it included: the rule counts what was presented, not what was
    ///      paid at the floor.
    function _split(uint256 _tokenAmount, uint256 _used)
        private
        view
        returns (uint256 currentFloor, uint256 atFloor, uint256 atDiscount, uint256 share)
    {
        currentFloor = floor();

        uint256 capacity = windowCapacity();
        uint256 room = _room(capacity, _used);
        uint256 tokensAtFloor = _tokenAmount < room ? _tokenAmount : room;

        atFloor = Math.mulDiv(tokensAtFloor, currentFloor, 10 ** TOKEN_DECIMALS);
        atDiscount = Math.mulDiv(_tokenAmount - tokensAtFloor, currentFloor * DISCOUNT_PRICE, 10 ** TOKEN_DECIMALS * BASIS_POINTS);

        // Up, so the window never reads roomier than it is.
        if (capacity != 0) share = Math.mulDiv(_tokenAmount, WINDOW_FULL, capacity, Math.Rounding.Ceil);
    }

    function available() public view returns (uint256) {
        uint256 balance = usdc.balanceOf(address(this));
        uint256 owed = queuedLiabilities;
        return balance > owed ? balance - owed : 0;
    }

    // ── The books ──

    /// @notice USDC out with the custodian, carried at cost.
    /// @dev Money the custodian sends back by a plain transfer lowers this
    ///      by itself, which is the whole reason the books hold `backing` and not this.
    function placedCost() public view returns (uint256) {
        uint256 owed = backing + queuedLiabilities;
        uint256 balance = usdc.balanceOf(address(this));
        return owed > balance ? owed - balance : 0;
    }

    /// @notice Whatever arrived outside `contribute` once nothing was out with the custodian. Not
    ///         backing, not promised to anybody, and the only thing `sweep` can take.
    function excess() public view returns (uint256) {
        uint256 owed = backing + queuedLiabilities;
        uint256 balance = usdc.balanceOf(address(this));
        return balance > owed ? balance - owed : 0;
    }

    /// @notice Permissionless: whoever pays, every holder gains.
    /// @dev The one way money becomes backing. The fee share from `Fundraise`, the floor weight of
    ///      every sale by `Seller`, the opening transfer and anything the custodian earned on top
    ///      of what it was given all come in here. The custodian returning what it was given does
    ///      not: that is a plain transfer, and sending it through here would count it twice.
    function contribute(uint256 _amount) external nonReentrant {
        if (_amount == 0) revert ZeroAmount();

        backing += _amount;
        usdc.safeTransferFrom(msg.sender, address(this), _amount);

        emit Contributed(msg.sender, _amount);
    }

    // ── Buyback ──

    /**
     * @notice Needs an `approve` to this contract first — the token has no `permit`.
     * @dev The tokens go straight to the reserve in this same transaction, so this contract never
     *      holds 8LNDS and never has to be excluded from its own denominator.
     * @param _minUsdcOut The least the caller will accept, the queued part included. The floor is
     *                    read at execution, so without this a sale sent before someone else's
     *                    lands pays whatever the floor became.
     */
    function sell(uint256 _tokenAmount, uint256 _minUsdcOut) external nonReentrant {
        if (_tokenAmount == 0) revert ZeroAmount();
        _checkSeller(msg.sender);

        uint256 used = _advanceWindow();
        (uint256 currentFloor, uint256 atFloor, uint256 atDiscount, uint256 share) =
            _split(_tokenAmount, used);

        uint256 usdcAmount = atFloor + atDiscount;
        if (usdcAmount == 0) revert AmountTooSmall();
        if (usdcAmount < _minUsdcOut) revert BelowMinimum(usdcAmount, _minUsdcOut);

        // What the free balance cannot cover waits behind everyone already queued; the tokens and
        // the price are taken now either way.
        uint256 free = available();
        uint256 paidNow = usdcAmount < free ? usdcAmount : free;
        uint256 owed = usdcAmount - paidNow;

        backing -= usdcAmount;
        _windowDays[(block.timestamp / 1 days) % WINDOW_DAYS] += share;
        _windowSum = used + share;
        totalBoughtTokens += _tokenAmount;
        totalPaidUsdc += paidNow;
        if (owed != 0) _queue(msg.sender, _tokenAmount, owed);

        token.safeTransferFrom(msg.sender, reserve, _tokenAmount);
        if (paidNow != 0) usdc.safeTransfer(msg.sender, paidNow);

        emit Bought(msg.sender, _tokenAmount, paidNow, currentFloor);
    }

    /**
     * @notice A buyback paid to `fundraise`, for a holder investing with tokens. Always at the
     *         floor and outside the window: the money stays on the platform. Paid in full or not at
     *         all, never queued.
     * @dev The holder's `approve` is to this contract; only `fundraise` may spend it, and it passes
     *      its own caller as `_holder`.
     */
    function sellFor(address _holder, uint256 _tokenAmount, uint256 _minUsdcOut)
        external
        nonReentrant
        returns (uint256 usdcAmount)
    {
        if (msg.sender != fundraise) revert NotFundraise();
        if (_tokenAmount == 0) revert ZeroAmount();
        _checkSeller(_holder);

        uint256 currentFloor = floor();
        usdcAmount = Math.mulDiv(_tokenAmount, currentFloor, 10 ** TOKEN_DECIMALS);
        if (usdcAmount == 0) revert AmountTooSmall();
        if (usdcAmount < _minUsdcOut) revert BelowMinimum(usdcAmount, _minUsdcOut);

        uint256 free = available();
        if (usdcAmount > free) revert NotEnoughUsdc(usdcAmount, free);

        backing -= usdcAmount;
        totalBoughtTokens += _tokenAmount;
        totalPaidUsdc += usdcAmount;

        token.safeTransferFrom(_holder, reserve, _tokenAmount);
        usdc.safeTransfer(fundraise, usdcAmount);

        emit Bought(_holder, _tokenAmount, usdcAmount, currentFloor);
    }

    function _checkSeller(address _holder) private view {
        // Reserve addresses are outside the denominator, so they do not sell back.
        if (isReserve[_holder]) revert NotAHolder();
        // Outside the denominator too, through `LOST_TOKENS`.
        if (isLost[_holder]) revert AccountLost();
        // A frozen wallet, or one support has replaced, is taken to be in someone else's hands.
        if (managerRegistry.isFrozen(_holder)) revert AccountFrozen();
        if (managerRegistry.isCompromised(_holder)) revert AccountCompromised();
    }

    // ── Queue ──

    function _queue(address _holder, uint256 _tokenAmount, uint256 _owed) private {
        uint256 ticketId = _tickets.length;
        _tickets.push(
            Ticket({
                holder: _holder,
                queuedAt: uint64(block.timestamp),
                tokenAmount: _tokenAmount,
                usdcOwed: _owed,
                claimed: 0,
                cumulativeBefore: queuePaid + queuedLiabilities
            })
        );
        queuedLiabilities += _owed;

        emit Queued(_holder, ticketId, _tokenAmount, _owed, block.timestamp);
    }

    function claimable(uint256 _ticketId) public view returns (uint256) {
        if (_ticketId >= _tickets.length) revert NoSuchTicket();
        Ticket storage t = _tickets[_ticketId];

        uint256 level = queuePaid + usdc.balanceOf(address(this));
        if (level <= t.cumulativeBefore) return 0;

        uint256 reached = Math.min(level - t.cumulativeBefore, t.usdcOwed);
        return reached - t.claimed;
    }

    /// @dev Permissionless: the caller picks the moment and pays the gas, the money goes where the
    ///      registry says the holder is paid. The balance falls by exactly what `queuePaid` gains,
    ///      so the level does not move and one claim never reduces what anybody else can take.
    /// @dev The freeze is read on the recipient, not the holder: on a chain the holder is the
    ///      wallet that was taken, and its freeze must not hold money already routed elsewhere.
    function claim(uint256 _ticketId) external nonReentrant {
        uint256 amount = claimable(_ticketId);
        if (amount == 0) revert NothingToClaim();

        Ticket storage t = _tickets[_ticketId];
        address to = managerRegistry.recipientOf(t.holder);
        if (managerRegistry.isFrozen(to)) revert AccountFrozen();

        t.claimed += amount;
        queuePaid += amount;
        queuedLiabilities -= amount;
        totalPaidUsdc += amount;

        usdc.safeTransfer(to, amount);

        emit Claimed(t.holder, _ticketId, amount);
    }

    function ticket(uint256 _ticketId) external view returns (Ticket memory) {
        if (_ticketId >= _tickets.length) revert NoSuchTicket();
        return _tickets[_ticketId];
    }

    function queueLength() external view returns (uint256) {
        return _tickets.length;
    }

    // ── Placement ──

    /**
     * @dev Carried at cost: the backing does not move, so neither does the floor. Nothing leaves
     *      while the queue is owed anything — it would leave past somebody who has already handed
     *      over their tokens — and an excess on the balance is not ours to place: `sweep` it first.
     */
    function placeFunds(uint256 _amount) external onlyOwner nonReentrant {
        if (_amount == 0) revert ZeroAmount();
        if (custodian == address(0)) revert NoCustodian();
        if (queuedLiabilities != 0) revert QueueNotEmpty();

        uint256 stray = excess();
        if (stray != 0) revert ExcessOnBalance(stray);

        uint256 balance = usdc.balanceOf(address(this));
        if (_amount > balance) revert NotEnoughUsdc(_amount, balance);

        // The share is of the backing, not of the balance: what is already out still counts.
        uint256 left = balance - _amount;
        uint256 required = Math.mulDiv(backing, MIN_BUFFER, BASIS_POINTS, Math.Rounding.Ceil);
        if (left < required) revert BufferBreached(left, required);

        usdc.safeTransfer(custodian, _amount);

        emit FundsPlaced(custodian, _amount, placedCost());
    }

    /// @dev Bounded by `excess()`, which the owner cannot widen: the backing only ever falls by
    ///      what was paid to holders. So this reaches money that was never backing and was never
    ///      promised — a transfer that overshot the placed amount, or one sent here by mistake —
    ///      and nothing else.
    function sweep(address _to) external onlyOwner nonReentrant {
        if (_to == address(0)) revert ZeroAddress();

        uint256 amount = excess();
        if (amount == 0) revert ZeroAmount();

        usdc.safeTransfer(_to, amount);

        emit Swept(_to, amount);
    }

    /// @dev USDC has `sweep`, bounded by the books. 8LNDS should never be here at all, and an
    ///      exception for it would be a second way to move inventory.
    function rescue(address _asset, address _to, uint256 _amount) external onlyOwner {
        if (_asset == address(usdc) || _asset == address(token)) revert NotRescuable(_asset);
        if (_to == address(0)) revert ZeroAddress();
        if (_amount == 0) revert ZeroAmount();

        IERC20(_asset).safeTransfer(_to, _amount);

        emit Rescued(_asset, _to, _amount);
    }

    /// @notice The lever worth watching here: `placeFunds` is bounded, the destination is not.
    function setCustodian(address _custodian) external onlyOwner {
        if (_custodian == address(0)) revert ZeroAddress();

        custodian = _custodian;

        emit CustodianSet(_custodian);
    }

    // ── Reserve addresses ──

    function setReserveStatus(address _reserve, bool _status) external onlyOwner {
        if (_reserve == address(0)) revert ZeroAddress();
        if (isReserve[_reserve] == _status) return;

        if (_status) {
            isReserve[_reserve] = true;
            _reserves.push(_reserve);
        } else {
            if (_reserve == reserve) revert ReserveInUse();
            isReserve[_reserve] = false;

            uint256 count = _reserves.length;
            for (uint256 i; i < count; ) {
                if (_reserves[i] == _reserve) {
                    _reserves[i] = _reserves[count - 1];
                    _reserves.pop();
                    break;
                }
                unchecked {
                    ++i;
                }
            }
        }

        emit ReserveStatusSet(_reserve, _status);
    }

    /// @notice Moving it between two addresses that are both on the list does not touch the floor.
    function setReserve(address _reserve) external onlyOwner {
        if (!isReserve[_reserve]) revert NotAReserve();

        reserve = _reserve;

        emit ReserveSet(_reserve);
    }

    function reserves() external view returns (address[] memory) {
        return _reserves;
    }

    // ── Lost wallets ──

    /// @notice There is no way back: see `isLost`. A wallet already on the list is skipped.
    function markLost(address[] calldata _wallets) external onlyOwner {
        uint256 count = _wallets.length;
        for (uint256 i; i < count; ) {
            address wallet = _wallets[i];
            if (wallet == address(0)) revert ZeroAddress();
            if (!isLost[wallet]) {
                isLost[wallet] = true;
                emit MarkedLost(wallet);
            }
            unchecked {
                ++i;
            }
        }
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
