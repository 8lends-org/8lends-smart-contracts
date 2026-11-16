// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {Vault} from "../../../contracts/core/Vault.sol";
import {VaultHarness} from "../mocks/VaultHarness.sol";
import {SupplyReserve} from "../../../contracts/core/SupplyReserve.sol";
import {MockUSDC} from "../mocks/MockUSDC.sol";

/// @dev A token of its own, so the supply in these tests is only what they put there. The fixture
///      token carries ten million on the mock router, and a denominator nobody chose makes every
///      expected floor an artefact of the setup rather than of the formula.
contract VaultTest is Setup {
    VaultHarness public vault;
    SupplyReserve public reserve;
    Token public lnds;

    address public holder;
    address public holder2;
    address public custodian;

    uint256 public constant SHELVED = 2_000_000e18;
    uint256 public constant IN_WALLETS = 2_000e18;
    uint256 public constant BACKING = 42e6;

    /// @dev $42 over 2 000 tokens — $0.021 each.
    uint256 public constant FLOOR = 21_000;

    function setUp() public override {
        super.setUp();

        holder = makeAddr("holder");
        holder2 = makeAddr("holder2");
        custodian = makeAddr("custodian");

        vm.startPrank(owner);
        {
            lnds = new Token();
            lnds.setManagerRegistry(address(managerRegistry));

            reserve = new SupplyReserve(address(lnds));
            managerRegistry.setPoolStatus(address(reserve), true);

            VaultHarness impl = new VaultHarness();
            bytes memory initData = abi.encodeCall(Vault.initialize, (address(lnds), address(usdc)));
            vault = VaultHarness(address(new ERC1967Proxy(address(impl), initData)));

            vault.setReserveStatus(address(reserve), true);
            vault.setReserve(address(reserve));
            vault.setCustodian(custodian);

            lnds.mint(address(reserve), SHELVED);
            lnds.mint(holder, IN_WALLETS / 2);
            lnds.mint(holder2, IN_WALLETS / 2);
        }
        vm.stopPrank();

        _contribute(owner, BACKING);
    }

    function _contribute(address _from, uint256 _amount) internal {
        vm.prank(owner);
        usdc.mint(_from, _amount);

        vm.startPrank(_from);
        usdc.approve(address(vault), _amount);
        vault.contribute(_amount);
        vm.stopPrank();
    }

    function _sell(address _who, uint256 _amount) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(_who);
        vm.startPrank(_who);
        lnds.approve(address(vault), _amount);
        vault.sell(_amount, 0);
        vm.stopPrank();
        paid = usdc.balanceOf(_who) - before;
    }

    function _place(uint256 _amount) internal {
        vm.prank(owner);
        vault.placeFunds(_amount);
    }

    function _sendBack(address _from, uint256 _amount) internal {
        vm.prank(_from);
        usdc.transfer(address(vault), _amount);
    }

    /// @dev The identity the books rest on. Checked after anything that moves USDC.
    function _assertBooksBalance() internal view {
        assertEq(
            usdc.balanceOf(address(vault)) + vault.placedCost(),
            vault.backing() + vault.queuedLiabilities() + vault.excess(),
            "balance + placed == backing + promised + excess"
        );
    }

    // ── The formula ──

    function test_floorIsBackingOverWhatIsInWallets() public view {
        assertEq(vault.backing(), BACKING);
        assertEq(vault.denominator(), IN_WALLETS, "the shelved tokens are not in the denominator");
        assertEq(vault.floor(), FLOOR);
    }

    function test_shelvedTokensDoNotDiluteTheFloor() public {
        vm.prank(owner);
        lnds.mint(address(reserve), 10_000_000e18);

        assertEq(vault.denominator(), IN_WALLETS);
        assertEq(vault.floor(), FLOOR, "minting onto the reserve moves nothing");
    }

    function test_movingInventoryBetweenTwoListedReservesDoesNotMoveTheFloor() public {
        address spare = makeAddr("spare reserve");

        vm.startPrank(owner);
        managerRegistry.setPoolStatus(spare, true);
        vault.setReserveStatus(spare, true);
        reserve.setRecipient(spare);
        reserve.setAllowance(SHELVED);
        vm.stopPrank();

        uint256 floorBefore = vault.floor();

        vm.prank(spare);
        lnds.transferFrom(address(reserve), spare, SHELVED);

        assertEq(lnds.balanceOf(address(reserve)), 0);
        assertEq(lnds.balanceOf(spare), SHELVED);
        assertEq(vault.floor(), floorBefore, "the move is invisible to the floor");
    }

    // ── What is backing ──

    function test_contributeIsTheOneWayMoneyBecomesBacking() public {
        vm.prank(owner);
        usdc.mint(holder2, 21e6);

        vm.startPrank(holder2);
        usdc.approve(address(vault), 21e6);
        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.Contributed(holder2, 21e6);
        vault.contribute(21e6);
        vm.stopPrank();

        assertEq(vault.backing(), BACKING + 21e6);
        assertEq(vault.floor(), FLOOR + FLOOR / 2, "anybody's contribution is every holder's floor");
        _assertBooksBalance();
    }

    function test_aStrayTransferIsNotBacking() public {
        vm.prank(owner);
        usdc.mint(address(vault), 21e6);

        assertEq(vault.backing(), BACKING, "money the books do not know about does not count");
        assertEq(vault.floor(), FLOOR);
        assertEq(vault.excess(), 21e6);
        _assertBooksBalance();
    }

    function test_zeroContributionReverts() public {
        vm.expectRevert(Vault.ZeroAmount.selector);
        vault.contribute(0);
    }

    // ── Buyback ──

    function test_sellPaysTheFloorAndShelvesTheTokens() public {
        uint256 paid = _sell(holder, 400e18);

        assertEq(paid, 8.4e6, "400 tokens at $0.021");
        assertEq(lnds.balanceOf(holder), 600e18);
        assertEq(lnds.balanceOf(address(vault)), 0, "the vault never holds 8LNDS");
        assertEq(lnds.balanceOf(address(reserve)), SHELVED + 400e18);
        assertEq(usdc.balanceOf(address(vault)), BACKING - 8.4e6);
        assertEq(vault.backing(), BACKING - 8.4e6, "what went to the holder left the books too");
        _assertBooksBalance();
    }

    function test_roundingDownLeavesTheFloorAlone() public {
        // A price that does not divide evenly: the fraction stays in the vault rather than being
        // paid out, which is what keeps the second sale from pricing lower than the first.
        _contribute(owner, 1);

        uint256 floorBefore = vault.floor();
        uint256 odd = 333e18 + 7;
        uint256 paid = _sell(holder, odd);

        assertEq(paid, (odd * floorBefore) / 1e18);
        assertGe(vault.floor(), floorBefore);
    }

    function test_quoteSplitMatchesWhatIsPaid() public {
        (uint256 quoted, , ) = vault.quoteSplit(500e18);
        uint256 paid = _sell(holder, 500e18);
        assertEq(paid, quoted);
    }

    function test_theFloorIsReadOnEverySale() public {
        _sell(holder, 200e18);
        vm.warp(block.timestamp + 30 days);

        // A tenth of the backing left with a tenth of the tokens: the floor is where it was, and the
        // second seller is paid against the state the first one left, not against a cached number.
        assertEq(vault.floor(), FLOOR);
        uint256 paid = _sell(holder2, 200e18);
        assertEq(paid, 4.2e6);
    }

    function test_totalsAccumulate() public {
        _sell(holder, 200e18);
        _sell(holder2, 100e18);

        assertEq(vault.totalBoughtTokens(), 300e18);
        assertEq(vault.totalPaidUsdc(), 4.2e6 + 2.1e6, "$0.021 both times: the first sale did not move the floor");
    }

    // ── Who may sell ──

    function test_aReserveAddressIsRefused() public {
        vm.startPrank(address(reserve));
        lnds.approve(address(vault), 1_000e18);
        vm.expectRevert(Vault.NotAHolder.selector);
        vault.sell(1_000e18, 0);
        vm.stopPrank();
    }

    // ── Refusals ──

    function test_aBuybackBeyondTheOnChainBalanceReverts() public {
        // Only placement can make the vault short: with everything on chain, selling the whole
        // denominator costs the backing at most. Once sixty per cent is out
        // with the custodian, a sale the buffer cannot cover is refused rather than paid in part.
        _place((BACKING * 60) / 100);

        uint256 amount = 1_000e18;
        (uint256 price, , ) = vault.quoteSplit(amount);
        assertGt(price, usdc.balanceOf(address(vault)));

        vm.startPrank(holder);
        lnds.approve(address(vault), amount);
        vm.expectRevert(
            abi.encodeWithSelector(Vault.NotEnoughUsdc.selector, price, usdc.balanceOf(address(vault)))
        );
        vault.sell(amount, 0);
        vm.stopPrank();
    }

    function test_placedMoneyStillBacksTheFloor() public {
        _place(21e6);

        assertEq(usdc.balanceOf(address(vault)), BACKING - 21e6);
        assertEq(vault.placedCost(), 21e6);
        assertEq(vault.backing(), BACKING);
        assertEq(vault.floor(), FLOOR);
        _assertBooksBalance();
    }

    function test_whatTheQueueIsOwedIsNotBackingAnybodyElse() public {
        vault.writePromise(21e6);

        assertEq(vault.backing(), BACKING - 21e6);
        assertEq(vault.floor(), FLOOR / 2, "half the backing is spoken for");
        assertEq(vault.available(), BACKING - 21e6, "and it is not free to pay out either");
        assertEq(vault.placedCost(), 0, "a promise is not a placement");
        _assertBooksBalance();
    }

    function test_dustThatPricesToNothingReverts() public {
        vm.startPrank(holder);
        lnds.approve(address(vault), 1);
        vm.expectRevert(Vault.AmountTooSmall.selector);
        vault.sell(1, 0);
        vm.stopPrank();
    }

    function test_aSaleBelowTheCallersMinimumReverts() public {
        vm.startPrank(holder);
        lnds.approve(address(vault), 400e18);
        vm.expectRevert(abi.encodeWithSelector(Vault.BelowMinimum.selector, 8.4e6, 8.4e6 + 1));
        vault.sell(400e18, 8.4e6 + 1);
        vm.stopPrank();
    }

    function test_zeroReverts() public {
        vm.prank(holder);
        vm.expectRevert(Vault.ZeroAmount.selector);
        vault.sell(0, 0);
    }

    // ── The bucket ──
    // A fifth of the 2 000 tokens in wallets: 400 can leave at the floor before the discount.

    function test_theOverflowIsPaidAtTheDiscountInTheSameSale() public {
        (uint256 total, uint256 atFloor, uint256 atDiscount) = vault.quoteSplit(1_000e18);
        assertEq(atFloor, 8.4e6, "400 at $0.021");
        assertEq(atDiscount, 11.97e6, "600 at $0.01995");

        uint256 paid = _sell(holder, 1_000e18);

        assertEq(paid, total);
        assertEq(paid, 20.37e6);
        assertEq(vault.bucketAvailable(), 0);
        _assertBooksBalance();
    }

    function test_aSaleThatFitsIsPaidAtTheFloorThoughItShrinksTheBucket() public {
        assertEq(vault.bucketAvailable(), 400e18);

        (, , uint256 atDiscount) = vault.quoteSplit(400e18);
        assertEq(atDiscount, 0, "measured against the bucket the seller saw");
        assertEq(_sell(holder, 400e18), 8.4e6);
    }

    function test_aDiscountedSaleRaisesTheFloor() public {
        _sell(holder, 1_000e18);
        // $21.63 left over 1 000 tokens.
        assertEq(vault.floor(), 21_630);
    }

    function test_theBucketRefillsLinearlyInThirtyDays() public {
        _sell(holder, 400e18);
        uint256 capacity = vault.bucketCapacity();
        assertEq(capacity, 320e18, "a fifth of the 1 600 still in wallets");

        vm.warp(block.timestamp + 15 days);
        assertEq(vault.bucketAvailable(), capacity / 2);

        vm.warp(block.timestamp + 15 days);
        assertEq(vault.bucketAvailable(), capacity);
    }

    function test_aShrinkingFloatDoesNotMoveTheDayTheBucketIsFull() public {
        uint256 soldAt = block.timestamp;
        _sell(holder, 400e18);
        vm.warp(soldAt + 16 days);

        uint256 used = vault.bucketUsed();
        // A fifth of the float leaves the denominator without a sale.
        vm.prank(holder2);
        lnds.transfer(address(reserve), 320e18);
        assertEq(vault.bucketCapacity(), 256e18);
        assertEq(vault.bucketUsed(), used);
        assertApproxEqAbs(vault.bucketAvailable(), uint256(256e18) * 16 / 30, 1e3, "the same share, of less");

        vm.warp(soldAt + 30 days - 1);
        assertLt(vault.bucketAvailable(), 256e18);
        vm.warp(soldAt + 30 days);
        assertEq(vault.bucketAvailable(), 256e18);
    }

    function test_aGrowingFloatDoesNotMoveTheDayTheBucketIsFull() public {
        uint256 soldAt = block.timestamp;
        _sell(holder, 400e18);
        vm.warp(soldAt + 16 days);

        vm.prank(owner);
        lnds.mint(holder2, 320e18);
        assertEq(vault.bucketCapacity(), 384e18);
        assertApproxEqAbs(vault.bucketAvailable(), uint256(384e18) * 16 / 30, 1e3, "the same share, of more");

        vm.warp(soldAt + 30 days - 1);
        assertLt(vault.bucketAvailable(), 384e18);
        vm.warp(soldAt + 30 days);
        assertEq(vault.bucketAvailable(), 384e18);
    }

    function test_quoteSplitMatchesASaleAfterAPartialRefill() public {
        _sell(holder, 400e18);
        vm.warp(block.timestamp + 7 days);

        (uint256 total, uint256 atFloor, uint256 atDiscount) = vault.quoteSplit(500e18);
        assertGt(atFloor, 0);
        assertGt(atDiscount, 0);
        assertEq(_sell(holder2, 500e18), total);
        _assertBooksBalance();
    }

    function test_anEmptyBucketCapacityDoesNotRevert() public {
        // Four wei in wallets: a fifth of that rounds to nothing.
        vm.startPrank(holder);
        lnds.transfer(address(reserve), IN_WALLETS / 2 - 4);
        vm.stopPrank();
        vm.prank(holder2);
        lnds.transfer(address(reserve), IN_WALLETS / 2);
        assertEq(vault.bucketCapacity(), 0);

        uint256 floorBefore = vault.floor();
        uint256 paid = _sell(holder, 4);
        assertEq(paid, (4 * floorBefore * 95) / 100 / 1e18, "all of it past the bucket");
    }

    /// @dev Any order of sales, waits and float changes: every sale is paid what was quoted,
    ///      between 95% and 100% of the floor, the floor never falls, and thirty days after the
    ///      last sale the bucket is full.
    function testFuzz_theBucketHoldsItsPromises(uint256[3] memory _amounts, uint256[3] memory _waits, uint256 _minted)
        public
    {
        vm.prank(owner);
        lnds.mint(holder2, bound(_minted, 1, 4_000e18));

        uint256 lastSale = block.timestamp;
        for (uint256 i; i < 3; i++) {
            vm.warp(block.timestamp + bound(_waits[i], 0, 40 days));

            uint256 amount = bound(_amounts[i], 1e15, lnds.balanceOf(holder2) / 3 + 1e15);
            if (amount > lnds.balanceOf(holder2)) amount = lnds.balanceOf(holder2);

            uint256 floorBefore = vault.floor();
            (uint256 quoted, uint256 atFloor, uint256 atDiscount) = vault.quoteSplit(amount);
            uint256 room = vault.bucketAvailable();
            if (quoted == 0) continue;

            uint256 paid = _sell(holder2, amount);
            lastSale = block.timestamp;

            assertEq(paid, quoted);
            assertEq(paid, atFloor + atDiscount);
            assertLe(paid, (amount * floorBefore) / 1e18);
            assertGe(paid + 2, (amount * floorBefore * 95) / 100 / 1e18);
            if (amount <= room) assertEq(atDiscount, 0);
            assertGe(vault.floor(), floorBefore);
            assertLe(vault.bucketUsed(), 1e18);
            _assertBooksBalance();
        }

        vm.warp(lastSale + 30 days);
        assertEq(vault.bucketAvailable(), vault.bucketCapacity());
    }

    // ── Placement ──

    function test_placementIsLoggedAtCost() public {
        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.FundsPlaced(custodian, 10e6, 10e6);
        _place(10e6);

        assertEq(usdc.balanceOf(custodian), 10e6);
        assertEq(vault.placedCost(), 10e6);

        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.FundsPlaced(custodian, 5e6, 15e6);
        _place(5e6);
        _assertBooksBalance();
    }

    function test_theBufferIsFortyPerCentOfTheBacking() public {
        // Exactly sixty per cent may leave. One unit more and the on-chain part dips under forty —
        // forty per cent of the backing, not of what is left: the second placement is measured
        // against the whole, with the first one still counted.
        uint256 buffer = (BACKING * 40) / 100;
        _place(BACKING - buffer);
        assertEq(usdc.balanceOf(address(vault)), buffer);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Vault.BufferBreached.selector, buffer - 1, buffer));
        vault.placeFunds(1);
    }

    function test_nothingLeavesWhileTheQueueIsOwed() public {
        vault.writePromise(1);

        vm.prank(owner);
        vm.expectRevert(Vault.QueueNotEmpty.selector);
        vault.placeFunds(1e6);
    }

    function test_nothingLeavesWithoutACustodian() public {
        vm.startPrank(owner);
        Vault impl = new Vault();
        Vault fresh = Vault(
            address(new ERC1967Proxy(address(impl), abi.encodeCall(Vault.initialize, (address(lnds), address(usdc)))))
        );
        usdc.mint(owner, 10e6);
        usdc.approve(address(fresh), 10e6);
        fresh.contribute(10e6);

        vm.expectRevert(Vault.NoCustodian.selector);
        fresh.placeFunds(1e6);
        vm.stopPrank();
    }

    function test_strayMoneyIsSweptBeforeAnythingIsPlaced() public {
        // Money the books do not know about is not ours to place: it would leave without a trace
        // in `placedCost`, and the custodian would owe nothing for it.
        vm.prank(owner);
        usdc.mint(address(vault), 3e6);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Vault.ExcessOnBalance.selector, 3e6));
        vault.placeFunds(1e6);
    }

    function test_onlyTheOwnerPlaces() public {
        vm.prank(attacker);
        vm.expectRevert();
        vault.placeFunds(1e6);
    }

    function test_moneySentBackIsAReturnByItself() public {
        _place(20e6);
        uint256 floorBefore = vault.floor();

        // No function, no approval — the money comes back by a plain transfer, and whoever holds
        // it can send it: the courier here is not the custodian.
        address courier = makeAddr("courier");
        vm.prank(custodian);
        usdc.transfer(courier, 20e6);
        _sendBack(courier, 12e6);

        assertEq(vault.placedCost(), 8e6, "what came back is no longer out");
        assertEq(usdc.balanceOf(address(vault)), BACKING - 20e6 + 12e6);
        assertEq(vault.backing(), BACKING);
        assertEq(vault.floor(), floorBefore);
        assertEq(vault.excess(), 0);
        _assertBooksBalance();
    }

    function test_aReturnAboveCostBecomesExcess() public {
        _place(20e6);
        vm.prank(owner);
        usdc.mint(custodian, 1e6);

        _sendBack(custodian, 21e6);

        assertEq(vault.placedCost(), 0, "the debt is paid");
        assertEq(vault.excess(), 1e6, "and the overshoot is nobody's");
        assertEq(vault.backing(), BACKING, "certainly not the backing's");
        assertEq(vault.floor(), FLOOR);
        _assertBooksBalance();
    }

    function test_zeroPlacementReverts() public {
        vm.prank(owner);
        vm.expectRevert(Vault.ZeroAmount.selector);
        vault.placeFunds(0);
    }

    function test_theCustodianIsSetByTheOwnerWithAnEvent() public {
        address next = makeAddr("next custodian");

        vm.prank(attacker);
        vm.expectRevert();
        vault.setCustodian(next);

        vm.prank(owner);
        vm.expectRevert(Vault.ZeroAddress.selector);
        vault.setCustodian(address(0));

        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.CustodianSet(next);
        vm.prank(owner);
        vault.setCustodian(next);

        assertEq(vault.custodian(), next);
    }

    // ── Sweep and rescue ──

    function test_sweepTakesTheExcessAndOnlyThat() public {
        vm.prank(owner);
        usdc.mint(address(vault), 5e6);
        address treasury = makeAddr("treasury");

        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.Swept(treasury, 5e6);
        vm.prank(owner);
        vault.sweep(treasury);

        assertEq(usdc.balanceOf(treasury), 5e6);
        assertEq(usdc.balanceOf(address(vault)), BACKING, "the backing was not touched");
        assertEq(vault.floor(), FLOOR);
        assertEq(vault.excess(), 0);

        vm.prank(owner);
        vm.expectRevert(Vault.ZeroAmount.selector);
        vault.sweep(treasury);
    }

    function test_sweepCannotReachWhatIsOutOrPromised() public {
        _place(20e6);
        vault.writePromise(5e6);

        vm.prank(owner);
        vm.expectRevert(Vault.ZeroAmount.selector);
        vault.sweep(owner);
    }

    function test_onlyTheOwnerSweeps() public {
        vm.prank(owner);
        usdc.mint(address(vault), 5e6);

        vm.prank(attacker);
        vm.expectRevert();
        vault.sweep(attacker);

        vm.prank(owner);
        vm.expectRevert(Vault.ZeroAddress.selector);
        vault.sweep(address(0));
    }

    function test_rescueReturnsAForeignToken() public {
        MockUSDC stray = new MockUSDC();
        stray.mint(address(vault), 7e6);
        address back = makeAddr("sender who got it wrong");

        vm.expectEmit(true, true, false, true, address(vault));
        emit Vault.Rescued(address(stray), back, 7e6);
        vm.prank(owner);
        vault.rescue(address(stray), back, 7e6);

        assertEq(stray.balanceOf(back), 7e6);
    }

    function test_rescueRefusesUsdcAndTheToken() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(Vault.NotRescuable.selector, address(usdc)));
        vault.rescue(address(usdc), owner, 1);

        vm.expectRevert(abi.encodeWithSelector(Vault.NotRescuable.selector, address(lnds)));
        vault.rescue(address(lnds), owner, 1);
        vm.stopPrank();

        vm.prank(attacker);
        vm.expectRevert();
        vault.rescue(makeAddr("anything"), attacker, 1);
    }

    // ── The books ──

    function test_theBooksBalanceThroughEverything() public {
        _contribute(holder2, 8e6);
        _assertBooksBalance();
        _sell(holder, 300e18);
        _assertBooksBalance();
        _place(25e6);
        _assertBooksBalance();
        _sendBack(custodian, 4e6);
        _assertBooksBalance();
        vault.writePromise(2e6);
        _assertBooksBalance();
        vm.prank(owner);
        usdc.mint(address(vault), 30e6);
        _assertBooksBalance();
        _sell(holder2, 100e18);
        _assertBooksBalance();
    }

    // ── The reserve list ──

    function test_onlyTheOwnerEditsTheReserveList() public {
        vm.prank(attacker);
        vm.expectRevert();
        vault.setReserveStatus(attacker, true);
    }

    function test_theReserveListEmitsEveryChange() public {
        address spare = makeAddr("spare reserve");

        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.ReserveStatusSet(spare, true);
        vm.prank(owner);
        vault.setReserveStatus(spare, true);

        assertTrue(vault.isReserve(spare));
        assertEq(vault.reserves().length, 2);

        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.ReserveStatusSet(spare, false);
        vm.prank(owner);
        vault.setReserveStatus(spare, false);

        assertFalse(vault.isReserve(spare));
        assertEq(vault.reserves().length, 1);
        assertEq(vault.reserves()[0], address(reserve));
    }

    function test_theInventoryCannotBeDelisted() public {
        vm.prank(owner);
        vm.expectRevert(Vault.ReserveInUse.selector);
        vault.setReserveStatus(address(reserve), false);
    }

    function test_theInventoryMustBeOnTheList() public {
        vm.prank(owner);
        vm.expectRevert(Vault.NotAReserve.selector);
        vault.setReserve(makeAddr("not a reserve"));
    }
}
