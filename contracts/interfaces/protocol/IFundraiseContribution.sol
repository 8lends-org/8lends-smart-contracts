// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

interface IFundraiseContribution {
    event PlatformFeeSplit(uint256 indexed projectId, uint256 toTreasury, uint256 toVault);
    event VaultContributionSet(uint256 rate);
    event VaultSet(address indexed vault);

    function MAX_VAULT_CONTRIBUTION_RATE() external view returns (uint256);
    function setVault(address _vault) external;
    function setVaultContributionRate(uint256 _rate) external;
    function vault() external view returns (address);
    function vaultContributionRate() external view returns (uint256);
}
