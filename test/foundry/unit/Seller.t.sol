// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "../Setup.sol";
import {Seller} from "../../../contracts/core/Seller.sol";
import {Vault} from "../../../contracts/core/Vault.sol";
import {SupplyReserve} from "../../../contracts/core/SupplyReserve.sol";
import {USDC} from "../../../contracts/test-tokens/usdc.sol";
import {TestERC20} from "../../../contracts/test-tokens/testerc20.sol";

contract SellerTest is Setup {
    Seller public seller;
    Vault public vault;
    SupplyReserve public reserve;
    Token public lnds;

    /// @dev Not `Setup`'s USDC: that one is a plain ERC20, and a purchase is paid by an EIP-3009
    ///      authorisation. This is the same test token the mandate flow signs against.
    USDC public usdc3009;

    address public buyer;
    uint256 public buyerKey;
    address public sellerTreasury;

    /// @dev The backend picks the authorisation nonce at random; here it only has to differ.
    uint256 private _authSeed;

    /// @dev Read once per stack rather than per signature: `vm.expectRevert` binds to the next
    ///      call, and a read of the token while building the authorisation would be that call.
    bytes32 private _receiveTypehash;
    bytes32 private _usdcDomain;

    uint256 public constant SHELVED = 2_000_000e18;
    uint256 public constant IN_WALLETS = 2_000e18;
    uint256 public constant BACKING = 42e6;

    /// @dev $42 over 2 000 tokens.
    uint256 public constant FLOOR = 21_000;

    /// @dev `1.2 × floor`.
    uint256 public constant MULTIPLIER = 1_200_000;

    /// @dev Half the markup to the vault, half to the treasury.
    uint256 public constant SHARE = 500_000;

    function setUp() public override {
        super.setUp();

        (buyer, buyerKey) = makeAddrAndKey("buyer");
        sellerTreasury = makeAddr("seller treasury");

        _deployStack(SHELVED, IN_WALLETS, BACKING);
    }

    /// @dev A whole stack of its own, so a test can choose a supply small enough for the annual
    ///      mint cap to be reachable without minting ten per cent of two million tokens.
    function _deployStack(uint256 _shelved, uint256 _wallets, uint256 _backing) internal {
        vm.startPrank(owner);

        usdc3009 = USDC(
            address(
                new ERC1967Proxy(
                    address(new USDC()), abi.encodeCall(TestERC20.initialize, (owner, "USD Coin", "USDC", 6))
                )
            )
        );

        _receiveTypehash = usdc3009.RECEIVE_WITH_AUTHORIZATION_TYPEHASH();
        _usdcDomain = usdc3009.DOMAIN_SEPARATOR();

        lnds = new Token();
        lnds.setManagerRegistry(address(managerRegistry));

        reserve = new SupplyReserve(address(lnds));
        managerRegistry.setPoolStatus(address(reserve), true);

        {
            Vault impl = new Vault();
            bytes memory initData = abi.encodeCall(Vault.initialize, (address(lnds), address(usdc3009), address(managerRegistry), address(fundraise)));
            vault = Vault(address(new ERC1967Proxy(address(impl), initData)));
        }
        vault.setReserveStatus(address(reserve), true);
        vault.setReserve(address(reserve));

        // Before the seller: its first year's cap is read from the supply it is initialised with.
        if (_shelved != 0) lnds.mint(address(reserve), _shelved);
        if (_wallets != 0) lnds.mint(makeAddr("other holders"), _wallets);

        {
            Seller impl = new Seller();
            bytes memory initData = abi.encodeCall(
                Seller.initialize,
                (
                    address(managerRegistry),
                    address(lnds),
                    address(usdc3009),
                    address(vault),
                    address(reserve),
                    sellerTreasury,
                    backend,
                    MULTIPLIER
                )
            );
            seller = Seller(address(new ERC1967Proxy(address(impl), initData)));
        }
        seller.setVaultMarkupShare(SHARE);

        // After the seller, so its mint cap stays the one these tests chose. Without them the
        // constant would take the whole float out of the denominator.
        _parkLostTokens();

        // The seller slot carries both rights the sale needs: minting, and marking the
        // buyer a pool for the length of the delivery.
        managerRegistry.setSellerAddress(address(seller));

        reserve.setRecipient(address(seller));
        reserve.setAllowance(type(uint256).max);

        if (_backing != 0) {
            usdc3009.mint(owner, _backing);
            usdc3009.approve(address(vault), _backing);
            vault.contribute(_backing);
        }

        usdc3009.mint(buyer, 1_000_000e6);
        vm.stopPrank();
    }

    /// @dev Called inside the owner's prank.
    function _parkLostTokens() internal {
        address lost = makeAddr("lost wallet");
        lnds.mint(lost, vault.LOST_TOKENS());
        address[] memory wallets = new address[](1);
        wallets[0] = lost;
        vault.markLost(wallets);
    }

    function _auth(uint256 _value, bytes32 _nonce, uint256 _validBefore) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(_receiveTypehash, buyer, address(seller), _value, uint256(0), _validBefore, _nonce)
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(buyerKey, keccak256(abi.encodePacked("\x19\x01", _usdcDomain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _nextAuthNonce() internal returns (bytes32) {
        return keccak256(abi.encode("auth", _authSeed++));
    }

    /// @dev A purchase assembled by hand, for the tests that need one of its pieces to be wrong.
    function _submit(
        address _for,
        uint256 _usdc,
        uint256 _minTokens,
        bytes memory _sig,
        bytes32 _authNonce,
        uint256 _deadline
    ) internal {
        seller.buy(
            _for, _usdc, _minTokens, _deadline, _sig, 0, _deadline, _authNonce, _auth(_usdc, _authNonce, _deadline)
        );
    }

    function _sign(address _buyer, uint256 _usdc, uint256 _minTokens, bytes32 _authNonce, uint256 _deadline)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash =
            keccak256(abi.encode(SELLER_BUY_TYPEHASH, _buyer, _usdc, _minTokens, _authNonce, _deadline));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(backendPk, _eip712(address(seller), structHash));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Pressed by nobody in particular — the caller is not the buyer anywhere in this suite
    ///      except where the test is about who may submit.
    function _buy(uint256 _usdc, uint256 _minTokens) internal {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        seller.buy(
            buyer,
            _usdc,
            _minTokens,
            deadline,
            _sign(buyer, _usdc, _minTokens, authNonce, deadline),
            0,
            deadline,
            authNonce,
            _auth(_usdc, authNonce, deadline)
        );
    }

    /// @dev What exactly `_tokens` cost now; exact for whole tokens.
    function _costOf(uint256 _tokens) internal view returns (uint256) {
        return seller.unitPrice() * _tokens / 1e18;
    }

    function _buyTokens(uint256 _tokens) internal {
        _buy(_costOf(_tokens), _tokens);
    }

    // ── Price ──

    function test_priceIsTheMultiplierOverTheFloor() public view {
        assertEq(vault.floor(), FLOOR);
        assertEq(seller.unitPrice(), 25_200, "1.2x the $0.021 floor");
        assertEq(seller.quote(25.2e6), 1_000e18);
    }

    function test_theMoneySplitsFloorWeightFirst() public {
        _buy(25.2e6, 1_000e18);

        assertEq(lnds.balanceOf(buyer), 1_000e18);
        // $21 of floor weight, then half of the $4.20 markup.
        assertEq(usdc3009.balanceOf(address(vault)), BACKING + 23.1e6);
        assertEq(usdc3009.balanceOf(sellerTreasury), 2.1e6);
        assertEq(seller.totalSoldUsdc(), 25.2e6);
    }

    function test_theWholePaymentIsSpentAndNothingStaysHere() public {
        uint256 before = usdc3009.balanceOf(buyer);
        // A cent past 1 000 tokens buys a sliver more, rounded down.
        _buy(25.21e6, 0);

        assertEq(usdc3009.balanceOf(buyer), before - 25.21e6);
        assertEq(lnds.balanceOf(buyer), uint256(25.21e6) * 1e18 / 25_200);
        assertEq(usdc3009.balanceOf(address(seller)), 0, "the seller keeps none of it");
        assertEq(
            usdc3009.balanceOf(address(vault)) - BACKING + usdc3009.balanceOf(sellerTreasury), 25.21e6
        );
    }

    function test_withoutAFloorNothingIsSold() public {
        _deployStack(SHELVED, IN_WALLETS, 0);

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        vm.expectRevert(Seller.NoFloor.selector);
        _submit(buyer, 25.2e6, 0, _sign(buyer, 25.2e6, 0, authNonce, deadline), authNonce, deadline);
    }

    function test_theFloorWeightArrivesInTheSameTransaction() public {
        uint256 floorBefore = vault.floor();
        _buy(25.2e6, 1_000e18);

        assertEq(vault.denominator(), IN_WALLETS + 1_000e18);
        assertGt(vault.floor(), floorBefore);
    }

    function test_theFloorDoesNotFallAtAnyShareOfTheMarkup() public {
        uint256[3] memory shares = [uint256(0), 250_000, 1_000_000];

        for (uint256 i; i < shares.length; ++i) {
            _deployStack(SHELVED, IN_WALLETS, BACKING);
            vm.prank(owner);
            seller.setVaultMarkupShare(shares[i]);

            uint256 floorBefore = vault.floor();
            _buy(25.2e6, 1_000e18);
            assertGe(vault.floor(), floorBefore, "no share of the markup can lower the floor");
        }
    }

    function test_atTheFloorItselfTheFloorHolds() public {
        vm.startPrank(owner);
        seller.setPriceMultiplier(1_000_000);
        seller.setVaultMarkupShare(0);
        vm.stopPrank();

        uint256 floorBefore = vault.floor();
        _buy(21e6, 1_000e18);

        assertEq(usdc3009.balanceOf(sellerTreasury), 0, "with no markup there is nothing to split");
        assertGe(vault.floor(), floorBefore);
    }

    function test_fewerTokensThanSignedReverts() public {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        vm.expectRevert(abi.encodeWithSelector(Seller.TooFewTokens.selector, 1_000e18, 1_001e18));
        _submit(buyer, 25.2e6, 1_001e18, _sign(buyer, 25.2e6, 1_001e18, authNonce, deadline), authNonce, deadline);
    }

    function test_aMultiplierRaisedAfterSigningCannotRepriceTheSale() public {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();
        bytes memory sig = _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline);

        vm.prank(owner);
        seller.setPriceMultiplier(2_000_000);

        // $25.20 at $0.042 a token.
        vm.expectRevert(abi.encodeWithSelector(Seller.TooFewTokens.selector, 600e18, 1_000e18));
        _submit(buyer, 25.2e6, 1_000e18, sig, authNonce, deadline);
    }

    function testFuzz_theFloorNeverFalls(uint256 _usdc, uint256 _multiplier, uint256 _share) public {
        // Up to what the shelf covers at the lowest price, so nothing hits the mint cap.
        _usdc = bound(_usdc, 1, 40_000e6);
        _multiplier = bound(_multiplier, 1_000_000, 3_000_000);
        _share = bound(_share, 0, 1_000_000);

        vm.startPrank(owner);
        seller.setPriceMultiplier(_multiplier);
        seller.setVaultMarkupShare(_share);
        vm.stopPrank();

        uint256 floorBefore = vault.floor();
        _buy(_usdc, 0);

        assertGe(vault.floor(), floorBefore);
        assertEq(usdc3009.balanceOf(address(seller)), 0);
    }

    // ── Parameters ──

    function test_aMultiplierBelowTheFloorIsRefused() public {
        vm.prank(owner);
        vm.expectRevert(Seller.MultiplierBelowFloor.selector);
        seller.setPriceMultiplier(999_999);
    }

    function test_aShareAboveTheWholeMarkupIsRefused() public {
        vm.prank(owner);
        vm.expectRevert(Seller.ShareAboveMax.selector);
        seller.setVaultMarkupShare(1_000_001);
    }

    function test_onlyTheOwnerMovesParameters() public {
        vm.startPrank(manager);

        vm.expectRevert();
        seller.setPriceMultiplier(1_500_000);

        vm.expectRevert();
        seller.setTrustedSigner(attacker);

        vm.expectRevert();
        seller.setVault(attacker);

        vm.stopPrank();
    }

    function test_setVaultMovesTheFloorSource() public {
        address next = makeAddr("next vault");

        vm.prank(owner);
        vm.expectEmit(true, false, false, false, address(seller));
        emit Seller.VaultSet(next);
        seller.setVault(next);

        assertEq(address(seller.vault()), next);
    }

    function test_aZeroVaultIsRefused() public {
        vm.prank(owner);
        vm.expectRevert(Seller.ZeroAddress.selector);
        seller.setVault(address(0));
    }

    // ── Delivery ──

    function test_theBuyerIsPaidWhileBuyingIsDisabled() public {
        assertFalse(lnds.buyingEnabled());

        _buy(25.2e6, 1_000e18);

        assertEq(lnds.balanceOf(buyer), 1_000e18);
        assertFalse(managerRegistry.isPool(buyer), "the mark is put back as it was found");
    }

    function test_aBuyerWhoWasAlreadyAPoolStaysOne() public {
        vm.prank(owner);
        managerRegistry.setPoolStatus(buyer, true);

        _buy(25.2e6, 1_000e18);

        assertTrue(managerRegistry.isPool(buyer));
    }

    function test_theSellerHoldsNoInventory() public {
        _buy(25.2e6, 1_000e18);

        assertEq(lnds.balanceOf(address(seller)), 0, "tokens are pulled from the reserve, not kept");
        assertEq(lnds.balanceOf(address(reserve)), SHELVED - 1_000e18);
    }

    function test_theReserveAllowanceCapsWhatCanLeave() public {
        vm.prank(owner);
        reserve.setAllowance(500e18);

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        vm.expectRevert();
        _submit(buyer, 25.2e6, 1_000e18, _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline), authNonce, deadline);
    }

    // ── Signatures ──

    function test_aSignatureForMarketDoesNotPassHere() public {
        uint256 deadline = _now() + 1 hours;
        // The same key, the same domain shape, a different typehash — Market's.
        bytes32 structHash = keccak256(abi.encode(BUY_TYPEHASH, buyer, uint256(1)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(backendPk, _eip712(address(seller), structHash));

        vm.expectRevert(Seller.NotTrustedSigner.selector);
        _submit(buyer, 25.2e6, 1_000e18, abi.encodePacked(r, s, v), _nextAuthNonce(), deadline);
    }

    function test_aSignatureBoundToAnotherContractDoesNotPassHere() public {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();
        bytes32 structHash = keccak256(
            abi.encode(SELLER_BUY_TYPEHASH, buyer, uint256(25.2e6), uint256(1_000e18), authNonce, deadline)
        );
        // Right message, wrong verifyingContract.
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(backendPk, _eip712(address(fundraise), structHash));

        vm.expectRevert(Seller.NotTrustedSigner.selector);
        _submit(buyer, 25.2e6, 1_000e18, abi.encodePacked(r, s, v), authNonce, deadline);
    }

    function test_aPurchaseCannotBeRedirectedToSomeoneElse() public {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();
        bytes memory sig = _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline);

        vm.prank(attacker);
        vm.expectRevert(Seller.NotTrustedSigner.selector);
        _submit(attacker, 25.2e6, 1_000e18, sig, authNonce, deadline);
    }

    function test_aStrangerMaySubmitAndTheBuyerStillGetsEverything() public {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        vm.prank(attacker);
        _submit(buyer, 25.2e6, 1_000e18, _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline), authNonce, deadline);

        assertEq(lnds.balanceOf(buyer), 1_000e18, "the tokens go to the buyer, not the sender");
        assertEq(lnds.balanceOf(attacker), 0);
        assertEq(usdc3009.balanceOf(attacker), 0);
    }

    function test_anAuthorisationIsSpentOnce() public {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();
        // A minimum with room under it, so the second attempt is stopped by the replay and not by
        // the floor the first one raised.
        bytes memory sig = _sign(buyer, 25.2e6, 900e18, authNonce, deadline);

        _submit(buyer, 25.2e6, 900e18, sig, authNonce, deadline);

        // The backend signature is still in date; what kills the replay is USDC, which has
        // already spent the nonce that signature is bound to.
        assertTrue(usdc3009.authorizationState(buyer, authNonce));
        vm.expectRevert("FiatTokenV2: authorization is used or canceled");
        _submit(buyer, 25.2e6, 900e18, sig, authNonce, deadline);
    }

    function test_revokingTheSignerStopsEveryPurchase() public {
        vm.expectEmit(true, false, false, true, address(seller));
        emit Seller.TrustedSignerSet(address(0));
        vm.prank(owner);
        seller.setTrustedSigner(address(0));

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();
        bytes memory sig = _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline);

        vm.expectRevert(Seller.NotTrustedSigner.selector);
        _submit(buyer, 25.2e6, 1_000e18, sig, authNonce, deadline);
    }

    function test_aNewSignerReplacesTheOldOne() public {
        (address next, uint256 nextPk) = makeAddrAndKey("next backend");

        vm.expectEmit(true, false, false, true, address(seller));
        emit Seller.TrustedSignerSet(next);
        vm.prank(owner);
        seller.setTrustedSigner(next);

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        bytes memory stale = _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline);
        vm.expectRevert(Seller.NotTrustedSigner.selector);
        _submit(buyer, 25.2e6, 1_000e18, stale, authNonce, deadline);

        bytes32 structHash = keccak256(
            abi.encode(SELLER_BUY_TYPEHASH, buyer, uint256(25.2e6), uint256(1_000e18), authNonce, deadline)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(nextPk, _eip712(address(seller), structHash));
        _submit(buyer, 25.2e6, 1_000e18, abi.encodePacked(r, s, v), authNonce, deadline);

        assertEq(lnds.balanceOf(buyer), 1_000e18);
    }

    function test_anExpiredSignatureIsDead() public {
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();
        bytes memory sig = _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline);

        vm.warp(deadline + 1);

        vm.expectRevert(Seller.SignatureExpired.selector);
        _submit(buyer, 25.2e6, 1_000e18, sig, authNonce, deadline);
    }

    function test_theSaleIsLoggedWithItsSplitAndFloor() public {
        vm.expectEmit(true, false, false, true, address(seller));
        emit Seller.Sold(buyer, 1_000e18, 25.2e6, 23.1e6, 2.1e6, FLOOR);

        _buy(25.2e6, 1_000e18);
    }

    function test_aFrozenBuyerIsRefused() public {
        // A user may stop their own account, and the gate here is the same one the payout path
        // uses — a stolen key does not get to spend the allowance either.
        vm.prank(buyer);
        managerRegistry.freeze(buyer);

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        vm.expectRevert(Seller.AccountFrozen.selector);
        _submit(buyer, 25.2e6, 1_000e18, _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline), authNonce, deadline);
    }

    function test_aLostBuyerIsRefused() public {
        address[] memory wallets = new address[](1);
        wallets[0] = buyer;
        vm.prank(owner);
        vault.markLost(wallets);

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        vm.expectRevert(Seller.AccountLost.selector);
        _submit(buyer, 25.2e6, 1_000e18, _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline), authNonce, deadline);
    }

    function test_aReplacedBuyerIsRefused() public {
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(buyer, makeAddr("recovery"));

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        vm.expectRevert(Seller.AccountCompromised.selector);
        _submit(buyer, 25.2e6, 1_000e18, _sign(buyer, 25.2e6, 1_000e18, authNonce, deadline), authNonce, deadline);
    }

    // ── Migration ──

    function _replace(address _old, address _new) internal {
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(_old, _new);
    }

    function _approveMigration(address _old, uint256 _amount) internal {
        vm.prank(_old);
        lnds.approve(address(seller), _amount);
    }

    function test_migrationMovesTheTokensToTheReplacementWhoeverCalls() public {
        _buy(25.2e6, 1_000e18);
        address recovery = makeAddr("recovery");
        _replace(buyer, recovery);
        _approveMigration(buyer, type(uint256).max);
        uint256 floorBefore = vault.floor();

        vm.expectEmit(true, true, false, true, address(seller));
        emit Seller.Migrated(buyer, recovery, 1_000e18);
        vm.prank(attacker);
        seller.migrate(buyer);

        assertEq(lnds.balanceOf(recovery), 1_000e18);
        assertEq(lnds.balanceOf(buyer), 0);
        assertEq(lnds.balanceOf(attacker), 0);
        assertFalse(managerRegistry.isPool(recovery), "put back as found");
        assertEq(vault.floor(), floorBefore, "both wallets are in the denominator");
    }

    function test_migrationTakesNoMoreThanWasApproved() public {
        _buy(25.2e6, 1_000e18);
        address recovery = makeAddr("recovery");
        _replace(buyer, recovery);
        _approveMigration(buyer, 300e18);

        seller.migrate(buyer);
        assertEq(lnds.balanceOf(recovery), 300e18);
        assertEq(lnds.balanceOf(buyer), 700e18);

        vm.expectRevert(Seller.ZeroAmount.selector);
        seller.migrate(buyer);
    }

    function test_aFrozenReplacementReceivesNothing() public {
        _buy(25.2e6, 1_000e18);
        address recovery = makeAddr("recovery");
        _replace(buyer, recovery);
        _approveMigration(buyer, type(uint256).max);
        vm.prank(recovery);
        managerRegistry.freeze(recovery);

        vm.expectRevert(Seller.AccountFrozen.selector);
        seller.migrate(buyer);
        assertEq(lnds.balanceOf(buyer), 1_000e18);
    }

    function test_aWalletNobodyReplacedCannotBeMigrated() public {
        _buy(25.2e6, 1_000e18);
        _approveMigration(buyer, type(uint256).max);

        vm.expectRevert(Seller.NotCompromised.selector);
        seller.migrate(buyer);
    }

    function test_aChainEndsAtItsLastAddress() public {
        address a = makeAddr("a");
        address b = makeAddr("b");
        address c = makeAddr("c");
        vm.startPrank(owner);
        lnds.mint(a, 100e18);
        lnds.mint(b, 50e18);
        vm.stopPrank();

        _replace(a, b);
        _replace(b, c);
        _approveMigration(a, type(uint256).max);
        _approveMigration(b, type(uint256).max);

        vm.prank(b);
        seller.migrate(a);
        vm.prank(attacker);
        seller.migrate(b);

        assertEq(lnds.balanceOf(c), 150e18);
        assertEq(lnds.balanceOf(a) + lnds.balanceOf(b), 0);
    }

    // ── Minting ──

    function test_anEmptyReserveIsRefilledByExactlyTheShortfall() public {
        // Ten thousand in wallets, so the annual cap is a thousand and well clear of this mint —
        // the cap has tests of its own below.
        _deployStack(400e18, 10_000e18, BACKING);

        uint256 supplyBefore = lnds.totalSupply();
        _buyTokens(1_000e18);

        assertEq(lnds.totalSupply(), supplyBefore + 600e18, "only what the shelf could not cover");
        assertEq(lnds.balanceOf(address(reserve)), 0);
        assertEq(lnds.balanceOf(buyer), 1_000e18);
        assertEq(seller.totalMinted(), 600e18);
    }

    function test_theFloorDoesNotFallWhenTokensAreMinted() public {
        _deployStack(0, 10_000e18, BACKING);

        uint256 floorBefore = vault.floor();
        _buyTokens(500e18);

        assertGe(vault.floor(), floorBefore, "the denominator grew and so did the backing");
    }

    function test_theAnnualCapIsTenPercentOfTheSupplyTheYearOpenedWith() public {
        _deployStack(0, 1_000e18, 42e6);

        assertEq(seller.mintAllowance(), 100e18);

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        uint256 cost = _costOf(150e18);
        bytes memory sig = _sign(buyer, cost, 150e18, authNonce, deadline);

        vm.expectRevert(abi.encodeWithSelector(Seller.AnnualMintCapReached.selector, 150e18, 100e18));
        _submit(buyer, cost, 150e18, sig, authNonce, deadline);
    }

    function test_theCapIsNotWalkedAroundInSteps() public {
        _deployStack(0, 1_000e18, 42e6);

        _buyTokens(60e18);
        assertEq(seller.mintAllowance(), 40e18, "and the cap did not grow with the supply it minted");

        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();

        uint256 cost = _costOf(60e18);
        bytes memory sig = _sign(buyer, cost, 60e18, authNonce, deadline);

        vm.expectRevert(abi.encodeWithSelector(Seller.AnnualMintCapReached.selector, 60e18, 40e18));
        _submit(buyer, cost, 60e18, sig, authNonce, deadline);
    }

    function test_theCapRollsOverWithTheYear() public {
        _deployStack(0, 1_000e18, 42e6);
        _buyTokens(60e18);

        vm.warp(_now() + 366 days);

        assertEq(seller.mintAllowance(), lnds.totalSupply() / 10);
        _buyTokens(60e18);
        assertEq(seller.totalMinted(), 120e18);
    }

    function test_yearsSkippedWithoutAMintDoNotStackUp() public {
        _deployStack(0, 1_000e18, 42e6);
        uint256 opened = seller.mintYearStart();

        vm.warp(opened + 3 * 365 days + 100 days);
        _buyTokens(60e18);
        assertEq(seller.mintYearStart(), opened + 3 * 365 days, "on the grid, not at the mint");

        // One fresh cap for the year it landed in, not one per year that went by. The supply it
        // is read from carries the lost tokens parked in `_deployStack`.
        uint256 left = (1_000e18 + vault.LOST_TOKENS()) / 10 - 60e18;
        assertEq(seller.mintAllowance(), left);

        // A token over what is left. At this size the price rounds, so only the selector is
        // checked; the amount the sale priced is a hair off `amount`.
        uint256 amount = left + 1e18;
        uint256 deadline = _now() + 1 hours;
        bytes32 authNonce = _nextAuthNonce();
        uint256 cost = _costOf(amount);
        bytes memory sig = _sign(buyer, cost, left, authNonce, deadline);

        vm.expectPartialRevert(Seller.AnnualMintCapReached.selector);
        _submit(buyer, cost, left, sig, authNonce, deadline);
    }

    // ── Team purchases ──

    function _addTeam(address _wallet) internal {
        vm.prank(owner);
        seller.setTeamWallet(_wallet, true);
    }

    /// @dev Exact for whole tokens at this floor, so the payment is the floor weight and no more.
    function _fundTeam(address _wallet, uint256 _tokens) internal returns (uint256 cost) {
        cost = vault.floor() * _tokens / 1e18;
        vm.prank(owner);
        usdc3009.mint(_wallet, cost);
        vm.prank(_wallet);
        usdc3009.approve(address(seller), cost);
    }

    function _teamBuy(address _wallet, uint256 _tokens) internal {
        uint256 cost = _fundTeam(_wallet, _tokens);
        vm.prank(_wallet);
        seller.teamBuy(cost, _tokens);
    }

    function _nextTeamPeriod() internal {
        vm.warp((block.timestamp / seller.TEAM_PERIOD() + 1) * seller.TEAM_PERIOD());
    }

    function test_theTeamBuysAtTheFloorAndThePaymentAllBacksIt() public {
        address team = makeAddr("team");
        _addTeam(team);
        uint256 backingBefore = vault.backing();
        uint256 cost = _fundTeam(team, 500e18);

        vm.expectEmit(true, false, false, true, address(seller));
        emit Seller.TeamBought(team, 500e18, cost, FLOOR);
        vm.prank(team);
        seller.teamBuy(cost, 500e18);

        assertEq(lnds.balanceOf(team), 500e18);
        assertEq(vault.backing(), backingBefore + cost, "the whole payment");
        assertEq(usdc3009.balanceOf(sellerTreasury), 0, "no markup to split");
        assertEq(vault.floor(), FLOOR);
    }

    function testFuzz_aTeamPurchaseNeverLowersTheFloor(uint256 _usdc) public {
        address team = makeAddr("team");
        _addTeam(team);
        // From a single unit up to the period cap's worth.
        _usdc = bound(_usdc, 1, 10_500e6);

        vm.prank(owner);
        usdc3009.mint(team, _usdc);
        uint256 floorBefore = vault.floor();

        vm.startPrank(team);
        usdc3009.approve(address(seller), _usdc);
        seller.teamBuy(_usdc, 0);
        vm.stopPrank();

        assertGe(vault.floor(), floorBefore);
    }

    function test_onlyATeamWalletBuysAtTheFloor() public {
        vm.prank(buyer);
        vm.expectRevert(Seller.NotTeamWallet.selector);
        seller.teamBuy(2.1e6, 0);

        address team = makeAddr("team");
        _addTeam(team);
        _teamBuy(team, 100e18);

        vm.prank(attacker);
        vm.expectRevert();
        seller.setTeamWallet(team, false);

        vm.prank(owner);
        vm.expectEmit(true, false, false, true, address(seller));
        emit Seller.TeamWalletSet(team, false);
        seller.setTeamWallet(team, false);

        vm.prank(team);
        vm.expectRevert(Seller.NotTeamWallet.selector);
        seller.teamBuy(2.1e6, 0);
    }

    function test_aFrozenTeamWalletIsRefused() public {
        address team = makeAddr("team");
        _addTeam(team);
        vm.prank(team);
        managerRegistry.freeze(team);

        vm.prank(team);
        vm.expectRevert(Seller.AccountFrozen.selector);
        seller.teamBuy(2.1e6, 0);
    }

    function test_aReplacedTeamWalletIsRefused() public {
        address team = makeAddr("team");
        _addTeam(team);
        vm.prank(owner);
        managerRegistry.setInvestorClaimAddress(team, makeAddr("recovery"));

        vm.prank(team);
        vm.expectRevert(Seller.AccountCompromised.selector);
        seller.teamBuy(2.1e6, 0);
    }

    function test_fewerTokensThanTheTeamAskedForReverts() public {
        address team = makeAddr("team");
        _addTeam(team);
        uint256 cost = _fundTeam(team, 100e18);

        vm.prank(team);
        vm.expectRevert(abi.encodeWithSelector(Seller.TooFewTokens.selector, 100e18, 100e18 + 1));
        seller.teamBuy(cost, 100e18 + 1);
    }

    function test_thePeriodCapIsSharedByEveryTeamWallet() public {
        _deployStack(20_000_000e18, IN_WALLETS, BACKING);
        address first = makeAddr("team one");
        address second = makeAddr("team two");
        _addTeam(first);
        _addTeam(second);

        _teamBuy(first, 300_000e18);
        _teamBuy(second, 200_000e18);

        (uint256 thisPeriod, uint256 total) = seller.teamAllowance();
        assertEq(thisPeriod, 0);
        assertEq(total, 11_500_000e18);

        uint256 cost = _fundTeam(first, 1e18);
        vm.prank(first);
        vm.expectRevert(abi.encodeWithSelector(Seller.TeamCapReached.selector, 1e18, 0));
        seller.teamBuy(cost, 0);
    }

    function test_thePeriodCapComesBackButDoesNotCarryOver() public {
        _deployStack(20_000_000e18, IN_WALLETS, BACKING);
        address team = makeAddr("team");
        _addTeam(team);

        _teamBuy(team, 200_000e18);
        (uint256 thisPeriod, uint256 total) = seller.teamAllowance();
        assertEq(thisPeriod, 300_000e18);
        assertEq(total, 11_800_000e18);

        // Three periods on, with no purchase in between: one period's worth, not three.
        _nextTeamPeriod();
        _nextTeamPeriod();
        _nextTeamPeriod();
        (thisPeriod, total) = seller.teamAllowance();
        assertEq(thisPeriod, 500_000e18);
        assertEq(total, 11_800_000e18);

        _teamBuy(team, 500_000e18);
        (thisPeriod,) = seller.teamAllowance();
        assertEq(thisPeriod, 0);
    }

    function test_theTotalCapIsTwelveMillion() public {
        _deployStack(20_000_000e18, IN_WALLETS, BACKING);
        address team = makeAddr("team");
        _addTeam(team);

        for (uint256 i; i < 24; ++i) {
            _teamBuy(team, 500_000e18);
            _nextTeamPeriod();
        }

        (uint256 thisPeriod, uint256 total) = seller.teamAllowance();
        assertEq(thisPeriod, 0, "a fresh period does not reopen a spent total");
        assertEq(total, 0);

        uint256 cost = _fundTeam(team, 1e18);
        vm.prank(team);
        vm.expectRevert(abi.encodeWithSelector(Seller.TeamCapReached.selector, 1e18, 0));
        seller.teamBuy(cost, 0);
    }
}
