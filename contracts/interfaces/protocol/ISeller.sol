// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

/**
 * @title ISeller
 * @notice Sells 8LNDS out of the reserve at `multiplier x floor`, and mints against full backing
 *         when the reserve runs dry.
 * @dev Two things never bend, whatever the parameters say. Nothing is sold below the floor — the
 *      multiplier cannot be set under `1.0`. And the floor weight of every token sold reaches the
 *      vault in the same transaction; otherwise the sold token joins the denominator without adding
 *      backing, and the floor falls for everybody. Only the markup is split, and the share of it
 *      that goes to the vault is a parameter.
 *
 *      Volume is not counted here and not capped here: the right to buy, the league and how much
 *      this address may take are all in the backend's signature. On a backend a change of rule
 *      costs a deploy; in the contract that holds the money it would cost an upgrade, a
 *      storage-layout review and another audit.
 */
interface ISeller {
    // ── Events ──

    /// @notice Tokens were printed to cover a sale the reserve could not.
    event Minted(uint256 amount, uint256 mintedThisYear);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event PriceMultiplierSet(uint256 multiplier);
    event ReserveSet(address indexed reserve);
    /// @notice One purchase. `usdcAmount` is what was actually charged, `toVault` and `toTreasury`
    ///         how it split, `floor` the one the sale was priced off.
    event Sold(
        address indexed buyer,
        uint256 tokenAmount,
        uint256 usdcAmount,
        uint256 toVault,
        uint256 toTreasury,
        uint256 floor
    );
    event TreasurySet(address indexed treasury);
    event TrustedSignerSet(address indexed signer);
    event VaultMarkupShareSet(uint256 share);
    event VaultSet(address indexed vault);

    // ── Functions ──

    /// @notice `1e6`, not 10000: `1_000_000` is 100%.
    function BASIS_POINTS() external view returns (uint256);
    /// @notice In BASIS_POINTS of the supply the year opened with. A constant, not a parameter: a ceiling the
    ///         owner can raise is not a ceiling.
    function MAX_ANNUAL_MINT_RATE() external view returns (uint256);
    /// @notice How long a mint year runs. It starts at the first mint, not on a calendar date.
    function MINT_YEAR() external view returns (uint256);
    /**
     * @dev Paid by the buyer's EIP-3009 authorisation rather than an allowance, so there is no
     *      `approve` and no transaction from the buyer. Anyone may submit it: the money can only
     *      move from `_buyer` to this contract, and the tokens and change only to `_buyer`.
     *
     *      Replay is settled by the authorisation: USDC spends `_authNonce` on first use, and the
     *      backend's signature is bound to it, so neither outlives the other. There is no nonce of
     *      our own, which also means the backend may issue several approvals at once and they can
     *      be spent in any order.
     * @param _buyer Who pays and who receives. The `from` of the authorisation and the `buyer` of
     *               the backend's signature are this one value, so the two cannot name different
     *               people.
     * @param _maxUsdcCost A cap, not the price: the floor and the multiplier are read at execution
     *                     while both signatures were issued earlier. The authorisation moves this
     *                     whole amount and the difference comes back.
     * @param _sig EIP-712 over `Buy(address buyer,uint256 tokenAmount,uint256 maxUsdcCost,
     *             bytes32 authorizationNonce,uint256 deadline)`, domain
     *             `EIP712Domain(uint256 chainId,address verifyingContract)`.
     * @param _authNonce The nonce of the USDC authorisation, spent on first use.
     */
    function buy(
        address _buyer,
        uint256 _tokenAmount,
        uint256 _maxUsdcCost,
        uint256 _deadline,
        bytes calldata _sig,
        uint256 _validAfter,
        uint256 _validBefore,
        bytes32 _authNonce,
        bytes calldata _authSig
    ) external;
    function managerRegistry() external view returns (address);
    /// @dev The cap is fixed from the supply the year opened with, so minting inside the year
    ///      cannot raise its own ceiling and a series of purchases adds up to the same limit as one.
    function mintAllowance() external view returns (uint256);
    function mintYearCap() external view returns (uint256);
    /// @notice When the running year opened. The next mint after `mintYearStart + MINT_YEAR` rolls
    ///         the year over and recomputes the cap.
    function mintYearStart() external view returns (uint256);
    function mintedThisYear() external view returns (uint256);
    function owner() external view returns (address);
    /// @notice Price over the floor, in BASIS_POINTS: `1_100_000` is `1.1 x floor`.
    function priceMultiplier() external view returns (uint256);
    /// @dev Up, so that the buyer covers the fraction and the vault is never left short of the
    ///      floor weight by a rounding.
    function quote(uint256 _tokenAmount) external view returns (uint256);
    function renounceOwnership() external;
    /// @notice Where the inventory is pulled from, by allowance. Nothing is held here.
    function reserve() external view returns (address);
    /// @notice Refused below `1_000_000` — a sale under the floor would drop it.
    function setPriceMultiplier(uint256 _multiplier) external;
    function setReserve(address _reserve) external;
    function setTreasury(address _treasury) external;
    /// @notice Zero revokes: with no signer on file every purchase is refused.
    function setTrustedSigner(address _signer) external;
    function setVault(address _vault) external;
    function setVaultMarkupShare(uint256 _share) external;
    function token() external view returns (address);
    function totalMinted() external view returns (uint256);
    function totalSoldTokens() external view returns (uint256);
    function totalSoldUsdc() external view returns (uint256);
    function transferOwnership(address newOwner) external;
    function treasury() external view returns (address);
    function trustedSigner() external view returns (address);
    /// @notice USDC asked for `1e18` tokens.
    function unitPrice() external view returns (uint256);
    function usdc() external view returns (address);
    function vault() external view returns (address);
    /// @notice The share of the markup that goes to the vault instead of the treasury, in
    ///         BASIS_POINTS. The floor weight is not part of this split — it always goes to the
    ///         vault.
    function vaultMarkupShare() external view returns (uint256);
    function version() external view returns (uint256);
}
