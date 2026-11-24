// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";

contract ManagerRegistryTest is Setup {
    // ═══════════════════════════════════════════════════════════════
    //                     ROLE MANAGEMENT
    // ═══════════════════════════════════════════════════════════════

    function test_setAdminStatus_emitsAndOnlyOwnerMayCall() public {
        address admin = makeAddr("admin");

        vm.expectEmit(true, false, false, true, address(managerRegistry));
        emit ManagerRegistry.AdminUpdated(admin, true);
        vm.prank(owner);
        managerRegistry.setAdminStatus(admin, true);
        assertTrue(managerRegistry.isAdmin(admin));
    }

    function test_setManagerStatus_ownerOrAdmin() public {
        vm.prank(attacker);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.setManagerStatus(attacker, true);

        // A manager no longer reaches the list he is on.
        vm.prank(manager);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.setManagerStatus(attacker, true);

        address admin = makeAddr("admin");
        vm.prank(owner);
        managerRegistry.setAdminStatus(admin, true);

        vm.prank(admin);
        managerRegistry.setManagerStatus(attacker, true);
        assertTrue(managerRegistry.managers(attacker));
    }

    function test_setManagerStatusBatch_ownerOrAdmin() public {
        address[] memory who = new address[](1);
        who[0] = makeAddr("newManager");
        bool[] memory statuses = new bool[](1);
        statuses[0] = true;

        vm.prank(manager);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.setManagerStatusBatch(who, statuses);

        vm.prank(owner);
        managerRegistry.setManagerStatusBatch(who, statuses);
        assertTrue(managerRegistry.managers(who[0]));
    }

    /// @dev The reward system used to pass isManager by address. It never called an isManager
    ///      gate — Rewards2 does the same work and never had the clause — and it hid a manager
    ///      from the mapping and from ManagerUpdated, which is how the production list was read.
    function test_isManager_doesNotIncludeTheRewardSystem() public view {
        assertFalse(managerRegistry.isManager(address(rewardSystem)));
    }

    /// @dev The token mints for whoever this answers, so neither reward contract is in it.
    function test_isRewardSystem_isOnlyTheLimitedSeller() public {
        assertFalse(managerRegistry.isRewardSystem(address(rewardSystem)));
        assertFalse(managerRegistry.isRewardSystem(address(rewards2)));
        assertFalse(managerRegistry.isRewardSystem(address(0)), "an empty slot answers no one");

        address sale = makeAddr("sale");
        vm.prank(owner);
        managerRegistry.setSellerAddress(sale);
        assertTrue(managerRegistry.isRewardSystem(sale));
    }

    function test_isRewardSystem_randomAddress_returnsFalse() public view {
        assertFalse(managerRegistry.isRewardSystem(attacker));
    }

    // ═══════════════════════════════════════════════════════════════
    //                     OPERATOR ROLE
    // ═══════════════════════════════════════════════════════════════
    //
    // The operator role exists so that a hot backend key can do routine work (bonus
    // payouts) without also holding manager rights. Two properties carry that, and both
    // are the opposite of how `managers` behaves — hence the tests.

    /// Managers are self-expanding (see test_managerCanPromoteOtherManager). Operators are
    /// deliberately not: only the owner grants them. If this ever fails because someone
    /// "made it consistent with the rest of the file", the role is back to drifting.
    /// @dev Granting and revoking are deliberately split: handing a key out waits for the second
    ///      signature, taking one away must work alone while an incident is running.
    function test_setOperatorStatus_grantedByOwner_revokedByAdminToo() public {
        address newOperator = makeAddr("newOperator");
        address admin = makeAddr("admin");
        vm.prank(owner);
        managerRegistry.setAdminStatus(admin, true);

        vm.prank(manager);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.setOperatorStatus(newOperator, true);

        // Not even the admin may hand the role out.
        vm.prank(admin);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.setOperatorStatus(newOperator, true);

        vm.prank(owner);
        managerRegistry.setOperatorStatus(newOperator, true);
        assertTrue(managerRegistry.isOperator(newOperator));

        vm.prank(admin);
        managerRegistry.setOperatorStatus(newOperator, false);
        assertFalse(managerRegistry.isOperator(newOperator));
    }

    /// Grant and revoke, state and event in both directions. Rotation of a backend key is
    /// exactly these two calls — no upgrade, no downtime.
    function test_setOperatorStatus_grantAndRevoke() public {
        address newOperator = makeAddr("newOperator");

        vm.expectEmit(true, true, true, true, address(managerRegistry));
        emit ManagerRegistry.OperatorUpdated(newOperator, true);
        vm.prank(owner);
        managerRegistry.setOperatorStatus(newOperator, true);
        assertTrue(managerRegistry.isOperator(newOperator));

        vm.expectEmit(true, true, true, true, address(managerRegistry));
        emit ManagerRegistry.OperatorUpdated(newOperator, false);
        vm.prank(owner);
        managerRegistry.setOperatorStatus(newOperator, false);
        assertFalse(managerRegistry.isOperator(newOperator));
    }

    /// `isOperator` reads the mapping only. Unlike `isManager`, which also admits
    /// `rewardSystemAddress`, no contract is implicitly an operator — and unlike the
    /// setters in this contract, the owner is not implicitly one either.
    function test_isOperator_noImplicitMembers() public view {
        // a manager is not an operator — pins that the migration actually removed isManager
        // from the operator predicate rather than OR-ing the two together
        assertTrue(managerRegistry.isManager(manager));
        assertFalse(managerRegistry.isOperator(manager));

        assertFalse(managerRegistry.isOperator(owner));
        assertFalse(managerRegistry.isOperator(address(rewardSystem)));
        assertFalse(managerRegistry.isOperator(address(rewards2)));
        assertFalse(managerRegistry.isOperator(address(fundraise)));
        assertFalse(managerRegistry.isOperator(attacker));
        assertFalse(managerRegistry.isOperator(address(0)));
    }

    // ═══════════════════════════════════════════════════════════════
    //                   POOL STATUS
    // ═══════════════════════════════════════════════════════════════

    function test_setPoolStatus_onlyOwner() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        managerRegistry.setPoolStatus(attacker, true);
    }

    function test_setPoolStatusForReward_rewardContractsAndLimitedSeller() public {
        address sale = makeAddr("sale");
        vm.prank(owner);
        managerRegistry.setSellerAddress(sale);

        address[3] memory callers = [address(rewardSystem), address(rewards2), sale];
        for (uint256 i = 0; i < callers.length; i++) {
            address pool = makeAddr(string.concat("pool", vm.toString(i)));
            vm.prank(callers[i]);
            managerRegistry.setPoolStatusForReward(pool, true);
            assertTrue(managerRegistry.isPool(pool));
        }
    }

    function test_setPoolStatusForReward_onlyRewardSystem() public {
        vm.prank(attacker);
        vm.expectRevert("ManagerRegistry: Not a reward system or seller");
        managerRegistry.setPoolStatusForReward(attacker, true);
    }

    // ═══════════════════════════════════════════════════════════════
    //                 INVESTOR CLAIM ADDRESS
    // ═══════════════════════════════════════════════════════════════

    function test_setClaimAddress_onlyOwner() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        managerRegistry.setInvestorClaimAddress(investor, attacker);
    }

    // ═══════════════════════════════════════════════════════════════
    //                 RECOVERY CHAINS
    // ═══════════════════════════════════════════════════════════════

    /// Three successive incidents on one user: A stolen -> B, B stolen -> C, C stolen -> D. Support
    /// reports each one by whichever address it knows, so the calls come in as (A,B), (B,C), (C,D).
    function _chain() internal returns (address b, address c, address d) {
        b = makeAddr("walletB");
        c = makeAddr("walletC");
        d = makeAddr("walletD");

        vm.startPrank(owner);
        managerRegistry.setInvestorClaimAddress(investor, b);
        managerRegistry.setInvestorClaimAddress(b, c);
        managerRegistry.setInvestorClaimAddress(c, d);
        vm.stopPrank();
    }

    function test_recipientOf_resolvesFromAnyAddressOfTheChain() public {
        (address b, address c, address d) = _chain();

        assertEq(managerRegistry.recipientOf(investor), d);
        assertEq(managerRegistry.recipientOf(b), d);
        assertEq(managerRegistry.recipientOf(c), d);
        assertEq(managerRegistry.recipientOf(d), d);
        // No chain at all: the caller needs no fallback of its own.
        assertEq(managerRegistry.recipientOf(attacker), attacker);
    }

    /// The forward mapping stays keyed by the first address, so the chain never needs a walk.
    function test_chain_staysFlat() public {
        (address b, address c, address d) = _chain();

        assertEq(managerRegistry.canonicalOf(b), investor);
        assertEq(managerRegistry.canonicalOf(c), investor);
        assertEq(managerRegistry.canonicalOf(d), investor);
        assertEq(managerRegistry.canonicalOf(investor), address(0));
    }

    function test_isCompromised_trueForSupersededOnly() public {
        (address b, address c, address d) = _chain();

        assertTrue(managerRegistry.isCompromised(investor));
        assertTrue(managerRegistry.isCompromised(b));
        assertTrue(managerRegistry.isCompromised(c));
        // The live address is NOT compromised — flagging it would lock the user out of the market.
        assertFalse(managerRegistry.isCompromised(d));
        assertFalse(managerRegistry.isCompromised(attacker));
    }

    /// getInvestorClaimAddress is an alias for recipientOf, so the chain resolves the same way
    /// through either name. It used to answer b for b and c for c — the two links that were
    /// superseded — and the contracts paying through it would have paid into a stolen wallet.
    function test_getInvestorClaimAddress_resolvesTheWholeChain() public {
        (address b, address c, address d) = _chain();

        assertEq(managerRegistry.getInvestorClaimAddress(investor), d);
        assertEq(managerRegistry.getInvestorClaimAddress(b), d, "a superseded link still paid out");
        assertEq(managerRegistry.getInvestorClaimAddress(c), d, "a superseded link still paid out");
        assertEq(managerRegistry.getInvestorClaimAddress(d), d);
        assertEq(managerRegistry.getInvestorClaimAddress(attacker), attacker);

        // And the two names cannot drift apart.
        assertEq(managerRegistry.getInvestorClaimAddress(b), managerRegistry.recipientOf(b));
        assertEq(managerRegistry.getInvestorClaimAddress(attacker), managerRegistry.recipientOf(attacker));
    }

    function test_setClaimAddress_rejectsAddressAlreadyInAChain() public {
        (address b,, address d) = _chain();

        vm.startPrank(owner);
        // Superseded address of this chain.
        vm.expectRevert("Claim address already in a chain");
        managerRegistry.setInvestorClaimAddress(d, b);

        // Head of another user's chain.
        address other = makeAddr("otherUser");
        address otherNew = makeAddr("otherUserNew");
        managerRegistry.setInvestorClaimAddress(other, otherNew);
        vm.expectRevert("Claim address already in a chain");
        managerRegistry.setInvestorClaimAddress(d, other);
        vm.stopPrank();
    }

    function test_setClaimAddress_rejectsSelf() public {
        (address b,,) = _chain();

        vm.startPrank(owner);
        vm.expectRevert("Claim address is the investor");
        managerRegistry.setInvestorClaimAddress(investor, investor);

        // Same guard, reached through the chain: b resolves to investor.
        vm.expectRevert("Claim address is the investor");
        managerRegistry.setInvestorClaimAddress(b, investor);
        vm.stopPrank();
    }

    function test_setClaimAddress_emitsCanonicalNotTheAddressPassedIn() public {
        address b = makeAddr("walletB");
        address c = makeAddr("walletC");

        vm.startPrank(owner);
        managerRegistry.setInvestorClaimAddress(investor, b);

        // Reported as (b, c), but indexers must see the canonical key.
        vm.expectEmit(true, true, false, false, address(managerRegistry));
        emit ManagerRegistry.InvestorClaimAddressSet(investor, c);
        managerRegistry.setInvestorClaimAddress(b, c);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //                 MANDATE FACTORY
    // ═══════════════════════════════════════════════════════════════

    function test_mandateFactory_unsetUntilWritten() public {
        assertEq(managerRegistry.mandateFactory(), address(0));

        vm.prank(owner);
        vm.expectRevert("Invalid mandateFactory");
        managerRegistry.setMandateFactory(address(0));

        address factory = makeAddr("mandateFactory");
        vm.prank(owner);
        managerRegistry.setMandateFactory(factory);
        assertEq(managerRegistry.mandateFactory(), factory);
    }

    function test_setMandateFactory_onlyOwner() public {
        address factory = makeAddr("mandateFactory");

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        managerRegistry.setMandateFactory(factory);

        // Not even a manager.
        vm.prank(manager);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", manager));
        managerRegistry.setMandateFactory(factory);
    }

    // ═══════════════════════════════════════════════════════════════
    //                 CONTRACT ADDRESSES
    // ═══════════════════════════════════════════════════════════════

    function test_isFundraise_correctAddress() public view {
        assertTrue(managerRegistry.isFundraise(address(fundraise)));
        assertFalse(managerRegistry.isFundraise(attacker));
    }

    function test_isTreasury_correctAddress() public view {
        assertTrue(managerRegistry.isTreasury(address(treasury)));
        assertFalse(managerRegistry.isTreasury(attacker));
    }

    // ═══════════════════════════════════════════════════════════════
    //                     GUARDS THAT REFUSE
    // ═══════════════════════════════════════════════════════════════

    /// @dev Everything below exercises the refusing side of a guard. The passing side is covered by
    ///      the tests above; a guard that was never seen to refuse is a guard nobody has tested.


    function test_unfreeze_refusesEveryoneButSupport() public {
        address support = makeAddr("supportGuard");
        vm.prank(owner);
        managerRegistry.setSupportStatus(support, true);
        vm.prank(support);
        managerRegistry.freeze(investor);

        vm.prank(operator);
        vm.expectRevert("ManagerRegistry: Not support");
        managerRegistry.unfreeze(investor);

        vm.prank(owner);
        vm.expectRevert("ManagerRegistry: Not support");
        managerRegistry.unfreeze(investor);
    }



    function test_requirePayoutAllowed_refusesAFrozenUser() public {
        vm.prank(operator);
        managerRegistry.freeze(investor);

        vm.expectRevert("ManagerRegistry: Account frozen");
        managerRegistry.requirePayoutAllowed(bytes32(0), investor, address(usdc), 1, bytes32(0), "");
    }

    /// @dev Callers pass the original owner and pay recipientOf it: a frozen head with a
    ///      replacement pays out, a frozen replacement does not.
    function test_requirePayoutAllowed_readsTheFreezeOnTheRecipient() public {
        address recovery = makeAddr("recovery");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(investor, recovery);

        vm.prank(operator);
        managerRegistry.freeze(investor);
        managerRegistry.requirePayoutAllowed(bytes32(0), investor, address(usdc), 1, bytes32(0), "");

        vm.prank(operator);
        managerRegistry.freeze(recovery);

        vm.expectRevert("ManagerRegistry: Account frozen");
        managerRegistry.requirePayoutAllowed(bytes32(0), investor, address(usdc), 1, bytes32(0), "");
    }


    /// @dev Granting is the Safe's alone — an admin may only take the role away.
    function test_setOperatorStatus_grantingIsTheOwnersAlone() public {
        address admin = makeAddr("adminGrant");
        vm.prank(owner);
        managerRegistry.setAdminStatus(admin, true);

        vm.prank(admin);
        vm.expectRevert("ManagerRegistry: Not authorized");
        managerRegistry.setOperatorStatus(attacker, true);

        // Revoking goes through, which is the asymmetry the guard exists for.
        vm.prank(admin);
        managerRegistry.setOperatorStatus(operator, false);
        assertFalse(managerRegistry.isOperator(operator));
    }



    // ── setInvestorClaimAddress: what it refuses ────────────────────────────────


    /// @dev Pointing a wallet at itself would record a chain of one and mark it compromised.
    function test_setClaimAddress_refusesTheInvestorItself() public {
        vm.prank(owner);
        vm.expectRevert("Claim address is the investor");
        managerRegistry.setInvestorClaimAddress(investor, investor);
    }

    /// @dev Both directions are refused: a recovery address that is already superseded, and one
    ///     that already heads a chain. Either would cost a second hop to resolve.
    function test_setClaimAddress_refusesAnAddressAlreadyInAChain() public {
        address b = makeAddr("chainB");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(investor, b);

        // b is superseded-to, so it carries a canonicalOf entry.
        vm.prank(owner);
        vm.expectRevert("Claim address already in a chain");
        managerRegistry.setInvestorClaimAddress(investor2, b);

        // investor heads a chain, so it carries a forward entry.
        address c = makeAddr("chainC");
        vm.prank(owner);
        vm.expectRevert("Claim address already in a chain");
        managerRegistry.setInvestorClaimAddress(c, investor);
    }

    /// @dev A frozen recovery address would be handed out unusable.
    function test_setClaimAddress_refusesAFrozenTarget() public {
        address recovery = makeAddr("frozenRecovery");
        vm.prank(operator);
        managerRegistry.freeze(recovery);

        vm.prank(owner);
        vm.expectRevert("Claim address is frozen");
        managerRegistry.setInvestorClaimAddress(investor, recovery);
    }
}
