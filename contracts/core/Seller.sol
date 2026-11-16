// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "../interfaces/protocol/IManagerRegistry.sol";
import "../interfaces/protocol/IToken.sol";
import "../interfaces/protocol/IVault.sol";
import "../interfaces/token/IERC3009.sol";

/**
 * @title Seller
 * @notice Sells 8LNDS out of the reserve at `multiplier × floor`, and mints against full backing
 *         when the reserve runs dry. One contract, because the two share an invariant: written
 *         twice it would be checked twice and agreed once.
 * @dev Two things never bend, whatever the parameters say.
 *
 *      1. Nothing is sold below the floor. The multiplier cannot be set under `1.0`.
 *      2. The floor weight of every token sold reaches the vault in the same transaction.
 *         Otherwise the sold token joins the denominator without adding backing, and the floor
 *         falls for everybody.
 *
 *      Only the markup is split, and the share of it that goes to the vault is a parameter.
 *
 *      Volume is not counted here and not capped here: the right to buy, the league and how much
 *      this address may take are all in the backend's signature. The reason is not that it is
 *      easier to write — it is that the rule will change. On a backend that costs a deploy; in
 *      the contract that holds the money it would cost an upgrade, a storage-layout review and
 *      another audit.
 *
 *      A purchase is paid by the buyer's EIP-3009 authorisation rather than an allowance, so there
 *      is no `approve` and no transaction from the buyer. That also settles replay: the
 *      authorisation's nonce is spent by USDC on first use and the backend's signature is bound to
 *      it, so neither signature outlives the other. A nonce of our own would repeat that work and
 *      impose an order on signatures the backend issues in parallel.
 *
 *      The right to mint comes from the `rewards2Address` slot of the registry.
 *      That slot also makes `setPoolStatusForReward` reachable, which is what lets a sale deliver
 *      a token to an ordinary wallet while `buyingEnabled` is false.
 */
contract Seller is Initializable, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20 for IERC20;

    /// @dev No version() at all means a deployment older than this field.
    uint256 public constant version = 1;

    uint256 public constant BASIS_POINTS = 1e6;

    /// @notice Prices are per one whole 8LNDS, `10 ** TOKEN_DECIMALS` units.
    uint256 public constant TOKEN_DECIMALS = 18;

    /// @notice The most that may be minted in any one year, as a share of the supply the year
    ///         opened with. In the contract, not in a policy.
    uint256 public constant MAX_ANNUAL_MINT_RATE = 100_000;

    uint256 public constant MINT_YEAR = 365 days;

    /// @dev EIP-712 with the smallest domain that still pins the deployment: no name or version,
    ///      because the backend signs these and nobody reads them in a wallet. The typehash is
    ///      what keeps this message apart from the ones the same key signs for Fundraise and
    ///      Market — `Buy(address buyer,uint256 saleId)` over there hashes to something else, so
    ///      a signature issued for one cannot be presented to the other.
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(uint256 chainId,address verifyingContract)");
    bytes32 private constant BUY_TYPEHASH = keccak256(
        "Buy(address buyer,uint256 tokenAmount,uint256 maxUsdcCost,bytes32 authorizationNonce,uint256 deadline)"
    );

    IManagerRegistry public managerRegistry;
    IToken public token;
    IERC20 public usdc;
    IVault public vault;

    /// @notice Where the inventory is pulled from, by allowance. Nothing is held here.
    address public reserve;

    address public treasury;

    address public trustedSigner;

    /// @notice Price over the floor, in basis points. `1_100_000` is `1.1 × floor`. Never below
    ///         `1.0`.
    uint256 public priceMultiplier;

    /// @notice The share of the markup that goes to the vault instead of the treasury, in basis
    ///         points. The floor weight is not part of this split — it always goes to the vault.
    uint256 public vaultMarkupShare;

    /// @dev A struct rather than six locals: the sale path reads the floor,
    ///      splits the money, moves it and logs it, and that is more live values than the stack
    ///      has room for.
    struct Sale {
        uint256 floorPrice;
        uint256 cost;
        uint256 toVault;
        uint256 toTreasury;
    }

    uint256 public totalSoldTokens;
    uint256 public totalSoldUsdc;
    uint256 public totalMinted;

    uint256 public mintYearStart;
    uint256 public mintYearCap;
    uint256 public mintedThisYear;

    event Sold(
        address indexed buyer,
        uint256 tokenAmount,
        uint256 usdcAmount,
        uint256 toVault,
        uint256 toTreasury,
        uint256 floor
    );
    event Minted(uint256 amount, uint256 mintedThisYear);
    event PriceMultiplierSet(uint256 multiplier);
    event VaultMarkupShareSet(uint256 share);
    event TreasurySet(address indexed treasury);
    event TrustedSignerSet(address indexed signer);
    event ReserveSet(address indexed reserve);
    event VaultSet(address indexed vault);

    error ZeroAddress();
    error ZeroAmount();
    error SignatureExpired();
    error NotTrustedSigner();
    error PriceAboveCap(uint256 price, uint256 cap);
    error MultiplierBelowFloor();
    error ShareAboveMax();
    error AccountFrozen();
    error AnnualMintCapReached(uint256 requested, uint256 left);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _managerRegistry,
        address _token,
        address _usdc,
        address _vault,
        address _reserve,
        address _treasury,
        address _trustedSigner,
        uint256 _priceMultiplier
    ) external initializer {
        if (
            _managerRegistry == address(0) || _token == address(0) || _usdc == address(0)
                || _vault == address(0) || _reserve == address(0) || _treasury == address(0)
                || _trustedSigner == address(0)
        ) revert ZeroAddress();
        if (_priceMultiplier < BASIS_POINTS) revert MultiplierBelowFloor();

        __Ownable_init(msg.sender);
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        managerRegistry = IManagerRegistry(_managerRegistry);
        token = IToken(_token);
        usdc = IERC20(_usdc);
        vault = IVault(_vault);
        reserve = _reserve;
        treasury = _treasury;
        trustedSigner = _trustedSigner;
        priceMultiplier = _priceMultiplier;

        emit PriceMultiplierSet(_priceMultiplier);
        emit TreasurySet(_treasury);
        emit TrustedSignerSet(_trustedSigner);
        emit ReserveSet(_reserve);
        emit VaultSet(_vault);
    }

    // ── Price ──

    /// @notice USDC asked for `1e18` tokens.
    function unitPrice() public view returns (uint256) {
        return Math.mulDiv(vault.floor(), priceMultiplier, BASIS_POINTS);
    }

    /// @notice Rounded up: the buyer pays the fraction, so the floor weight is always fully covered.
    function quote(uint256 _tokenAmount) public view returns (uint256) {
        return Math.mulDiv(_tokenAmount, unitPrice(), 10 ** TOKEN_DECIMALS, Math.Rounding.Ceil);
    }

    // ── Buying ──

    /**
     * @dev Ungated on purpose, as in the mandate escrow: the money can only move from `_buyer` to
     *      this contract, and the tokens only to `_buyer`, so whoever submits this picks the moment
     *      and pays the gas, and nothing else.
     * @param _buyer Who pays and who receives. The `from` of the authorisation and the `buyer` of
     *               the backend's signature are this one value, so the two cannot name different
     *               people.
     * @param _maxUsdcCost The most the buyer will pay — and exactly what the authorisation moves,
     *                     because EIP-3009 authorises an amount and not a range. The floor and the
     *                     multiplier are read at execution while both signatures were issued
     *                     earlier, so whatever the purchase did not cost goes back in this same
     *                     transaction.
     * @param _authNonce The authorisation's nonce, which is also what makes this purchase
     *                   single-use.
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
    ) external nonReentrant {
        _authorise(_buyer, _tokenAmount, _maxUsdcCost, _authNonce, _deadline, _sig);

        Sale memory sale = _priceSale(_tokenAmount, _maxUsdcCost);

        totalSoldTokens += _tokenAmount;
        totalSoldUsdc += sale.cost;

        IERC3009(address(usdc)).receiveWithAuthorization(
            _buyer, address(this), _maxUsdcCost, _validAfter, _validBefore, _authNonce, _authSig
        );

        // Through `contribute`, not a transfer: the vault keeps its backing on the books, and
        // USDC that lands on it outside that call does not count.
        usdc.approve(address(vault), sale.toVault);
        vault.contribute(sale.toVault);
        if (sale.toTreasury != 0) usdc.safeTransfer(treasury, sale.toTreasury);
        // The authorisation moved the cap, the purchase cost the price. None of the difference
        // stays here, so a sale that came out cheap is not a donation to the vault.
        if (sale.cost != _maxUsdcCost) usdc.safeTransfer(_buyer, _maxUsdcCost - sale.cost);

        _deliver(_buyer, _tokenAmount);

        emit Sold(_buyer, _tokenAmount, sale.cost, sale.toVault, sale.toTreasury, sale.floorPrice);
    }

    /// @dev Split off so the sale itself keeps a short stack.
    function _authorise(
        address _buyer,
        uint256 _tokenAmount,
        uint256 _maxUsdcCost,
        bytes32 _authNonce,
        uint256 _deadline,
        bytes calldata _sig
    ) private view {
        if (_tokenAmount == 0) revert ZeroAmount();
        if (block.timestamp > _deadline) revert SignatureExpired();
        if (managerRegistry.isFrozen(_buyer)) revert AccountFrozen();

        bytes32 structHash =
            keccak256(abi.encode(BUY_TYPEHASH, _buyer, _tokenAmount, _maxUsdcCost, _authNonce, _deadline));
        _verifySignature(MessageHashUtils.toTypedDataHash(_domainSeparator(), structHash), _sig);
    }

    function _priceSale(uint256 _tokenAmount, uint256 _maxUsdcCost) private view returns (Sale memory sale) {
        sale.floorPrice = vault.floor();

        // Up, both of them: the buyer covers the fractions, so the vault is never left short of
        // the floor weight by a rounding.
        uint256 floorPart = Math.mulDiv(_tokenAmount, sale.floorPrice, 10 ** TOKEN_DECIMALS, Math.Rounding.Ceil);
        sale.cost = quote(_tokenAmount);
        if (sale.cost > _maxUsdcCost) revert PriceAboveCap(sale.cost, _maxUsdcCost);

        sale.toVault = floorPart + Math.mulDiv(sale.cost - floorPart, vaultMarkupShare, BASIS_POINTS);
        sale.toTreasury = sale.cost - sale.toVault;
    }

    // ── Delivery and minting ──

    /// @dev The inventory is pulled from the reserve by allowance; what the reserve cannot cover is
    ///      minted onto it first, so there is one path out of the reserve and one path to the
    ///      buyer whichever way the tokens were found.
    function _deliver(address _buyer, uint256 _tokenAmount) private {
        address inventory = reserve;
        uint256 onHand = token.balanceOf(inventory);
        if (onHand < _tokenAmount) {
            _mint(inventory, _tokenAmount - onHand);
        }

        // While `buyingEnabled` is false the token only moves to an address the registry calls a
        // pool, so the buyer is marked for the length of this transfer and put back as found.
        bool wasPool = managerRegistry.isPool(_buyer);
        if (!wasPool) managerRegistry.setPoolStatusForReward(_buyer, true);
        IERC20(address(token)).safeTransferFrom(inventory, _buyer, _tokenAmount);
        if (!wasPool) managerRegistry.setPoolStatusForReward(_buyer, false);
    }

    /// @dev One call site, on purpose: the risk of selling and minting in one contract is that a
    ///      mistake in the sale path sits next to the right to print, and what answers it is that
    ///      the right is reachable from exactly one place, under a cap the chain enforces.
    function _mint(address _to, uint256 _amount) private {
        _rollMintYear();
        uint256 left = _mintLeft();
        if (_amount > left) revert AnnualMintCapReached(_amount, left);

        mintedThisYear += _amount;
        totalMinted += _amount;

        token.mintReward(_to, _amount);

        emit Minted(_amount, mintedThisYear);
    }

    /// @dev The cap is fixed from the supply the year opened with, so minting inside the year
    ///      cannot raise its own ceiling, and a series of calls adds up to the same limit as one.
    function _rollMintYear() private {
        if (block.timestamp >= mintYearStart + MINT_YEAR) {
            (mintYearCap, mintedThisYear) = _mintYear();
            mintYearStart = block.timestamp;
        }
    }

    /// @dev The year as a mint would find it now: a new one if the running one is over.
    function _mintYear() private view returns (uint256 cap, uint256 minted) {
        if (block.timestamp >= mintYearStart + MINT_YEAR) {
            return (Math.mulDiv(IERC20(address(token)).totalSupply(), MAX_ANNUAL_MINT_RATE, BASIS_POINTS), 0);
        }
        return (mintYearCap, mintedThisYear);
    }

    function _mintLeft() private view returns (uint256) {
        (uint256 cap, uint256 minted) = _mintYear();
        return cap > minted ? cap - minted : 0;
    }

    function mintAllowance() external view returns (uint256) {
        return _mintLeft();
    }

    // ── Parameters ──

    /// @notice Below `1_000_000` the sale would drop the floor, so it is refused.
    function setPriceMultiplier(uint256 _multiplier) external onlyOwner {
        if (_multiplier < BASIS_POINTS) revert MultiplierBelowFloor();
        priceMultiplier = _multiplier;
        emit PriceMultiplierSet(_multiplier);
    }

    /// @notice Applies to the markup only — the floor weight is not on the table.
    function setVaultMarkupShare(uint256 _share) external onlyOwner {
        if (_share > BASIS_POINTS) revert ShareAboveMax();
        vaultMarkupShare = _share;
        emit VaultMarkupShareSet(_share);
    }

    function setTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert ZeroAddress();
        treasury = _treasury;
        emit TreasurySet(_treasury);
    }

    /// @notice Zero revokes: with no signer on file every purchase is
    ///         refused, since a recovered address is never zero.
    function setTrustedSigner(address _signer) external onlyOwner {
        trustedSigner = _signer;
        emit TrustedSignerSet(_signer);
    }

    function setReserve(address _reserve) external onlyOwner {
        if (_reserve == address(0)) revert ZeroAddress();
        reserve = _reserve;
        emit ReserveSet(_reserve);
    }

    function setVault(address _vault) external onlyOwner {
        if (_vault == address(0)) revert ZeroAddress();
        vault = IVault(_vault);
        emit VaultSet(_vault);
    }

    // ── Internals ──

    /// @dev Built per call rather than cached: a cold SLOAD costs more than hashing three words.
    function _domainSeparator() private view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, block.chainid, address(this)));
    }

    /// @dev ECDSA.recover carries the length, malleability and zero-address checks, so the only
    ///      thing left to say here is whose signature it has to be.
    function _verifySignature(bytes32 _digest, bytes calldata _sig) private view {
        if (ECDSA.recover(_digest, _sig) != trustedSigner) revert NotTrustedSigner();
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
