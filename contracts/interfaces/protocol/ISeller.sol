// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

interface ISeller {
    event Minted(uint256 amount, uint256 mintedThisYear);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event PriceMultiplierSet(uint256 multiplier);
    event ReserveSet(address indexed reserve);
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

    function BASIS_POINTS() external view returns (uint256);
    function MAX_ANNUAL_MINT_RATE() external view returns (uint256);
    function MINT_YEAR() external view returns (uint256);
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
    function mintAllowance() external view returns (uint256);
    function mintYearCap() external view returns (uint256);
    function mintYearStart() external view returns (uint256);
    function mintedThisYear() external view returns (uint256);
    function owner() external view returns (address);
    function priceMultiplier() external view returns (uint256);
    function quote(uint256 _tokenAmount) external view returns (uint256);
    function renounceOwnership() external;
    function reserve() external view returns (address);
    function setPriceMultiplier(uint256 _multiplier) external;
    function setReserve(address _reserve) external;
    function setTreasury(address _treasury) external;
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
    function unitPrice() external view returns (uint256);
    function usdc() external view returns (address);
    function vault() external view returns (address);
    function vaultMarkupShare() external view returns (uint256);
    function version() external view returns (uint256);
}
