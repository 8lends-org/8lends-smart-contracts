// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "./Setup.sol";

/// @dev Fundraise feeds Referrals, while RewardSystem keeps paying the vesting and referral USDC it
///      holds. Its tests replay every investment and pool transfer into it under Fundraise's
///      address, with the calls Fundraise made to it.
abstract contract RewardSystemLegacySetup is Setup {
    function _investAs(address _investor, uint256 _pid, uint256 _amount, address _inviter)
        internal
        virtual
        override
    {
        super._investAs(_investor, _pid, _amount, _inviter);
        vm.prank(address(fundraise));
        rewardSystem.recordInvestment(_investor, _amount, _inviter, _pid, address(usdc));
    }

    function _fundProject(uint256 _pid) internal virtual override {
        super._fundProject(_pid);
        (,, uint256 totalInvested,,,,,) = fundraise.projects(_pid);
        vm.prank(address(fundraise));
        rewardSystem.activateProjectRewards(_pid, totalInvested, 0);
    }
}
