// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {Vault} from "../../../contracts/core/Vault.sol";
import {SupplyReserve} from "../../../contracts/core/SupplyReserve.sol";
import {MockUSDC} from "../mocks/MockUSDC.sol";

/// @dev A token of its own, so the supply in these tests is only what they put there. The fixture
///      token carries ten million on the mock router, and a denominator nobody chose makes every
///      expected floor an artefact of the setup rather than of the formula.
contract VaultTest is Setup {
    Vault public vault;
    SupplyReserve public reserve;
    Token public lnds;

    address public holder;
    address public holder2;
    address public custodian;
    address public lostWallet;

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

            Vault impl = new Vault();
            bytes memory initData = abi.encodeCall(Vault.initialize, (address(lnds), address(usdc), address(managerRegistry), address(fundraise)));
            vault = Vault(address(new ERC1967Proxy(address(impl), initData)));

            vault.setReserveStatus(address(reserve), true);
            vault.setReserve(address(reserve));
            vault.setCustodian(custodian);

            lnds.mint(address(reserve), SHELVED);
            lnds.mint(holder, IN_WALLETS / 2);
            lnds.mint(holder2, IN_WALLETS / 2);

            // The supply carries `LOST_TOKENS`, or the constant would empty the denominator.
            lostWallet = makeAddr("lost wallet");
            lnds.mint(lostWallet, vault.LOST_TOKENS());
            address[] memory wallets = new address[](1);
            wallets[0] = lostWallet;
            vault.markLost(wallets);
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

    /// @dev Sixty per cent out, then 1 000 tokens priced at $20.37 against $16.80 on chain: the
    ///      holder is paid what is there and the remaining $3.57 becomes ticket 0.
    function _queueOne() internal returns (uint256 paid) {
        _place((BACKING * 60) / 100);
        paid = _sell(holder, 1_000e18);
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
        uint256 leaves = _dayItLeaves();
        _sell(holder, 200e18);
        vm.warp(leaves);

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

    function test_placedMoneyStillBacksTheFloor() public {
        _place(21e6);

        assertEq(usdc.balanceOf(address(vault)), BACKING - 21e6);
        assertEq(vault.placedCost(), 21e6);
        assertEq(vault.backing(), BACKING);
        assertEq(vault.floor(), FLOOR);
        _assertBooksBalance();
    }

    function test_whatTheQueueIsOwedIsNotBackingAnybodyElse() public {
        _queueOne();

        assertEq(vault.backing(), BACKING - 20.37e6, "the whole sale left the backing");
        assertEq(vault.queuedLiabilities(), 3.57e6);
        assertEq(vault.available(), 0, "what is on chain is spoken for");
        assertEq(vault.placedCost(), (BACKING * 60) / 100, "a promise is not a placement");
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

    // ── The window ──
    // A fifth of the 2 000 tokens in wallets: 400 can leave at the floor within one window.

    /// @dev The first second of the day `_days` after today.
    function _dayStart(uint256 _days) internal view returns (uint256) {
        return (block.timestamp / 1 days + _days) * 1 days;
    }

    /// @dev The first second of the day on which a sale made now has left the window.
    function _dayItLeaves() internal view returns (uint256) {
        return _dayStart(vault.WINDOW_DAYS());
    }

    /// @dev What a sale of `_amount` made now adds to the window, rounded up as the vault does.
    function _shareOf(uint256 _amount) internal view returns (uint256) {
        uint256 capacity = vault.windowCapacity();
        return (_amount * 1e18 + capacity - 1) / capacity;
    }

    function test_theOverflowIsPaidAtTheDiscountInTheSameSale() public {
        (uint256 total, uint256 atFloor, uint256 atDiscount) = vault.quoteSplit(1_000e18);
        assertEq(atFloor, 8.4e6, "400 at $0.021");
        assertEq(atDiscount, 11.97e6, "600 at $0.01995");

        uint256 paid = _sell(holder, 1_000e18);

        assertEq(paid, total);
        assertEq(paid, 20.37e6);
        assertEq(vault.windowAvailable(), 0);
        _assertBooksBalance();
    }

    function test_aSaleThatFitsIsPaidAtTheFloorThoughItShrinksTheWindow() public {
        assertEq(vault.windowAvailable(), 400e18);

        (, , uint256 atDiscount) = vault.quoteSplit(400e18);
        assertEq(atDiscount, 0, "measured against the window the seller saw");
        assertEq(_sell(holder, 400e18), 8.4e6);
    }

    function test_aDiscountedSaleRaisesTheFloor() public {
        _sell(holder, 1_000e18);
        // $21.63 left over 1 000 tokens.
        assertEq(vault.floor(), 21_630);
    }

    function test_theDiscountedPartStaysInTheWindowAsLong() public {
        uint256 leaves = _dayItLeaves();
        _sell(holder, 1_000e18);
        // Every token presented counts: 1 000 against a window of 400.
        assertEq(vault.windowUsed(), 2.5e18);

        vm.warp(block.timestamp + 15 days);
        assertEq(vault.windowAvailable(), 0, "nothing comes back before the sale leaves");

        vm.warp(leaves);
        assertEq(vault.windowAvailable(), vault.windowCapacity(), "but no longer than the window");
    }

    function test_aShrinkingFloatDoesNotMoveTheDayASaleLeaves() public {
        uint256 leaves = _dayItLeaves();
        _sell(holder, 200e18);
        uint256 used = vault.windowUsed();
        assertEq(used, 0.5e18);

        // A fifth of the float leaves the denominator without a sale.
        vm.prank(holder2);
        lnds.transfer(address(reserve), 360e18);
        assertEq(vault.windowCapacity(), 288e18);
        assertEq(vault.windowUsed(), used);
        assertEq(vault.windowAvailable(), 144e18, "the same share, of less");

        vm.warp(leaves);
        assertEq(vault.windowAvailable(), 288e18);
    }

    function test_aGrowingFloatDoesNotMoveTheDayASaleLeaves() public {
        uint256 leaves = _dayItLeaves();
        _sell(holder, 200e18);

        vm.prank(owner);
        lnds.mint(holder2, 360e18);
        assertEq(vault.windowCapacity(), 432e18);
        assertEq(vault.windowAvailable(), 216e18, "the same share, of more");

        vm.warp(leaves);
        assertEq(vault.windowAvailable(), 432e18);
    }

    function test_quoteSplitMatchesASaleInAPartlyUsedWindow() public {
        _sell(holder, 200e18);
        vm.warp(block.timestamp + 7 days);

        (uint256 total, uint256 atFloor, uint256 atDiscount) = vault.quoteSplit(500e18);
        assertGt(atFloor, 0);
        assertGt(atDiscount, 0);
        assertEq(_sell(holder2, 500e18), total);
        _assertBooksBalance();
    }

    function test_anEmptyWindowCapacityDoesNotRevert() public {
        // Four wei in wallets: a fifth of that rounds to nothing.
        vm.startPrank(holder);
        lnds.transfer(address(reserve), IN_WALLETS / 2 - 4);
        vm.stopPrank();
        vm.prank(holder2);
        lnds.transfer(address(reserve), IN_WALLETS / 2);
        assertEq(vault.windowCapacity(), 0);

        uint256 floorBefore = vault.floor();
        uint256 paid = _sell(holder, 4);
        assertEq(paid, (4 * floorBefore * 95) / 100 / 1e18, "all of it past the window");
    }

    // ── The window at the turn of a day ──

    /// @dev Anything the slot kept of the old sale would come off a second time when the new sale
    ///      in it leaves.
    function test_aSlotReusedAWindowLaterHoldsOnlyTheNewSale() public {
        uint256 start = _dayStart(0);
        _sell(holder, 200e18);

        // The first sale's slot, one window later.
        vm.warp(start + 30 days);
        uint256 reused = _shareOf(90e18);
        _sell(holder, 90e18);

        vm.warp(start + 50 days);
        uint256 later = _shareOf(50e18);
        _sell(holder2, 50e18);
        assertEq(vault.windowUsed(), reused + later);

        vm.warp(start + 60 days);
        assertEq(vault.windowUsed(), later, "the reused slot leaves with only what was put in it");
    }

    function test_twoSalesOnOneDayLeaveTogether() public {
        vm.warp(_dayStart(1) + 1 hours);
        uint256 leaves = _dayItLeaves();
        uint256 first = _shareOf(100e18);
        _sell(holder, 100e18);
        vm.warp(block.timestamp + 22 hours);
        uint256 second = _shareOf(100e18);
        _sell(holder2, 100e18);
        assertEq(vault.windowUsed(), first + second);

        vm.warp(leaves - 1);
        assertEq(vault.windowUsed(), first + second);
        vm.warp(leaves);
        assertEq(vault.windowUsed(), 0);
    }

    /// @dev The window counts calendar days, its own day included, so how long a sale stays
    ///      depends on the hour it was made at: the one made at the last second of its day leaves
    ///      twenty-nine days and a second later.
    function test_aSaleAtTheLastSecondOfItsDayLeavesAtTheTurnOfItsThirtiethDay() public {
        vm.warp(_dayStart(1) - 1);
        uint256 soldAt = block.timestamp;
        _sell(holder, 400e18);

        vm.warp(soldAt + 29 days);
        assertEq(vault.windowAvailable(), 0);
        vm.warp(soldAt + 29 days + 1);
        assertEq(vault.windowAvailable(), vault.windowCapacity());
    }

    function test_aSaleAtTheFirstSecondOfItsDayStaysThirtyDays() public {
        vm.warp(_dayStart(1));
        uint256 soldAt = block.timestamp;
        _sell(holder, 400e18);

        vm.warp(soldAt + 30 days - 1);
        assertEq(vault.windowAvailable(), 0);
        vm.warp(soldAt + 30 days);
        assertEq(vault.windowAvailable(), vault.windowCapacity());
    }

    /// @dev Twenty-nine days on is the last day the old sale is still in.
    function test_aSaleTwentyNineDaysLaterStillSeesTheOldOne() public {
        uint256 first = _shareOf(100e18);
        _sell(holder, 100e18);

        vm.warp(_dayStart(29));
        uint256 second = _shareOf(100e18);
        _sell(holder2, 100e18);
        assertEq(vault.windowUsed(), first + second);
    }

    /// @dev Thirty days on is the first day it is out.
    function test_aSaleThirtyDaysLaterSeesOnlyItself() public {
        _sell(holder, 100e18);

        vm.warp(_dayStart(30));
        uint256 second = _shareOf(100e18);
        _sell(holder2, 100e18);
        assertEq(vault.windowUsed(), second);
    }

    /// @dev Checked against a model kept here: every sale is a (day, share) pair, and the window
    ///      is the sum of those made in the last `WINDOW_DAYS` calendar days. Compared after every
    ///      wait as well as after every sale, so a stale read is caught as well as a stale write.
    function testFuzz_theWindowMatchesAModelOfItsDays(uint256[8] memory _amounts, uint256[8] memory _waits) public {
        vm.prank(owner);
        lnds.mint(holder2, 20_000e18);

        uint256[8] memory days_;
        uint256[8] memory shares;
        uint256 n;
        uint256 window = vault.WINDOW_DAYS();

        for (uint256 i; i < 8; i++) {
            vm.warp(block.timestamp + bound(_waits[i], 0, 45 days));
            uint256 today = block.timestamp / 1 days;

            uint256 expected;
            for (uint256 j; j < n; j++) {
                if (today < days_[j] + window) expected += shares[j];
            }
            assertEq(vault.windowUsed(), expected, "read after a wait");

            uint256 amount = bound(_amounts[i], 1e18, 1_500e18);
            if (vault.windowCapacity() == 0) break;
            days_[n] = today;
            shares[n] = _shareOf(amount);
            n++;
            _sell(holder2, amount);

            assertEq(vault.windowUsed(), expected + shares[n - 1], "after the sale");
        }
    }

    /// @dev Any order of sales, waits and float changes: every sale is paid what was quoted,
    ///      between 95% and 100% of the floor, the floor never falls, and once the days of the
    ///      last sale are up the window is empty.
    function testFuzz_theWindowHoldsItsPromises(uint256[3] memory _amounts, uint256[3] memory _waits, uint256 _minted)
        public
    {
        vm.prank(owner);
        lnds.mint(holder2, bound(_minted, 1, 4_000e18));

        uint256 leaves = _dayItLeaves();
        for (uint256 i; i < 3; i++) {
            vm.warp(block.timestamp + bound(_waits[i], 0, 40 days));

            uint256 amount = bound(_amounts[i], 1e15, lnds.balanceOf(holder2) / 3 + 1e15);
            if (amount > lnds.balanceOf(holder2)) amount = lnds.balanceOf(holder2);

            uint256 floorBefore = vault.floor();
            (uint256 quoted, uint256 atFloor, uint256 atDiscount) = vault.quoteSplit(amount);
            uint256 room = vault.windowAvailable();
            if (quoted == 0) continue;

            uint256 paid = _sell(holder2, amount);
            leaves = _dayItLeaves();

            assertEq(paid, quoted);
            assertEq(paid, atFloor + atDiscount);
            assertLe(paid, (amount * floorBefore) / 1e18);
            assertGe(paid + 2, (amount * floorBefore * 95) / 100 / 1e18);
            if (amount <= room) assertEq(atDiscount, 0);
            assertGe(vault.floor(), floorBefore);
            _assertBooksBalance();
        }

        vm.warp(leaves);
        assertEq(vault.windowUsed(), 0);
        assertEq(vault.windowAvailable(), vault.windowCapacity());
    }

    // ── The queue ──

    function test_aSaleBeyondTheFreeBalanceQueuesTheRest() public {
        uint256 paid = _queueOne();

        assertEq(paid, 16.8e6, "everything on chain");
        assertEq(lnds.balanceOf(holder), 0, "the tokens are taken at once");
        assertEq(vault.queueLength(), 1);

        Vault.Ticket memory t = vault.ticket(0);
        assertEq(t.holder, holder);
        assertEq(t.tokenAmount, 1_000e18);
        assertEq(t.usdcOwed, 3.57e6);
        assertEq(t.cumulativeBefore, 0);
        assertEq(t.queuedAt, block.timestamp);
        assertEq(vault.claimable(0), 0);
    }

    function test_queueingDoesNotMoveTheFloorMoreThanPaying() public {
        _queueOne();
        // The same $21.63 over 1 000 tokens a sale paid in full leaves.
        assertEq(vault.floor(), 21_630);
    }

    function test_aTicketKeepsWhatItWasPromised() public {
        _queueOne();
        _contribute(owner, 10e6);
        assertGt(vault.floor(), 21_630);

        assertEq(vault.ticket(0).usdcOwed, 3.57e6);
        assertEq(vault.claimable(0), 3.57e6);

        vault.claim(0);
        assertEq(usdc.balanceOf(holder), 16.8e6 + 3.57e6);
        assertEq(vault.queuedLiabilities(), 0);
        _assertBooksBalance();
    }

    function test_aSaleBehindTheQueueWaitsItsTurn() public {
        _queueOne();
        uint256 paid = _sell(holder2, 100e18);
        assertEq(paid, 0, "nothing on chain is free");

        Vault.Ticket memory second = vault.ticket(1);
        assertEq(second.cumulativeBefore, 3.57e6, "it starts where the first ends");

        _sendBack(custodian, 2e6);
        assertEq(vault.claimable(0), 2e6);
        assertEq(vault.claimable(1), 0);
        vm.expectRevert(Vault.NothingToClaim.selector);
        vault.claim(1);

        _sendBack(custodian, 10e6);
        assertEq(vault.claimable(0), 3.57e6);
        assertEq(vault.claimable(1), second.usdcOwed);
        _assertBooksBalance();
    }

    function test_oneClaimDoesNotReduceAnother() public {
        _queueOne();
        _sell(holder2, 100e18);
        _sendBack(custodian, 4e6);

        uint256 before = vault.claimable(1);
        assertGt(before, 0);
        vault.claim(0);
        assertEq(vault.claimable(1), before);
    }

    function test_aClaimIsPaidWhereTheRegistrySays() public {
        _queueOne();

        // Replaced while the ticket waits.
        address recovery = makeAddr("recovery");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(holder, recovery);
        _sendBack(custodian, 10e6);

        vm.prank(attacker);
        vault.claim(0);

        assertEq(usdc.balanceOf(recovery), 3.57e6);
        assertEq(usdc.balanceOf(attacker), 0, "whoever calls only pays the gas");
    }

    function test_aFrozenHolderIsNotPaidUntilUnfrozen() public {
        _queueOne();
        _sendBack(custodian, 10e6);

        vm.prank(holder);
        managerRegistry.freeze(holder);
        vm.expectRevert(Vault.AccountFrozen.selector);
        vault.claim(0);

        address support = makeAddr("support");
        vm.prank(owner);
        managerRegistry.setSupportStatus(support, true);
        vm.prank(support);
        managerRegistry.unfreeze(holder);

        uint256 before = usdc.balanceOf(holder);
        vault.claim(0);
        assertEq(usdc.balanceOf(holder) - before, 3.57e6);
    }

    /// @dev The case the registry produces when support freezes a wallet and later replaces it
    ///      from another address of the chain: the frozen head stays frozen.
    function test_aFrozenReplacedHolderIsStillPaidToItsReplacement() public {
        _queueOne();
        address recovery = makeAddr("recovery");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(holder, recovery);
        vm.prank(holder);
        managerRegistry.freeze(holder);
        _sendBack(custodian, 10e6);

        vault.claim(0);
        assertEq(usdc.balanceOf(recovery), 3.57e6);
    }

    function test_aFrozenReplacementIsNotPaid() public {
        _queueOne();
        address recovery = makeAddr("recovery");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(holder, recovery);
        vm.prank(recovery);
        managerRegistry.freeze(recovery);
        _sendBack(custodian, 10e6);

        vm.expectRevert(Vault.AccountFrozen.selector);
        vault.claim(0);
    }

    function test_aClaimIsPaidInParts() public {
        _queueOne();
        _sendBack(custodian, 1e6);
        vault.claim(0);
        _sendBack(custodian, 10e6);
        vault.claim(0);

        assertEq(vault.ticket(0).claimed, 3.57e6);
        vm.expectRevert(Vault.NothingToClaim.selector);
        vault.claim(0);
    }

    function test_aTicketIsAnnouncedWithItsHolder() public {
        _queueOne();

        vm.startPrank(holder2);
        lnds.approve(address(vault), 100e18);
        vm.expectEmit(true, true, false, false, address(vault));
        emit Vault.Queued(holder2, 1, 0, 0, 0);
        vault.sell(100e18, 0);
        vm.stopPrank();

        vm.expectRevert(Vault.NoSuchTicket.selector);
        vault.claimable(2);
    }

    function test_aSecondWaveQueuesBehindWhatIsStillOwed() public {
        _queueOne();
        _sell(holder2, 100e18);
        _sell(holder2, 100e18);
        Vault.Ticket memory t1 = vault.ticket(1);
        Vault.Ticket memory t2 = vault.ticket(2);

        // Enough back for the first two and half of the third; the first two are paid.
        _sendBack(custodian, 3.57e6 + t1.usdcOwed + t2.usdcOwed / 2);
        vault.claim(0);
        vault.claim(1);
        assertEq(usdc.balanceOf(holder), 16.8e6 + 3.57e6, "the first holder has everything");
        assertEq(vault.claimable(2), t2.usdcOwed / 2);

        // Second wave while the third is still half owed: nothing is free, it all queues.
        uint256 paid = _sell(holder2, 100e18);
        assertEq(paid, 0);
        Vault.Ticket memory t3 = vault.ticket(3);
        assertEq(t3.cumulativeBefore, t2.cumulativeBefore + t2.usdcOwed, "it starts where the third ends");
        assertEq(vault.claimable(2), t2.usdcOwed / 2, "the new ticket takes nothing from the old one");
        assertEq(vault.claimable(3), 0);
        _assertBooksBalance();

        // Everything comes back with room to spare: both are paid in full, and a later sale is
        // paid on the spot out of what is left over.
        _arrive(20e6);
        uint256 before2 = usdc.balanceOf(holder2);
        vault.claim(2);
        vault.claim(3);
        assertEq(usdc.balanceOf(holder2) - before2, t2.usdcOwed + t3.usdcOwed);
        assertEq(vault.queuedLiabilities(), 0);

        (uint256 quoted, , ) = vault.quoteSplit(100e18);
        assertEq(_sell(holder2, 100e18), quoted);
        assertEq(vault.queueLength(), 4, "no new ticket");
        _assertBooksBalance();
    }

    function test_aSaleOutOfTheSurplusLeavesTheUnclaimedTicketWhole() public {
        _queueOne();
        _sendBack(custodian, 10e6);
        // Ticket 0 is covered but not collected; the surplus above it is free.
        uint256 free = vault.available();
        assertEq(free, 10e6 - 3.57e6);

        _sell(holder2, 100e18);
        assertEq(vault.claimable(0), 3.57e6, "a sale paid on the spot cannot reach it");
        vault.claim(0);
        _assertBooksBalance();
    }

    /// @dev Sales, returns and claims in any order, so that new tickets keep arriving while old
    ///      ones are half paid: every ticket is paid in order, never more than it is owed, and once
    ///      enough comes back every ticket and every sale has been paid exactly what it was priced.
    function testFuzz_wavesOfSalesReturnsAndClaims(uint8[12] memory _ops, uint256[12] memory _sizes) public {
        vm.prank(owner);
        lnds.mint(holder2, 4_000e18);
        _place((BACKING * 60) / 100);

        uint256 priced;
        uint256 paidOut;
        for (uint256 k; k < 12; k++) {
            uint256 op = _ops[k] % 3;
            if (op == 0) {
                uint256 amount = bound(_sizes[k], 1e18, 400e18);
                if (amount > lnds.balanceOf(holder2)) continue;
                (uint256 quoted, , ) = vault.quoteSplit(amount);
                if (quoted == 0) continue;
                priced += quoted;
                paidOut += _sell(holder2, amount);
            } else if (op == 1) {
                _arrive(bound(_sizes[k], 0, 6e6));
            } else {
                uint256 n = vault.queueLength();
                if (n == 0) continue;
                uint256 id = bound(_sizes[k], 0, n - 1);
                if (vault.claimable(id) == 0) continue;
                uint256 before = usdc.balanceOf(holder2);
                vault.claim(id);
                paidOut += usdc.balanceOf(holder2) - before;
            }
            _assertQueueInOrder();
            _assertBooksBalance();
        }

        // Enough back for everyone: whatever is still owed can be collected, to the unit.
        _arrive(vault.queuedLiabilities());
        for (uint256 i; i < vault.queueLength(); i++) {
            if (vault.claimable(i) == 0) continue;
            uint256 before = usdc.balanceOf(holder2);
            vault.claim(i);
            paidOut += usdc.balanceOf(holder2) - before;
        }
        assertEq(vault.queuedLiabilities(), 0);
        assertEq(paidOut, priced, "every sale paid exactly what it was priced");
    }

    /// @dev USDC reaching the vault by a plain transfer, as the custodian's return does, without
    ///      being bounded by what the custodian still holds.
    function _arrive(uint256 _amount) internal {
        if (_amount == 0) return;
        vm.prank(owner);
        usdc.mint(address(vault), _amount);
    }

    function _assertQueueInOrder() internal view {
        uint256 n = vault.queueLength();
        for (uint256 i; i < n; i++) {
            Vault.Ticket memory t = vault.ticket(i);
            assertLe(t.claimed + vault.claimable(i), t.usdcOwed);
            if (i > 0 && vault.claimable(i) != 0) {
                Vault.Ticket memory prev = vault.ticket(i - 1);
                assertEq(prev.claimed + vault.claimable(i - 1), prev.usdcOwed, "a later ticket ahead of an earlier one");
            }
        }
    }

    /// @dev Any return pattern: what is due never exceeds what is owed, and a ticket is due
    ///      anything only once every earlier one can be paid in full.
    function testFuzz_theQueuePaysInOrder(uint256[4] memory _returns, uint256 _claimMask) public {
        _queueOne();
        _sell(holder2, 300e18);
        _sell(holder2, 300e18);
        uint256 n = vault.queueLength();

        for (uint256 r; r < 4; r++) {
            _sendBack(custodian, bound(_returns[r], 0, 5e6));
            for (uint256 i; i < n; i++) {
                if ((_claimMask >> (r * n + i)) & 1 == 1 && vault.claimable(i) != 0) vault.claim(i);
            }
            for (uint256 i; i < n; i++) {
                Vault.Ticket memory t = vault.ticket(i);
                assertLe(t.claimed + vault.claimable(i), t.usdcOwed);
                if (i > 0 && vault.claimable(i) != 0) {
                    Vault.Ticket memory prev = vault.ticket(i - 1);
                    assertEq(prev.claimed + vault.claimable(i - 1), prev.usdcOwed);
                }
            }
            _assertBooksBalance();
        }
    }

    // ── Wallets in someone else's hands ──

    function test_aFrozenWalletCannotSell() public {
        vm.prank(holder);
        managerRegistry.freeze(holder);

        vm.startPrank(holder);
        lnds.approve(address(vault), 100e18);
        vm.expectRevert(Vault.AccountFrozen.selector);
        vault.sell(100e18, 0);
        vm.stopPrank();
    }

    function test_aReplacedWalletCannotSellButItsReplacementCan() public {
        address recovery = makeAddr("recovery");
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(holder, recovery);

        vm.startPrank(holder);
        lnds.approve(address(vault), 100e18);
        vm.expectRevert(Vault.AccountCompromised.selector);
        vault.sell(100e18, 0);
        vm.stopPrank();

        vm.prank(owner);
        lnds.mint(recovery, 100e18);
        // $42 over 2 100 tokens now.
        assertEq(_sell(recovery, 100e18), 2e6);
    }

    // ── Selling for an investment ──

    function _sellFor(address _holder, uint256 _amount) internal returns (uint256 paid) {
        vm.prank(_holder);
        lnds.approve(address(vault), _amount);
        vm.prank(address(fundraise));
        paid = vault.sellFor(_holder, _amount, 0);
    }

    function test_sellForPaysFundraiseAtTheFloor() public {
        uint256 before = usdc.balanceOf(address(fundraise));

        vm.prank(holder);
        lnds.approve(address(vault), 100e18);
        vm.expectEmit(true, true, false, true, address(vault));
        emit Vault.Bought(holder, 100e18, 2.1e6, FLOOR);
        vm.prank(address(fundraise));
        uint256 paid = vault.sellFor(holder, 100e18, 0);

        assertEq(paid, 2.1e6);
        assertEq(usdc.balanceOf(address(fundraise)) - before, 2.1e6);
        assertEq(usdc.balanceOf(holder), 0);
        assertEq(lnds.balanceOf(address(reserve)), SHELVED + 100e18);
        assertEq(vault.floor(), FLOOR);
        _assertBooksBalance();
    }

    function test_sellForLeavesTheWindowAlone() public {
        uint256 roomBefore = vault.windowAvailable();

        _sellFor(holder, 100e18);

        // The capacity is measured on the denominator, which the sale shrank.
        assertEq(vault.windowUsed(), 0);
        assertLt(vault.windowAvailable(), roomBefore);
    }

    function test_sellForPaysTheFloorPastAFullWindow() public {
        // 20% of 2 000 tokens.
        _sell(holder, 400e18);
        assertEq(vault.windowAvailable(), 0);

        assertEq(_sellFor(holder2, 100e18), 2.1e6);
    }

    function test_sellForNeverQueues() public {
        _queueOne();
        assertEq(vault.available(), 0);

        vm.prank(holder2);
        lnds.approve(address(vault), 100e18);
        // The discounted part of that sale raised the floor.
        uint256 price = vault.floor() * 100;
        vm.prank(address(fundraise));
        vm.expectRevert(abi.encodeWithSelector(Vault.NotEnoughUsdc.selector, price, 0));
        vault.sellFor(holder2, 100e18, 0);

        assertEq(vault.queueLength(), 1);
    }

    function test_onlyFundraiseCallsSellFor() public {
        vm.prank(holder);
        lnds.approve(address(vault), 100e18);

        vm.prank(holder);
        vm.expectRevert(Vault.NotFundraise.selector);
        vault.sellFor(holder, 100e18, 0);

        vm.prank(attacker);
        vm.expectRevert(Vault.NotFundraise.selector);
        vault.sellFor(holder, 100e18, 0);
    }

    function test_sellForRefusesAWalletInSomeoneElsesHands() public {
        vm.prank(holder);
        lnds.approve(address(vault), 100e18);
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(holder, makeAddr("recovery"));

        vm.prank(address(fundraise));
        vm.expectRevert(Vault.AccountCompromised.selector);
        vault.sellFor(holder, 100e18, 0);

        vm.prank(holder2);
        managerRegistry.freeze(holder2);
        vm.prank(address(fundraise));
        vm.expectRevert(Vault.AccountFrozen.selector);
        vault.sellFor(holder2, 100e18, 0);
    }

    function test_sellForHonoursTheMinimum() public {
        vm.prank(holder);
        lnds.approve(address(vault), 100e18);

        vm.prank(address(fundraise));
        vm.expectRevert(abi.encodeWithSelector(Vault.BelowMinimum.selector, 2.1e6, 2.2e6));
        vault.sellFor(holder, 100e18, 2.2e6);
    }

    function test_fundraiseIsFixedAtDeployment() public {
        assertEq(vault.fundraise(), address(fundraise));

        Vault impl = new Vault();
        vm.expectRevert(Vault.ZeroAddress.selector);
        new ERC1967Proxy(
            address(impl), abi.encodeCall(Vault.initialize, (address(lnds), address(usdc), address(managerRegistry), address(0)))
        );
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
        _queueOne();

        vm.prank(owner);
        vm.expectRevert(Vault.QueueNotEmpty.selector);
        vault.placeFunds(1e6);
    }

    function test_nothingLeavesWithoutACustodian() public {
        vm.startPrank(owner);
        Vault impl = new Vault();
        Vault fresh = Vault(
            address(new ERC1967Proxy(address(impl), abi.encodeCall(Vault.initialize, (address(lnds), address(usdc), address(managerRegistry), address(fundraise)))))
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
        _queueOne();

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
        _sell(holder2, 900e18);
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

    // ── Lost wallets ──

    function test_theLostTokensAreOutOfTheDenominator() public view {
        assertEq(lnds.balanceOf(lostWallet), vault.LOST_TOKENS());
        assertEq(lnds.totalSupply(), SHELVED + IN_WALLETS + vault.LOST_TOKENS());
        assertEq(vault.denominator(), IN_WALLETS, "the lost balance does not dilute the floor");
        assertEq(vault.floor(), FLOOR);
    }

    function test_whatArrivesOnALostWalletStaysInTheDenominator() public {
        vm.prank(owner);
        lnds.mint(lostWallet, 50e18);

        assertEq(vault.denominator(), IN_WALLETS + 50e18, "the constant, not the balance");
    }

    function test_theLostWalletCannotSellWhatItHolds() public {
        vm.startPrank(lostWallet);
        lnds.approve(address(vault), 100e18);
        vm.expectRevert(Vault.AccountLost.selector);
        vault.sell(100e18, 0);
        vm.stopPrank();
    }

    function test_theLostWalletCannotSellThroughFundraise() public {
        vm.prank(lostWallet);
        lnds.approve(address(vault), 100e18);

        vm.prank(address(fundraise));
        vm.expectRevert(Vault.AccountLost.selector);
        vault.sellFor(lostWallet, 100e18, 0);
    }

    function test_onlyTheOwnerMarksLostWallets() public {
        address[] memory wallets = new address[](1);
        wallets[0] = holder;

        vm.prank(attacker);
        vm.expectRevert();
        vault.markLost(wallets);
    }

    function test_markingLostEmitsOncePerWallet() public {
        address[] memory wallets = new address[](3);
        wallets[0] = holder;
        wallets[1] = holder2;
        wallets[2] = holder;

        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.MarkedLost(holder);
        vm.expectEmit(true, false, false, true, address(vault));
        emit Vault.MarkedLost(holder2);

        vm.recordLogs();
        vm.prank(owner);
        vault.markLost(wallets);
        assertEq(vm.getRecordedLogs().length, 2, "a repeat is skipped");

        assertTrue(vault.isLost(holder));
        assertTrue(vault.isLost(holder2));
    }

    function test_markingTheZeroAddressReverts() public {
        address[] memory wallets = new address[](1);

        vm.prank(owner);
        vm.expectRevert(Vault.ZeroAddress.selector);
        vault.markLost(wallets);
    }
}
