// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

/**
 * @title IVault
 * @notice Holds the USDC that backs 8LNDS, publishes the floor and buys tokens back at it.
 * @dev The floor is computed on every read, with no oracle and no signature anywhere near the path
 *      out — the right to leave cannot depend on how fresh an attestation is:
 *
 *          floor = backing / denominator
 *          denominator = totalSupply - what the reserve addresses hold
 *
 *      The backing is kept on the books, not read off the balance: it grows by `contribute` and
 *      falls by what goes out to holders, and nothing else. What is out with the custodian is
 *      derived from it, `backing + queuedLiabilities - balance`, so USDC that arrives outside any
 *      function reads as a return of placed money, then as an excess — never as backing. A stray
 *      transfer cannot overstate the floor, only fail to raise it.
 *
 *      Units follow `Buyback.price`: USDC, six decimals, per `1e18` tokens.
 */
interface IVault {
    // ── Events ──

    /// @notice A buyback that was paid out on the spot. `floor` is the one the sale went at, so it
    ///         does not have to be reconstructed from balances afterwards.
    event Bought(address indexed seller, uint256 tokenAmount, uint256 usdcAmount, uint256 floor);
    event BucketCapacitySet(uint256 capacity);
    /// @notice USDC entered the backing. The only event behind a rise of the floor.
    event Contributed(address indexed from, uint256 amount);
    /// @notice Part or all of a ticket was collected. A ticket can emit this more than once.
    event Claimed(address indexed holder, uint256 indexed ticketId, uint256 usdcAmount);
    event CustodianSet(address indexed custodian);
    /// @notice USDC left for the custodian. There is no event for it coming back: that is a plain
    ///         USDC transfer, watched on the token.
    event FundsPlaced(address indexed custodian, uint256 amount, uint256 placedCost);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    /// @notice A buyback that the free balance could not cover and that is now waiting. Carries the
    ///         moment and the number — without them the actual wait cannot be measured from outside.
    event Queued(
        address indexed holder,
        uint256 indexed ticketId,
        uint256 tokenAmount,
        uint256 usdcOwed,
        uint256 queuedAt
    );
    event ReserveSet(address indexed reserve);
    event ReserveStatusSet(address indexed reserve, bool status);
    event Rescued(address indexed asset, address indexed to, uint256 amount);
    event Swept(address indexed to, uint256 amount);

    // ── Functions ──

    /// @notice `1e6` is 100%.
    function BASIS_POINTS() external view returns (uint256);
    /// @notice The least of the backing that must still be on chain after a placement. Checked at `placeFunds` and nowhere else: a buffer that buybacks later eat
    ///         into is restored by the custodian sending money back, not caught.
    function MIN_BUFFER() external view returns (uint256);
    /// @notice Decides whether a buyback is paid on the spot or queued.
    function available() external view returns (uint256);
    /// @notice Everything standing behind the tokens in wallets — the numerator of the floor.
    /// @dev Grows by `contribute`, falls by buybacks and by promises written to the queue.
    ///      Nothing the owner does moves it, in either direction.
    function backing() external view returns (uint256);
    /// @notice What is left of the leaky bucket, in tokens, as of this block.
    /// @dev The bucket refills continuously rather than in periods: the level is derived from how
    ///      much time has passed since it was last drawn down, and is full again after thirty days.
    ///      A buyback larger than this is split — see `quoteSplit`.
    function bucketAvailable() external view returns (uint256);
    /// @notice The bucket's ceiling, in tokens — twenty per cent of the float, restated monthly.
    /// @dev Moving it changes the ceiling only and does not reset what has accrued; a reset would
    ///      turn the bucket into a latch that lets a single large exit through at full price.
    function bucketCapacity() external view returns (uint256);
    /// @dev Permissionless: the caller picks the moment and pays the gas, the money goes to the
    ///      ticket's holder. The balance falls by exactly what the queue's paid total gains, so the
    ///      level the whole queue is measured against does not move — one claim never reduces what
    ///      anybody else can take.
    function claim(uint256 _ticketId) external;
    /// @notice Permissionless: whoever pays, every holder gains.
    /// @dev The one way money becomes backing — the fee share from `Fundraise`, the floor weight
    ///      of every sale by `Seller`, the opening transfer, and what the custodian earned on top
    ///      of what it was given. Needs an `approve` first. Not for the custodian returning what
    ///      it was given: that is a plain transfer, and sending it through here counts it twice.
    function contribute(uint256 _amount) external;
    /// @dev The queue is one scale in USDC: each ticket occupies the stretch from `cumulativeBefore`
    ///      to `cumulativeBefore + usdcOwed`, and the level standing against that scale is
    ///      everything the queue has been paid plus everything on the balance. A ticket is due the
    ///      part of its own stretch that lies under the level, less what it has already taken. Order
    ///      needs no checking: a later ticket's stretch begins where every earlier one ends.
    function claimable(uint256 _ticketId) external view returns (uint256);
    function custodian() external view returns (address);
    function denominator() external view returns (uint256);
    /// @notice Whatever arrived outside `contribute` once nothing was out with the custodian. Not
    ///         backing, not promised to anybody, and the only thing `sweep` can take.
    function excess() external view returns (uint256);
    /// @notice USDC paid for `1e18` tokens, six decimals, rounded down.
    /// @dev Never cached: a floor cached across a batch is a floor that
    ///      can be sold against after it has moved. Zero while the denominator is zero.
    function floor() external view returns (uint256);
    function isReserve(address account) external view returns (bool);
    function owner() external view returns (address);
    /// @dev Carried at cost: the backing does not move, so neither does the floor. Nothing leaves
    ///      while the queue is owed anything — it would leave past somebody who has already handed
    ///      over their tokens. `MIN_BUFFER` is a share of the backing, not of the balance: what is
    ///      already out still counts. An excess on the balance is not ours to place: `sweep` it first.
    function placeFunds(uint256 _amount) external;
    /// @notice USDC out with the custodian, carried at cost.
    /// @dev Money the custodian sends back by a plain transfer lowers this by itself; there is no return function.
    function placedCost() external view returns (uint256);
    function queueLength() external view returns (uint256);
    /// @notice USDC already owed to tickets in the queue.
    /// @dev Subtracted from the backing so that a buyback is not counted twice — once as a promise
    ///      and once as a balance.
    function queuedLiabilities() external view returns (uint256);
    /// @dev Down, always: at a buyback priced exactly at the floor there is no slack, so rounding
    ///      up would drop the floor on the second transaction.
    function quote(uint256 _tokenAmount) external view returns (uint256);
    /// @notice The same total as `quote`, split into the part paid at the floor and the part paid
    ///         at the discount.
    /// @dev What fits in the bucket goes at the floor, the overflow at `0.95 x floor`, both in one
    ///      transaction. The front end needs the split before the holder signs: a buyback that
    ///      spills over the bucket does not pay the same per token across the whole amount.
    function quoteSplit(uint256 _tokenAmount)
        external
        view
        returns (uint256 usdcOut, uint256 atFloor, uint256 atDiscount);
    function renounceOwnership() external;
    /// @notice Which reserve address bought-back tokens are sent to. Always one of `reserves()`.
    function reserve() external view returns (address);
    /// @dev A list rather than one address: the reserve is not upgradeable, so a mistake in it is
    ///      fixed by deploying a new one and moving the inventory, and while both sit on this list
    ///      that move does not touch the floor.
    function reserves() external view returns (address[] memory);
    /// @dev USDC has `sweep`, bounded by the books. 8LNDS should never be here at all, and an
    ///      exception for it would be a second way to move inventory.
    function rescue(address _asset, address _to, uint256 _amount) external;
    /// @dev Needs an `approve` to this contract first; the token has no `permit`. The tokens go
    ///      straight to the active reserve in the same transaction, so this contract never holds
    ///      8LNDS. Reserve addresses are refused: they are outside the denominator.
    /// @param _minUsdcOut The least the caller will accept. Without it a sale sent before someone
    ///                    else's lands pays whatever the floor became.
    function sell(uint256 _tokenAmount, uint256 _minUsdcOut) external;
    function setBucketCapacity(uint256 _capacity) external;
    /// @notice The lever worth watching here: `placeFunds` is bounded, the destination is not.
    function setCustodian(address _custodian) external;
    /// @dev Moving between two addresses that are both on the list does not touch the floor.
    function setReserve(address _reserve) external;
    /// @dev Bounded by `excess()`, which the owner cannot widen: the backing only ever falls by what
    ///      was paid to holders. So this reaches money that was never backing and was never
    ///      promised — a transfer that overshot the placed amount, or one sent here by mistake —
    ///      and nothing else.
    function sweep(address _to) external;
    /// @dev Adding one takes its balance out of the denominator at once, so the floor rises;
    ///      removing one puts it back.
    function setReserveStatus(address _reserve, bool _status) external;
    /// @dev `usdcOwed` was fixed when the ticket was written, together with the tokens — which the
    ///      protocol took then and there — so a later move of the floor does not change it.
    ///      `claimed` is how much of it has been collected, `cumulativeBefore` where this ticket's
    ///      stretch starts on the queue's scale.
    function ticket(uint256 _ticketId)
        external
        view
        returns (
            address holder,
            uint256 tokenAmount,
            uint256 usdcOwed,
            uint256 claimed,
            uint256 cumulativeBefore,
            uint256 queuedAt
        );
    /// @notice Every ticket this address holds, in the order they were written.
    function ticketsOf(address _holder) external view returns (uint256[] memory);
    function token() external view returns (address);
    function totalBoughtTokens() external view returns (uint256);
    function totalPaidUsdc() external view returns (uint256);
    function transferOwnership(address newOwner) external;
    function usdc() external view returns (address);
    function version() external view returns (uint256);
}
