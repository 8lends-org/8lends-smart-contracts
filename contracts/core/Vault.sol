// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";

/**
 * @title Vault
 * @notice Holds the USDC that backs 8LNDS, publishes the floor and buys tokens back at it.
 * @dev The floor is computed here on every read, with no oracle and no signature anywhere near
 *      the path out: the right to leave cannot depend on how fresh an attestation is.
 *
 *          floor = backing / denominator
 *          denominator = totalSupply - what the reserve addresses hold
 *
 *      The backing is kept on the books, not read off the balance. It grows by what comes in
 *      through `contribute` and falls by what goes out to holders; placement and its return do
 *      not touch it, because money with the custodian is still ours, carried at cost. What is
 *      out is then not stored but derived: `backing + queuedLiabilities - balance`. The point of
 *      that direction is what it does to USDC that arrives outside any function — it reads as a
 *      return of placed money while there is any, and as an excess over the backing after that.
 *      Never as backing: a stray transfer cannot overstate the floor, only fail to raise it.
 *
 *      Units follow `Buyback.price`: USDC, six decimals, per `1e18` tokens.
 *
 *      `queuedLiabilities` is written by the queue, not by anything here. It stands in the
 *      formula and in storage from the first deployment anyway, because adding the term later
 *      would mean recomputing a floor that has already been published, and moving the slots
 *      underneath a live proxy.
 */
contract Vault is Initializable, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20 for IERC20;

    /// @dev No version() at all means a deployment older than this field.
    uint256 public constant version = 1;

    uint256 public constant BASIS_POINTS = 1e6;

    /// @notice The floor is priced per one whole 8LNDS, `10 ** TOKEN_DECIMALS` units.
    uint256 public constant TOKEN_DECIMALS = 18;

    /// @notice All of the bucket, as a share.
    /// @dev Far finer than `BASIS_POINTS`: a second of refill is one part in 2 592 000, which would
    ///      round to nothing there.
    uint256 public constant BUCKET_FULL = 1e18;

    /// @notice The least of the backing that must still be on chain after a placement. Checked at
    ///         `placeFunds` and nowhere else: a buffer that buybacks later eat
    ///         into is restored by the custodian sending money back, not caught.
    /// @dev A setter would need a lower bound of its own, and nobody has asked for one.
    uint256 public constant MIN_BUFFER = 400_000;

    /// @notice The bucket's share of the denominator: what can leave at the floor in thirty days.
    uint256 public constant BUCKET_SHARE = 200_000;

    uint256 public constant BUCKET_REFILL = 30 days;

    /// @notice What a token past the bucket is paid, as a share of the floor. Part of the public
    ///         promise, so it is not a parameter.
    uint256 public constant DISCOUNT_PRICE = 950_000;

    IERC20 public token;
    IERC20 public usdc;

    /// @notice Everything standing behind the tokens in wallets — the numerator of the floor.
    /// @dev Grows by `contribute`, falls by buybacks and by promises written to the queue. Nothing
    ///      the owner does moves it, in either direction.
    uint256 public backing;

    /// @notice USDC already owed to claims standing in the queue. Already taken out of `backing`
    ///         when the promise was written, so that a claim is not counted twice.
    /// @dev Written by the queue.
    uint256 public queuedLiabilities;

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

    /// @notice How much of the bucket is used, `BUCKET_FULL` being all of it, as of `bucketUpdatedAt`.
    /// @dev A share rather than a token count: the capacity follows the denominator, and a share
    ///      drains on the same clock whatever the capacity does, so a change of the float resizes
    ///      the bucket without moving the day it is full again.
    uint256 public bucketUsed;
    uint256 public bucketUpdatedAt;

    event Bought(address indexed seller, uint256 tokenAmount, uint256 usdcAmount, uint256 floor);
    event Contributed(address indexed from, uint256 amount);
    event FundsPlaced(address indexed custodian, uint256 amount, uint256 placedCost);
    event Swept(address indexed to, uint256 amount);
    event Rescued(address indexed asset, address indexed to, uint256 amount);
    event CustodianSet(address indexed custodian);
    event ReserveStatusSet(address indexed reserve, bool status);
    event ReserveSet(address indexed reserve);

    error ZeroAddress();
    error ZeroAmount();
    error AmountTooSmall();
    error NotAHolder();
    error NotAReserve();
    error ReserveInUse();
    error BelowMinimum(uint256 offered, uint256 minimum);
    error NotEnoughUsdc(uint256 requested, uint256 available);
    error NoCustodian();
    error QueueNotEmpty();
    error ExcessOnBalance(uint256 excess);
    error BufferBreached(uint256 left, uint256 required);
    error NotRescuable(address asset);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _token, address _usdc) external initializer {
        if (_token == address(0) || _usdc == address(0)) revert ZeroAddress();

        __Ownable_init(msg.sender);
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        token = IERC20(_token);
        usdc = IERC20(_usdc);
        bucketUpdatedAt = block.timestamp;
    }

    // ── The floor ──

    function denominator() public view returns (uint256) {
        uint256 supply = token.totalSupply();
        uint256 shelved;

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
    ///         discount. A buyback that spills over the bucket does not pay the same per token
    ///         across the whole amount, and the holder sees that before signing.
    /// @dev Down, always. At a buyback priced exactly at the floor there is no slack, so rounding
    ///      up would drop the floor on the second transaction.
    function quoteSplit(uint256 _tokenAmount)
        public
        view
        returns (uint256 usdcOut, uint256 atFloor, uint256 atDiscount)
    {
        (, atFloor, atDiscount, ) = _split(_tokenAmount);
        usdcOut = atFloor + atDiscount;
    }

    // ── The bucket ──

    function bucketCapacity() public view returns (uint256) {
        return Math.mulDiv(denominator(), BUCKET_SHARE, BASIS_POINTS);
    }

    /// @notice Tokens that can be sold at the floor right now.
    function bucketAvailable() public view returns (uint256) {
        return _bucketRoom(bucketCapacity(), _bucketUsedNow());
    }

    /// @dev Rounded down, so the bucket drains no faster than it should.
    function _bucketUsedNow() private view returns (uint256) {
        uint256 drained = Math.mulDiv(block.timestamp - bucketUpdatedAt, BUCKET_FULL, BUCKET_REFILL);
        uint256 used = bucketUsed;
        return used > drained ? used - drained : 0;
    }

    function _bucketRoom(uint256 _capacity, uint256 _used) private pure returns (uint256) {
        return Math.mulDiv(_capacity, BUCKET_FULL - _used, BUCKET_FULL);
    }

    /// @dev Everything is read before the sale: the capacity it is measured against is the one the
    ///      seller saw, even though the sale itself shrinks the denominator.
    function _split(uint256 _tokenAmount)
        private
        view
        returns (uint256 currentFloor, uint256 atFloor, uint256 atDiscount, uint256 usedAfter)
    {
        currentFloor = floor();

        uint256 capacity = bucketCapacity();
        usedAfter = _bucketUsedNow();
        uint256 room = _bucketRoom(capacity, usedAfter);
        uint256 tokensAtFloor = _tokenAmount < room ? _tokenAmount : room;

        atFloor = Math.mulDiv(tokensAtFloor, currentFloor, 10 ** TOKEN_DECIMALS);
        atDiscount = Math.mulDiv(_tokenAmount - tokensAtFloor, currentFloor * DISCOUNT_PRICE, 10 ** TOKEN_DECIMALS * BASIS_POINTS);

        // Up, so the bucket never reads roomier than it is.
        if (tokensAtFloor != 0) {
            usedAfter += Math.mulDiv(tokensAtFloor, BUCKET_FULL, capacity, Math.Rounding.Ceil);
            if (usedAfter > BUCKET_FULL) usedAfter = BUCKET_FULL;
        }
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
     * @param _minUsdcOut The least the caller will accept. The floor is read at execution, so
     *                    without this a sale sent before someone else's lands pays whatever the
     *                    floor became.
     */
    function sell(uint256 _tokenAmount, uint256 _minUsdcOut) external nonReentrant {
        if (_tokenAmount == 0) revert ZeroAmount();
        // Reserve addresses are outside the denominator, so they do not sell back.
        if (isReserve[msg.sender]) revert NotAHolder();

        (uint256 currentFloor, uint256 atFloor, uint256 atDiscount, uint256 usedAfter) =
            _split(_tokenAmount);

        uint256 usdcAmount = atFloor + atDiscount;
        if (usdcAmount == 0) revert AmountTooSmall();
        if (usdcAmount < _minUsdcOut) revert BelowMinimum(usdcAmount, _minUsdcOut);

        uint256 free = available();
        if (usdcAmount > free) revert NotEnoughUsdc(usdcAmount, free);

        backing -= usdcAmount;
        bucketUsed = usedAfter;
        bucketUpdatedAt = block.timestamp;
        totalBoughtTokens += _tokenAmount;
        totalPaidUsdc += usdcAmount;

        token.safeTransferFrom(msg.sender, reserve, _tokenAmount);
        usdc.safeTransfer(msg.sender, usdcAmount);

        emit Bought(msg.sender, _tokenAmount, usdcAmount, currentFloor);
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

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
