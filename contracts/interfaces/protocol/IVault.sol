// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

interface IVault {
    event Bought(address indexed seller, uint256 tokenAmount, uint256 usdcAmount, uint256 floor);
    event Contributed(address indexed from, uint256 amount);
    /// @notice Part or all of a ticket was collected. A ticket can emit this more than once.
    event Claimed(address indexed holder, uint256 indexed ticketId, uint256 usdcAmount);
    event CustodianSet(address indexed custodian);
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

    function BASIS_POINTS() external view returns (uint256);
    function MIN_BUFFER() external view returns (uint256);
    function available() external view returns (uint256);
    function backing() external view returns (uint256);
    function bucketAvailable() external view returns (uint256);
    function bucketCapacity() external view returns (uint256);
    /// @dev Permissionless: the caller picks the moment and pays the gas, the money goes to the
    ///      ticket's holder. The balance falls by exactly what the queue's paid total gains, so the
    ///      level the whole queue is measured against does not move — one claim never reduces what
    ///      anybody else can take.
    function claim(uint256 _ticketId) external;
    function contribute(uint256 _amount) external;
    /// @dev The queue is one scale in USDC: each ticket occupies the stretch from `cumulativeBefore`
    ///      to `cumulativeBefore + usdcOwed`, and the level standing against that scale is
    ///      everything the queue has been paid plus everything on the balance. A ticket is due the
    ///      part of its own stretch that lies under the level, less what it has already taken. Order
    ///      needs no checking: a later ticket's stretch begins where every earlier one ends.
    function claimable(uint256 _ticketId) external view returns (uint256);
    function custodian() external view returns (address);
    function denominator() external view returns (uint256);
    function excess() external view returns (uint256);
    function floor() external view returns (uint256);
    function isReserve(address account) external view returns (bool);
    function owner() external view returns (address);
    function placeFunds(uint256 _amount) external;
    function placedCost() external view returns (uint256);
    function queueLength() external view returns (uint256);
    function queuedLiabilities() external view returns (uint256);
    function quoteSplit(uint256 _tokenAmount)
        external
        view
        returns (uint256 usdcOut, uint256 atFloor, uint256 atDiscount);
    function renounceOwnership() external;
    function reserve() external view returns (address);
    function reserves() external view returns (address[] memory);
    function rescue(address _asset, address _to, uint256 _amount) external;
    function sell(uint256 _tokenAmount, uint256 _minUsdcOut) external;
    function setCustodian(address _custodian) external;
    function setReserve(address _reserve) external;
    function sweep(address _to) external;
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
