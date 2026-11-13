// SPDX-License-Identifier: MIT

pragma solidity ^0.8.23;

/**
 * @title IFundraiseContribution
 * @notice The vault contribution in `Fundraise`: a share of the platform fee is routed to the
 *         vault in the same transaction that collects it.
 * @dev Once a buyback stops raising the floor by itself, this is the only thing that does — growth
 *      that does not depend on anyone buying. The base is fees collected at funding and nothing
 *      else: the secondary market keeps its own cut inside `Market` and pays it out by an
 *      owner-only withdrawal, which cannot be split off in the transaction that earned it.
 *
 *      Kept apart from `IFundraise` on purpose. That one describes the fundraising contract as it
 *      stands and is imported by other contracts; this is the tokenomics surface, and merging the
 *      two would make a call to either indistinguishable at the call site.
 */
interface IFundraiseContribution {
    // ── Events ──

    /// @notice Where one project's platform fee went. Emitted at every funding, right after
    ///         `ProjectFunded`, zero share included; the two parts add up to its `platformFee`.
    event PlatformFeeSplit(uint256 indexed projectId, uint256 toTreasury, uint256 toVault);
    event VaultContributionSet(uint256 rate);
    event VaultSet(address indexed vault);

    // ── Functions ──

    /// @notice On `Fundraise`'s own `BASIS_POINTS` scale of `1e6`.
    /// @dev The vault is a one-way valve: what reaches it raises the floor for every holder and
    ///      cannot be brought back to the treasury, so a slipped decimal on a scale of a million —
    ///      `9_000` typed as `90_000` — gives money away for good. A constant rather than a bound
    ///      the owner can move, for the same reason the annual mint cap is one.
    function MAX_VAULT_CONTRIBUTION_RATE() external view returns (uint256);
    function setVault(address _vault) external;
    function setVaultContributionRate(uint256 _rate) external;
    function vault() external view returns (address);
    /// @notice The share of the platform fee that goes to the vault, in BASIS_POINTS.
    function vaultContributionRate() external view returns (uint256);
}
