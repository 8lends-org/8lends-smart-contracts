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
 * @notice Sells 8LNDS out of the reserve at `multiplier × floor`, and mints when the reserve runs dry.
 * @dev Nothing is sold below the floor, and the floor weight of every token sold reaches the vault
 *      in the same transaction; only the markup is split. Volume limits live in the backend's
 *      signature. Payment is an EIP-3009 authorisation, whose nonce makes a purchase single-use.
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

    /// @notice The most the team wallets may buy at the floor, all of them together.
    uint256 public constant TEAM_CAP = 12_000_000e18;

    /// @notice The most the team wallets may buy at the floor within one `TEAM_PERIOD`. What is
    ///         left unbought does not carry over.
    uint256 public constant TEAM_PERIOD_CAP = 500_000e18;

    uint256 public constant TEAM_PERIOD = 30 days;

    /// @dev EIP-712 with the smallest domain that still pins the deployment: no name or version,
    ///      because the backend signs these and nobody reads them in a wallet. The typehash is
    ///      what keeps this message apart from the ones the same key signs for Fundraise and
    ///      Market — `Buy(address buyer,uint256 saleId)` over there hashes to something else, so
    ///      a signature issued for one cannot be presented to the other.
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(uint256 chainId,address verifyingContract)");
    bytes32 private constant BUY_TYPEHASH = keccak256(
        "Buy(address buyer,uint256 usdcAmount,uint256 minTokenAmount,bytes32 authorizationNonce,uint256 deadline)"
    );

    IManagerRegistry public managerRegistry;
    IToken public token;
    IERC20 public usdc;
    IVault public vault;

    /// @notice Where the inventory is pulled from, by allowance. Nothing is held here.
    address public reserve;

    /// @notice Receives the markup the vault does not keep. Meant to be `TreasurySales`, so this
    ///         money is not mixed with the platform fees.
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
        uint256 tokenAmount;
        uint256 toVault;
        uint256 toTreasury;
    }

    uint256 public totalSoldTokens;
    uint256 public totalSoldUsdc;
    uint256 public totalMinted;

    uint256 public mintYearStart;
    uint256 public mintYearCap;
    uint256 public mintedThisYear;

    mapping(address => bool) public isTeamWallet;

    /// @dev `block.timestamp / TEAM_PERIOD` at the last team purchase.
    uint256 public teamPeriod;
    uint256 public teamBoughtInPeriod;
    uint256 public teamBoughtTotal;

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
    event Migrated(address indexed owner, address indexed to, uint256 amount);
    event TeamWalletSet(address indexed wallet, bool status);
    event TeamBought(address indexed buyer, uint256 tokenAmount, uint256 usdcAmount, uint256 floor);

    error ZeroAddress();
    error ZeroAmount();
    error SignatureExpired();
    error NotTrustedSigner();
    error NoFloor();
    error TooFewTokens(uint256 tokenAmount, uint256 minTokenAmount);
    error MultiplierBelowFloor();
    error ShareAboveMax();
    error AccountFrozen();
    error AccountLost();
    error AccountCompromised();
    error NotCompromised();
    error AnnualMintCapReached(uint256 requested, uint256 left);
    error NotTeamWallet();
    error TeamCapReached(uint256 requested, uint256 left);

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
        mintYearStart = block.timestamp;
        mintYearCap = _yearCap();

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

    /// @notice Tokens `_usdcAmount` buys now. Rounded down: the fraction stays with the vault and
    ///         the treasury, so the floor weight is always fully covered.
    function quote(uint256 _usdcAmount) public view returns (uint256) {
        uint256 price = unitPrice();
        if (price == 0) revert NoFloor();
        return Math.mulDiv(_usdcAmount, 10 ** TOKEN_DECIMALS, price);
    }

    // ── Buying ──

    /**
     * @dev Ungated on purpose, as in the mandate escrow: the money can only move from `_buyer` to
     *      this contract, and the tokens only to `_buyer`, so whoever submits this picks the moment
     *      and pays the gas, and nothing else.
     * @param _buyer Who pays and who receives. The `from` of the authorisation and the `buyer` of
     *               the backend's signature are this one value, so the two cannot name different
     *               people.
     * @param _usdcAmount What the buyer pays — exactly what the authorisation moves, all of it.
     * @param _minTokenAmount The least the buyer will accept. The floor and the multiplier are read
     *                        at execution while both signatures were issued earlier, so without
     *                        this a purchase sent before a price change lands buys whatever the
     *                        new price gives.
     * @param _authNonce The authorisation's nonce, which is also what makes this purchase
     *                   single-use.
     */
    function buy(
        address _buyer,
        uint256 _usdcAmount,
        uint256 _minTokenAmount,
        uint256 _deadline,
        bytes calldata _sig,
        uint256 _validAfter,
        uint256 _validBefore,
        bytes32 _authNonce,
        bytes calldata _authSig
    ) external nonReentrant {
        _authorise(_buyer, _usdcAmount, _minTokenAmount, _authNonce, _deadline, _sig);

        Sale memory sale = _priceSale(_usdcAmount, _minTokenAmount);

        totalSoldTokens += sale.tokenAmount;
        totalSoldUsdc += _usdcAmount;

        IERC3009(address(usdc)).receiveWithAuthorization(
            _buyer, address(this), _usdcAmount, _validAfter, _validBefore, _authNonce, _authSig
        );

        // Through `contribute`, not a transfer: the vault keeps its backing on the books, and
        // USDC that lands on it outside that call does not count.
        usdc.approve(address(vault), sale.toVault);
        vault.contribute(sale.toVault);
        if (sale.toTreasury != 0) usdc.safeTransfer(treasury, sale.toTreasury);

        _deliver(_buyer, sale.tokenAmount);

        emit Sold(_buyer, sale.tokenAmount, _usdcAmount, sale.toVault, sale.toTreasury, sale.floorPrice);
    }

    /// @dev Split off so the sale itself keeps a short stack.
    function _authorise(
        address _buyer,
        uint256 _usdcAmount,
        uint256 _minTokenAmount,
        bytes32 _authNonce,
        uint256 _deadline,
        bytes calldata _sig
    ) private view {
        if (_usdcAmount == 0) revert ZeroAmount();
        if (block.timestamp > _deadline) revert SignatureExpired();
        if (managerRegistry.isFrozen(_buyer)) revert AccountFrozen();
        if (managerRegistry.isCompromised(_buyer)) revert AccountCompromised();
        if (vault.isLost(_buyer)) revert AccountLost();

        bytes32 structHash =
            keccak256(abi.encode(BUY_TYPEHASH, _buyer, _usdcAmount, _minTokenAmount, _authNonce, _deadline));
        _verifySignature(MessageHashUtils.toTypedDataHash(_domainSeparator(), structHash), _sig);
    }

    function _priceSale(uint256 _usdcAmount, uint256 _minTokenAmount) private view returns (Sale memory sale) {
        sale.floorPrice = vault.floor();
        sale.tokenAmount = quote(_usdcAmount);
        if (sale.tokenAmount < _minTokenAmount) revert TooFewTokens(sale.tokenAmount, _minTokenAmount);

        // Up, so the vault is never left short of the floor weight by a rounding. Never more than
        // the payment: the tokens were counted at a price no lower than the floor.
        uint256 floorPart = Math.mulDiv(sale.tokenAmount, sale.floorPrice, 10 ** TOKEN_DECIMALS, Math.Rounding.Ceil);
        sale.toVault = floorPart + Math.mulDiv(_usdcAmount - floorPart, vaultMarkupShare, BASIS_POINTS);
        sale.toTreasury = _usdcAmount - sale.toVault;
    }

    // ── Team purchases ──

    /**
     * @notice A team wallet buys at `1.0 × floor`, with no backend signature: the caps below are
     *         the limit. The whole payment goes to the vault, so the floor does not fall.
     * @dev Paid by allowance rather than EIP-3009, so a multisig can buy too.
     */
    function teamBuy(uint256 _usdcAmount, uint256 _minTokenAmount) external nonReentrant {
        if (!isTeamWallet[msg.sender]) revert NotTeamWallet();
        if (managerRegistry.isFrozen(msg.sender)) revert AccountFrozen();
        if (managerRegistry.isCompromised(msg.sender)) revert AccountCompromised();

        uint256 floorPrice = vault.floor();
        // Down, so the payment always covers the floor weight of what is delivered.
        uint256 tokenAmount = Math.mulDiv(_usdcAmount, 10 ** TOKEN_DECIMALS, floorPrice);
        if (tokenAmount < _minTokenAmount) revert TooFewTokens(tokenAmount, _minTokenAmount);

        (uint256 left,) = teamAllowance();
        if (tokenAmount > left) revert TeamCapReached(tokenAmount, left);

        uint256 period = block.timestamp / TEAM_PERIOD;
        if (period != teamPeriod) {
            teamPeriod = period;
            teamBoughtInPeriod = tokenAmount;
        } else {
            teamBoughtInPeriod += tokenAmount;
        }
        teamBoughtTotal += tokenAmount;

        usdc.safeTransferFrom(msg.sender, address(this), _usdcAmount);
        usdc.approve(address(vault), _usdcAmount);
        vault.contribute(_usdcAmount);

        _deliver(msg.sender, tokenAmount);

        emit TeamBought(msg.sender, tokenAmount, _usdcAmount, floorPrice);
    }

    /// @notice What the team wallets may still buy at the floor: in the current period, and in all.
    ///         The first is never above the second.
    function teamAllowance() public view returns (uint256 thisPeriod, uint256 total) {
        total = TEAM_CAP - teamBoughtTotal;
        uint256 used = block.timestamp / TEAM_PERIOD == teamPeriod ? teamBoughtInPeriod : 0;
        thisPeriod = Math.min(TEAM_PERIOD_CAP - used, total);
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

        _sendAsPool(inventory, _buyer, _tokenAmount);
    }

    /// @dev While `buyingEnabled` is false the token only moves to an address the registry calls a
    ///      pool, so the receiver is marked for the length of this transfer and put back as found.
    function _sendAsPool(address _from, address _to, uint256 _amount) private {
        bool wasPool = managerRegistry.isPool(_to);
        if (!wasPool) managerRegistry.setPoolStatusForReward(_to, true);
        IERC20(address(token)).safeTransferFrom(_from, _to, _amount);
        if (!wasPool) managerRegistry.setPoolStatusForReward(_to, false);
    }

    // ── Migration ──

    /// @notice Moves a replaced wallet's 8LNDS to the address support named for it, as far as the
    ///         old wallet approved this contract. Anyone may call; the tokens go nowhere else.
    function migrate(address _owner) external nonReentrant {
        if (!managerRegistry.isCompromised(_owner)) revert NotCompromised();
        address to = managerRegistry.recipientOf(_owner);
        if (managerRegistry.isFrozen(to)) revert AccountFrozen();

        IERC20 lnds = IERC20(address(token));
        uint256 amount = Math.min(lnds.balanceOf(_owner), lnds.allowance(_owner, address(this)));
        if (amount == 0) revert ZeroAmount();

        _sendAsPool(_owner, to, amount);

        emit Migrated(_owner, to, amount);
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
            // On the grid of years since initialisation, however many passed without a mint.
            mintYearStart += ((block.timestamp - mintYearStart) / MINT_YEAR) * MINT_YEAR;
        }
    }

    /// @dev The year as a mint would find it now: a new one if the running one is over.
    function _mintYear() private view returns (uint256 cap, uint256 minted) {
        if (block.timestamp >= mintYearStart + MINT_YEAR) {
            return (_yearCap(), 0);
        }
        return (mintYearCap, mintedThisYear);
    }

    function _yearCap() private view returns (uint256) {
        return Math.mulDiv(IERC20(address(token)).totalSupply(), MAX_ANNUAL_MINT_RATE, BASIS_POINTS);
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

    function setTeamWallet(address _wallet, bool _status) external onlyOwner {
        isTeamWallet[_wallet] = _status;
        emit TeamWalletSet(_wallet, _status);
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
