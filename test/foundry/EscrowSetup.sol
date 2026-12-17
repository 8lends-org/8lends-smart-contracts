// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "./Setup.sol";
import {AmlEscrow} from "../../contracts/escrow/AmlEscrow.sol";
import {EscrowFactory} from "../../contracts/escrow/EscrowFactory.sol";

/// @dev Setup plus an escrow factory wired in as Fundraise's AML gateway, the backend as operator.
abstract contract EscrowSetup is Setup {
    AmlEscrow public escrowImpl;
    EscrowFactory public escrowFactory;

    function setUp() public virtual override {
        super.setUp();

        escrowImpl = new AmlEscrow();
        EscrowFactory factoryImpl = new EscrowFactory();
        bytes memory initData = abi.encodeCall(
            EscrowFactory.initialize,
            (address(escrowImpl), address(fundraise), address(usdc), address(managerRegistry))
        );
        escrowFactory = EscrowFactory(address(new ERC1967Proxy(address(factoryImpl), initData)));

        vm.startPrank(owner);
        managerRegistry.setOperatorStatus(backend, true);
        fundraise.setAmlGateway(address(escrowFactory));
        vm.stopPrank();
    }

    function _createEscrow(address _user) internal returns (AmlEscrow esc) {
        vm.prank(_user);
        esc = AmlEscrow(escrowFactory.createEscrow(_user));
    }

    /// @dev Places the request only; the backend still has to approve it.
    function _escrowInvest(AmlEscrow esc, address _user, uint256 _pid, uint256 _amount, address _inviter)
        internal
        returns (uint256 reqId)
    {
        vm.prank(owner);
        usdc.mint(_user, _amount);
        vm.prank(_user);
        usdc.approve(address(esc), _amount);
        reqId = esc.getRequestCount();
        vm.prank(_user);
        esc.invest(_pid, _amount, _inviter);
    }

    function _escrowInvestAndApprove(AmlEscrow esc, address _user, uint256 _pid, uint256 _amount, address _inviter)
        internal
    {
        uint256 reqId = _escrowInvest(esc, _user, _pid, _amount, _inviter);
        vm.prank(backend);
        escrowFactory.approveInvest(_user, reqId);
    }

    /// @dev The one way an investment counts toward the KYC-less cap. Reuses the user's escrow.
    function _kycLessInvest(address _user, uint256 _pid, uint256 _amount) internal {
        address existing = escrowFactory.getEscrowAddress(_user);
        AmlEscrow esc = existing.code.length == 0 ? _createEscrow(_user) : AmlEscrow(existing);
        _escrowInvestAndApprove(esc, _user, _pid, _amount, inviter);
    }
}
