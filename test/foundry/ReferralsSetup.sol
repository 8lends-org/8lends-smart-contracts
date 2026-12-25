// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "./Setup.sol";
import {IReferrals} from "../../contracts/interfaces/protocol/IReferrals.sol";

/// @dev Setup with a payer and a partner on the fixture's Referrals.
abstract contract ReferralsSetup is Setup {
    address public payer;
    address public partner;

    uint256 internal constant PARTNER_RATE = 10_000; // 1%

    function setUp() public virtual override {
        super.setUp();
        payer = makeAddr("payer");
        partner = makeAddr("partner");

        vm.prank(owner);
        referrals.setPayer(payer, true);

        vm.prank(manager);
        referrals.addPartner(partner, PARTNER_RATE);
    }

    /// @dev Soft cap 10 000 USDC, so one 10 000 investment lets it be funded.
    function _project() internal returns (uint256) {
        return _createProject(10_000e6, 100_000e6);
    }

    function _key(address _partner, uint256 _pid, address _referral)
        internal
        pure
        returns (IReferrals.AccrualKey memory)
    {
        return IReferrals.AccrualKey(_partner, _pid, _referral);
    }

    function _pair(address _partner, uint256 _pid) internal pure returns (IReferrals.PayoutKey memory) {
        return IReferrals.PayoutKey(_partner, _pid);
    }

    function _payOne(address _partner, uint256 _pid) internal {
        IReferrals.PayoutKey[] memory keys = new IReferrals.PayoutKey[](1);
        keys[0] = _pair(_partner, _pid);
        vm.prank(payer);
        referrals.payPartners(keys);
    }

    function _payable(address _partner, uint256 _pid) internal view returns (uint256 amount) {
        (amount,,) = referrals.partnerPayout(_pair(_partner, _pid));
    }

    function _accrued(address _partner, uint256 _pid, address _referral) internal view returns (uint256 amount) {
        (amount,) = referrals.partnerAccrual(_key(_partner, _pid, _referral));
    }
}
