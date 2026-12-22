// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

/// @notice Treasury's one outgoing path that needs no Safe: USDC into Referrals, which pays both
///         referral programmes from it, capped per calendar month in UTC. An admin or the owner
///         sets the cap, up to MAX_REFERRALS_LIMIT; a cap of 0 stops it.
interface ITreasuryReferrals {
    /// @param month Calendar month in UTC as year * 12 + month - 1: December 2026 is 24323.
    event ReferralsFunded(uint256 amount, uint256 month, uint256 sentInMonth);
    event ReferralsLimitSet(uint256 limit);
    event ReferralsSet(address referrals);

    /// @notice Operator only. Transfers USDC to Referrals; reverts above what is left of the cap
    ///         this month.
    function fundReferrals(uint256 _amount) external;

    /// @notice Left to send this calendar month.
    function referralsAvailable() external view returns (uint256);
    /// @notice The most the monthly cap can be set to, USDC with 6 decimals.
    function MAX_REFERRALS_LIMIT() external view returns (uint256);
    function referralsLimit() external view returns (uint256);
    function referrals() external view returns (address);

    function setReferralsLimit(uint256 _limit) external;
    function setReferrals(address _referrals) external;
}
