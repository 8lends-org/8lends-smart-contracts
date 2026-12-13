import { expect } from "chai";
import { ethers, upgrades } from "hardhat";
import { loadFixture, time } from "@nomicfoundation/hardhat-network-helpers";
import { HardhatEthersSigner } from "@nomicfoundation/hardhat-ethers/signers";
import { parseUnits } from "ethers";
import { FixedRateIrm, Lending8, ManagerRegistry, MockOracle, USDC, WBTC } from "../../typechain-types";

const WAD = 10n ** 18n;
const ONE_USDC = 10n ** 6n;
const PRICE_DECIMALS = 8;

/** WBTC price ~$67,000 in oracle scale (8 decimals). */
const WBTC_PRICE_USD = 67_000n * 10n ** BigInt(PRICE_DECIMALS);
/** USDC price $1 in oracle scale. */
const USDC_PRICE_USD = 1n * 10n ** BigInt(PRICE_DECIMALS);
/** LLTV 80%. */
const LLTV_80 = (80n * WAD) / 100n;

type MarketParams = {
  loanToken: string;
  collateralToken: string;
  irm: string;
  lltv: bigint;
};

function buildMarketId(mp: MarketParams): string {
  return ethers.keccak256(
    ethers.AbiCoder.defaultAbiCoder().encode(
      ["address", "address", "address", "uint256"],
      [mp.loanToken, mp.collateralToken, mp.irm, mp.lltv]
    )
  );
}

async function deployLending8Fixture(): Promise<{
  lending8: Lending8;
  registry: ManagerRegistry;
  fixedRateIrm: FixedRateIrm;
  oracle: MockOracle;
  usdc: USDC;
  wbtc: WBTC;
  marketParams: MarketParams;
  owner: HardhatEthersSigner;
  user: HardhatEthersSigner;
}> {
  const [owner, user] = await ethers.getSigners();

  const Lending8Factory = await ethers.getContractFactory("Lending8", owner);
  const lending8Proxy = await upgrades.deployProxy(Lending8Factory, [owner.address], {
    kind: "uups",
    initializer: "initialize",
  });
  const lending8 = await ethers.getContractAt("Lending8", await lending8Proxy.getAddress());

  const FixedRateIrmFactory = await ethers.getContractFactory("FixedRateIrm", owner);
  const fixedRateIrm = await FixedRateIrmFactory.deploy();

  const MockOracleFactory = await ethers.getContractFactory("MockOracle", owner);
  const oracle = await MockOracleFactory.deploy();

  const USDCFactory = await ethers.getContractFactory("USDC", owner);
  const usdcProxy = await upgrades.deployProxy(
    USDCFactory,
    [owner.address, "Test USDC", "USDC", 6],
    { kind: "uups", initializer: "initialize" }
  );
  const usdc = await ethers.getContractAt("USDC", await usdcProxy.getAddress()) as USDC;

  const WBTCFactory = await ethers.getContractFactory("WBTC", owner);
  const wbtcProxy = await upgrades.deployProxy(
    WBTCFactory,
    [owner.address, "Wrapped BTC", "WBTC", 8],
    { kind: "uups", initializer: "initialize" }
  );
  const wbtc = await ethers.getContractAt("WBTC", await wbtcProxy.getAddress()) as WBTC;

  const registry = (await upgrades.deployProxy(await ethers.getContractFactory("ManagerRegistry", owner), [], {
    kind: "uups",
  })) as unknown as ManagerRegistry;
  await lending8.setManagerRegistry(await registry.getAddress());

  await lending8.enableIrm(await fixedRateIrm.getAddress());
  await lending8.enableLltv(LLTV_80);
  await lending8.setOracle(await oracle.getAddress());
  await oracle.setPrice(await usdc.getAddress(), USDC_PRICE_USD);
  await oracle.setPrice(await wbtc.getAddress(), WBTC_PRICE_USD);

  // 5% APY, rate per second: WAD * 0.05 / (365 * 24 * 3600)
  const SECONDS_PER_YEAR = 365n * 24n * 3600n;
  const borrowRate = (5n * WAD) / 100n / SECONDS_PER_YEAR;
  const marketParams: MarketParams = {
    loanToken: await usdc.getAddress(),
    collateralToken: await wbtc.getAddress(),
    irm: await fixedRateIrm.getAddress(),
    lltv: LLTV_80,
  };
  await fixedRateIrm.setBorrowRate(buildMarketId(marketParams), borrowRate);
  await lending8.createMarket(marketParams);

  await usdc.connect(owner).transfer(await user.getAddress(), parseUnits("100000", 6));
  await wbtc.connect(owner).transfer(await user.getAddress(), parseUnits("1", 8));

  return {
    lending8,
    registry,
    fixedRateIrm,
    oracle,
    usdc,
    wbtc,
    marketParams,
    owner,
    user,
  };
}

describe("Lending8", function () {
  describe("deploy and setup", function () {
    it("should deploy Lending8, Oracle, tokens and create market", async function () {
      const { lending8, oracle, usdc, wbtc } = await loadFixture(deployLending8Fixture);
      expect(await lending8.oracle()).to.equal(await oracle.getAddress());
      expect(await usdc.decimals()).to.equal(6);
      expect(await wbtc.decimals()).to.equal(8);
    });
  });

  describe("supply", function () {
    it("should supply USDC to market", async function () {
      const { lending8, usdc, marketParams, user } = await loadFixture(deployLending8Fixture);
      const supplyAmount = parseUnits("10000", 6);
      await usdc.connect(user).approve(await lending8.getAddress(), supplyAmount);
      await lending8
        .connect(user)
        .supply(marketParams, supplyAmount, 0n, await user.getAddress(), "0x");
      const pos = await lending8.position(buildMarketId(marketParams), await user.getAddress());
      expect(pos.supplyShares).to.be.gt(0);
    });
  });

  describe("supplyCollateral and borrow (decimals fix)", function () {
    it("should supply collateral and borrow within correct maxBorrow (WBTC 8d, USDC 6d)", async function () {
      const { lending8, usdc, wbtc, marketParams, user } = await loadFixture(deployLending8Fixture);

      await usdc.connect(user).approve(await lending8.getAddress(), parseUnits("10000", 6));
      await lending8.connect(user).supply(marketParams, parseUnits("10000", 6), 0n, user.address, "0x");

      const collateralAmount = parseUnits("0.001", 8);
      await wbtc.connect(user).approve(await lending8.getAddress(), collateralAmount);
      await lending8.connect(user).supplyCollateral(marketParams, collateralAmount, user.address, "0x");

      const expectedMaxBorrowUsd = 67_000 * 0.001 * 0.8;
      const expectedMaxBorrowRaw = BigInt(Math.floor(expectedMaxBorrowUsd * 1e6));
      const borrowAmount = expectedMaxBorrowRaw - 1n;

      const balanceBefore = await usdc.balanceOf(user.address);
      await lending8.connect(user).borrow(marketParams, borrowAmount, 0n, user.address, user.address);
      const balanceAfter = await usdc.balanceOf(user.address);
      const borrowed = balanceAfter - balanceBefore;

      expect(borrowed).to.be.gte(parseUnits("53", 6));
      expect(borrowed).to.be.lte(parseUnits("54", 6));
    });

    it("should revert when borrowing more than maxBorrow (overcollateralization)", async function () {
      const { lending8, usdc, wbtc, marketParams, user } = await loadFixture(deployLending8Fixture);

      await usdc.connect(user).approve(await lending8.getAddress(), parseUnits("100000", 6));
      await lending8.connect(user).supply(marketParams, parseUnits("100000", 6), 0n, user.address, "0x");

      const collateralAmount = parseUnits("0.001", 8);
      await wbtc.connect(user).approve(await lending8.getAddress(), collateralAmount);
      await lending8.connect(user).supplyCollateral(marketParams, collateralAmount, user.address, "0x");

      const overBorrow = parseUnits("100", 6);
      await expect(
        lending8.connect(user).borrow(marketParams, overBorrow, 0n, user.address, user.address)
      ).to.be.revertedWith("insufficient collateral");
    });
  });

  describe("repay and withdrawCollateral", function () {
    it("should repay and withdraw collateral", async function () {
      const { lending8, usdc, wbtc, marketParams, user } = await loadFixture(deployLending8Fixture);

      await usdc.connect(user).approve(await lending8.getAddress(), parseUnits("100000", 6));
      await lending8.connect(user).supply(marketParams, parseUnits("10000", 6), 0n, user.address, "0x");

      const collateralAmount = parseUnits("0.001", 8);
      await wbtc.connect(user).approve(await lending8.getAddress(), collateralAmount);
      await lending8.connect(user).supplyCollateral(marketParams, collateralAmount, user.address, "0x");

      const borrowAmount = parseUnits("50", 6);
      await lending8.connect(user).borrow(marketParams, borrowAmount, 0n, user.address, user.address);

      await usdc.connect(user).approve(await lending8.getAddress(), borrowAmount);
      await lending8.connect(user).repay(marketParams, borrowAmount, 0n, user.address, "0x");

      const wbtcBefore = await wbtc.balanceOf(user.address);
      await lending8.connect(user).withdrawCollateral(marketParams, collateralAmount, user.address, user.address);
      const wbtcAfter = await wbtc.balanceOf(user.address);
      expect(wbtcAfter - wbtcBefore).to.equal(collateralAmount);
    });
  });

  describe("liquidation guard", function () {
    // The only FlashLiquidator case that cannot live in Foundry: "position is healthy" is raised by
    // Lending8 itself, and every Foundry suite drives FlashLiquidator through a mock that does not
    // model position health. Everything else about FlashLiquidator is covered in
    // test/foundry/unit/FlashLiquidator*.t.sol against the real contract logic.
    it("a healthy position cannot be liquidated", async function () {
      const { lending8, usdc, wbtc, marketParams, owner, user } = await loadFixture(deployLending8Fixture);

      await usdc.connect(user).approve(await lending8.getAddress(), parseUnits("100000", 6));
      await lending8.connect(user).supply(marketParams, parseUnits("10000", 6), 0n, user.address, "0x");

      const collateralAmount = parseUnits("0.001", 8);
      await wbtc.connect(user).approve(await lending8.getAddress(), collateralAmount);
      await lending8.connect(user).supplyCollateral(marketParams, collateralAmount, user.address, "0x");

      // 50 USDC against a 53.6 USDC limit, so the position stays well inside LLTV
      await lending8.connect(user).borrow(marketParams, parseUnits("50", 6), 0n, user.address, user.address);

      const FlashLiquidatorFactory = await ethers.getContractFactory("FlashLiquidator", owner);
      const flashLiqProxy = await upgrades.deployProxy(
        FlashLiquidatorFactory,
        [await lending8.getAddress(), owner.address, ethers.ZeroAddress],
        { kind: "uups", initializer: "initialize" }
      );
      const flashLiq = await ethers.getContractAt("FlashLiquidator", await flashLiqProxy.getAddress());

      // Funded, so the call gets past the own-balance check and actually reaches Lending8
      await usdc.connect(owner).transfer(await flashLiq.getAddress(), parseUnits("1000", 6));

      await expect(
        flashLiq.liquidate(buildMarketId(marketParams), user.address, parseUnits("10", 6))
      ).to.be.revertedWith("position is healthy");
    });
  });

  describe("withdrawFee", function () {
    async function feeFixture() {
      const f = await deployLending8Fixture();
      const { lending8, registry, usdc, wbtc, marketParams, user } = f;
      const [, , admin, stranger, treasury] = await ethers.getSigners();

      await registry.setAdminStatus(admin.address, true);
      await lending8.setFeeRecipient(treasury.address);
      await lending8.setFee(marketParams, (10n * WAD) / 100n);

      await usdc.connect(user).approve(await lending8.getAddress(), parseUnits("100000", 6));
      await lending8.connect(user).supply(marketParams, parseUnits("10000", 6), 0n, user.address, "0x");
      await wbtc.connect(user).approve(await lending8.getAddress(), parseUnits("1", 8));
      await lending8.connect(user).supplyCollateral(marketParams, parseUnits("1", 8), user.address, "0x");
      await lending8.connect(user).borrow(marketParams, parseUnits("5000", 6), 0n, user.address, user.address);

      await time.increase(365 * 24 * 3600);
      return { ...f, admin, stranger, treasury, marketId: buildMarketId(marketParams) };
    }

    it("admin pulls the whole fee position to feeRecipient", async function () {
      const { lending8, usdc, marketParams, admin, treasury, marketId } = await loadFixture(feeFixture);

      await lending8.connect(admin).withdrawFee(marketParams);

      // 5% on 5000 USDC for a year is ~256 USDC of interest (continuously compounded), 10% of it is the fee.
      const received = await usdc.balanceOf(treasury.address);
      expect(received).to.be.gt(parseUnits("25", 6));
      expect(received).to.be.lt(parseUnits("26", 6));
      expect((await lending8.position(marketId, treasury.address)).supplyShares).to.equal(0n);
      expect(await usdc.balanceOf(admin.address)).to.equal(0n);
    });

    it("owner may call it too; a second call returns zeros", async function () {
      const { lending8, marketParams, owner } = await loadFixture(feeFixture);
      await lending8.connect(owner).withdrawFee(marketParams);
      const [assets, shares] = await lending8.connect(owner).withdrawFee.staticCall(marketParams);
      expect(assets).to.equal(0n);
      expect(shares).to.equal(0n);
    });

    it("anyone else is refused", async function () {
      const { lending8, marketParams, stranger, user } = await loadFixture(feeFixture);
      await expect(lending8.connect(stranger).withdrawFee(marketParams)).to.be.revertedWith("unauthorized");
      await expect(lending8.connect(user).withdrawFee(marketParams)).to.be.revertedWith("unauthorized");
    });

    it("is capped by market liquidity", async function () {
      const { lending8, usdc, marketParams, admin, treasury, user, marketId } = await loadFixture(feeFixture);
      // The supplier leaves; only about 5 USDC of free liquidity stay in the market.
      const maxOut = await lending8.maxWithdraw(marketId, user.address);
      await lending8.connect(user).withdraw(marketParams, maxOut - parseUnits("5", 6), 0n, user.address, user.address);

      await lending8.connect(admin).withdrawFee(marketParams);

      const m = await lending8.market(marketId);
      expect(m.totalSupplyAssets).to.equal(m.totalBorrowAssets);
      const received = await usdc.balanceOf(treasury.address);
      expect(received).to.be.gt(0n);
      expect(received).to.be.lte(parseUnits("5", 6) + 1n);
      expect((await lending8.position(marketId, treasury.address)).supplyShares).to.be.gt(0n);
    });
  });

  describe("fee recipient and registry settings", function () {
    it("initializer makes the owner the fee recipient", async function () {
      const { lending8, owner } = await loadFixture(deployLending8Fixture);
      expect(await lending8.feeRecipient()).to.equal(owner.address);
    });

    it("setFeeRecipient rejects zero", async function () {
      const { lending8 } = await loadFixture(deployLending8Fixture);
      await expect(lending8.setFeeRecipient(ethers.ZeroAddress)).to.be.revertedWith("zero address");
    });

    it("setManagerRegistry is owner-only and rejects zero", async function () {
      const { lending8, user } = await loadFixture(deployLending8Fixture);
      await expect(lending8.connect(user).setManagerRegistry(user.address)).to.be.reverted;
      await expect(lending8.setManagerRegistry(ethers.ZeroAddress)).to.be.revertedWith("zero address");
    });
  });
  describe("position access through the ManagerRegistry", function () {
    // user (A) supplies 10 000 USDC, posts 0.01 WBTC (~670 USDC) and borrows 300 USDC; delegate was authorized by A
    // before anything happened to A.
    async function registryFixture() {
      const f = await deployLending8Fixture();
      const { lending8, registry, usdc, wbtc, marketParams, user } = f;
      const [, , support, recovery, delegate, stranger] = await ethers.getSigners();

      await registry.setSupportStatus(support.address, true);

      await usdc.connect(user).approve(await lending8.getAddress(), ethers.MaxUint256);
      await lending8.connect(user).supply(marketParams, parseUnits("10000", 6), 0n, user.address, "0x");
      await wbtc.connect(user).approve(await lending8.getAddress(), ethers.MaxUint256);
      await lending8.connect(user).supplyCollateral(marketParams, parseUnits("0.01", 8), user.address, "0x");
      await lending8.connect(user).borrow(marketParams, parseUnits("300", 6), 0n, user.address, user.address);
      await lending8.connect(user).setAuthorization(delegate.address, true);
      for (const s of [delegate, recovery, stranger]) {
        await wbtc.connect(f.owner).transfer(s.address, parseUnits("0.01", 8));
        await wbtc.connect(s).approve(await lending8.getAddress(), ethers.MaxUint256);
      }

      return { ...f, support, recovery, delegate, stranger, marketId: buildMarketId(marketParams) };
    }

    type Ctx = Awaited<ReturnType<typeof registryFixture>>;
    const SMALL_WBTC = parseUnits("0.0001", 8);

    // The calls gated by authorization, each acting on A's position and paying the caller.
    function gated(ctx: Ctx, caller: HardhatEthersSigner) {
      const { lending8, marketParams, user } = ctx;
      const l = lending8.connect(caller);
      return {
        withdraw: () => l.withdraw(marketParams, ONE_USDC, 0n, user.address, caller.address),
        borrow: () => l.borrow(marketParams, ONE_USDC, 0n, user.address, caller.address),
        withdrawCollateral: () => l.withdrawCollateral(marketParams, SMALL_WBTC, user.address, caller.address),
        // Collateral comes from the caller, the loan is charged to A.
        supplyCollateralAndBorrowLoan: () =>
          l.supplyCollateralAndBorrowLoan(marketParams, SMALL_WBTC, ONE_USDC, 0n, user.address, caller.address, "0x"),
      };
    }

    async function expectAll(ctx: Ctx, caller: HardhatEthersSigner, allowed: boolean) {
      for (const [name, call] of Object.entries(gated(ctx, caller))) {
        if (allowed) await expect(call(), name).not.to.be.reverted;
        else await expect(call(), name).to.be.revertedWith("unauthorized");
      }
    }

    it("nothing flagged: owner and delegate act as before", async function () {
      const ctx = await loadFixture(registryFixture);
      await expectAll(ctx, ctx.user, true);
      await expectAll(ctx, ctx.delegate, true);
      await expectAll(ctx, ctx.stranger, false);
    });

    it("frozen by support: refused to the owner and the delegate", async function () {
      const ctx = await loadFixture(registryFixture);
      await ctx.registry.connect(ctx.support).freeze(ctx.user.address);
      await expectAll(ctx, ctx.user, false);
      await expectAll(ctx, ctx.delegate, false);
    });

    it("frozen by the user themself: refused as well", async function () {
      const ctx = await loadFixture(registryFixture);
      await ctx.registry.connect(ctx.user).freeze(ctx.user.address);
      await expectAll(ctx, ctx.user, false);
      await expectAll(ctx, ctx.delegate, false);
    });

    it("recovery address assigned: only it manages the position, from the same transaction on", async function () {
      const ctx = await loadFixture(registryFixture);
      const { registry, support, user, recovery, delegate, stranger } = ctx;
      await registry.connect(support).freeze(user.address);
      await registry.setInvestorClaimAddress(user.address, recovery.address);

      await expectAll(ctx, user, false);
      await expectAll(ctx, delegate, false);
      await expectAll(ctx, stranger, false);
      await expectAll(ctx, recovery, true);
    });

    it("recovery address withdraws the whole supply by shares", async function () {
      const ctx = await loadFixture(registryFixture);
      const { lending8, registry, usdc, marketParams, owner, user, recovery, marketId } = ctx;
      await registry.setInvestorClaimAddress(user.address, recovery.address);
      // A's own loan is drawn from this supply; clear it so the whole supply is free.
      const debtShares = (await lending8.position(marketId, user.address)).borrowShares;
      await usdc.connect(owner).approve(await lending8.getAddress(), ethers.MaxUint256);
      await lending8.connect(owner).repay(marketParams, 0n, debtShares, user.address, "0x");

      const shares = (await lending8.position(marketId, user.address)).supplyShares;
      const before = await usdc.balanceOf(recovery.address);
      await lending8.connect(recovery).withdraw(marketParams, 0n, shares, user.address, recovery.address);

      expect((await lending8.position(marketId, user.address)).supplyShares).to.equal(0n);
      expect(await usdc.balanceOf(recovery.address)).to.be.gt(before + parseUnits("9999", 6));
    });

    it("a frozen recovery address is refused too", async function () {
      const ctx = await loadFixture(registryFixture);
      const { registry, support, user, recovery } = ctx;
      await registry.setInvestorClaimAddress(user.address, recovery.address);
      await registry.connect(support).freeze(recovery.address);
      await expectAll(ctx, recovery, false);
    });

    it("supply, supplyCollateral and repay on behalf of a frozen address pass from anyone", async function () {
      const ctx = await loadFixture(registryFixture);
      const { lending8, registry, support, usdc, wbtc, marketParams, owner, user } = ctx;
      await registry.connect(support).freeze(user.address);

      await usdc.connect(owner).approve(await lending8.getAddress(), ethers.MaxUint256);
      await wbtc.connect(owner).approve(await lending8.getAddress(), ethers.MaxUint256);
      await lending8.connect(owner).supply(marketParams, ONE_USDC, 0n, user.address, "0x");
      await lending8.connect(owner).supplyCollateral(marketParams, SMALL_WBTC, user.address, "0x");
      await lending8.connect(owner).repay(marketParams, ONE_USDC, 0n, user.address, "0x");
    });

    for (const flag of ["frozen", "superseded"] as const) {
      it(`a ${flag} borrower can still be liquidated`, async function () {
        const ctx = await loadFixture(registryFixture);
        const { lending8, registry, support, oracle, usdc, wbtc, marketParams, owner, user, recovery } = ctx;
        if (flag === "frozen") await registry.connect(support).freeze(user.address);
        else await registry.setInvestorClaimAddress(user.address, recovery.address);

        // 0.01 WBTC at 30 000 USD is 300 USDC of collateral against 300 USDC of debt: far past the 80% LLTV.
        await oracle.setPrice(await wbtc.getAddress(), 30_000n * 10n ** BigInt(PRICE_DECIMALS));
        await usdc.connect(owner).approve(await lending8.getAddress(), ethers.MaxUint256);
        await expect(lending8.connect(owner).liquidate(marketParams, user.address, SMALL_WBTC, 0n, "0x")).not.to.be
          .reverted;
      });
    }

    it("without a registry the gated calls revert", async function () {
      const { lending8, usdc, marketParams, user } = await loadFixture(deployLending8Fixture);
      await usdc.connect(user).approve(await lending8.getAddress(), ethers.MaxUint256);
      await lending8.connect(user).supply(marketParams, parseUnits("100", 6), 0n, user.address, "0x");

      // Slot 10 is managerRegistry; zeroing it gives the state of a proxy whose registry was never set.
      const slot = ethers.toBeHex(10, 32);
      await ethers.provider.send("hardhat_setStorageAt", [await lending8.getAddress(), slot, ethers.ZeroHash]);
      expect(await lending8.managerRegistry()).to.equal(ethers.ZeroAddress);
      await expect(lending8.connect(user).withdraw(marketParams, ONE_USDC, 0n, user.address, user.address)).to.be
        .reverted;
    });
  });
  describe("oracle handling", function () {
    async function borrowerFixture() {
      const f = await deployLending8Fixture();
      const { lending8, usdc, wbtc, marketParams, user } = f;
      await usdc.connect(user).approve(await lending8.getAddress(), ethers.MaxUint256);
      await wbtc.connect(user).approve(await lending8.getAddress(), ethers.MaxUint256);
      await lending8.connect(user).supply(marketParams, parseUnits("10000", 6), 0n, user.address, "0x");
      await lending8.connect(user).supplyCollateral(marketParams, parseUnits("0.01", 8), user.address, "0x");
      await lending8.connect(user).borrow(marketParams, parseUnits("300", 6), 0n, user.address, user.address);
      return f;
    }

    it("two collateral prices apart: borrowing uses the lower, liquidation the middle", async function () {
      const { lending8, oracle, usdc, wbtc, marketParams, owner, user } = await loadFixture(borrowerFixture);
      const wbtcAddr = await wbtc.getAddress();
      // 0.01 WBTC posted, 300 USDC borrowed; at 80% LLTV the position breaks below 37 500 USD per BTC.
      await oracle.setPrice(wbtcAddr, 40_000n * 10n ** BigInt(PRICE_DECIMALS));
      await oracle.setSecondPrice(wbtcAddr, 36_000n * 10n ** BigInt(PRICE_DECIMALS));

      // Lower price: underwater, so no more borrowing and no collateral out.
      await expect(
        lending8.connect(user).borrow(marketParams, ONE_USDC, 0n, user.address, user.address)
      ).to.be.revertedWith("insufficient collateral");
      const [isHealthy] = await lending8.health(marketParams, user.address);
      expect(isHealthy).to.equal(false);

      // Middle at 38 000: still healthy, so it cannot be liquidated.
      await usdc.connect(owner).approve(await lending8.getAddress(), ethers.MaxUint256);
      await expect(
        lending8.connect(owner).liquidate(marketParams, user.address, 100n, 0n, "0x")
      ).to.be.revertedWith("position is healthy");

      // Middle at 37 000 while the higher price still clears the line: liquidation goes through.
      await oracle.setSecondPrice(wbtcAddr, 34_000n * 10n ** BigInt(PRICE_DECIMALS));
      await expect(lending8.connect(owner).liquidate(marketParams, user.address, 100n, 0n, "0x")).not.to.be.reverted;
    });

    it("setOracle rejects zero", async function () {
      const { lending8 } = await loadFixture(deployLending8Fixture);
      await expect(lending8.setOracle(ethers.ZeroAddress)).to.be.revertedWith("zero address");
    });

    it("health reports the debt with interest accrued since the last update", async function () {
      const { lending8, marketParams, user } = await loadFixture(borrowerFixture);
      const marketId = buildMarketId(marketParams);
      await time.increase(30 * 24 * 3600);

      const [, , borrowed] = await lending8.health(marketParams, user.address);
      const stored = (await lending8.market(marketId)).totalBorrowAssets;
      expect(borrowed).to.be.gt(stored);
    });

    it("while the sequencer is not ready: borrow, collateral withdrawal and liquidation wait; top-up and repay pass", async function () {
      const { lending8, oracle, usdc, marketParams, owner, user } = await loadFixture(borrowerFixture);
      await oracle.setSequencerDown(true);

      await expect(
        lending8.connect(user).borrow(marketParams, ONE_USDC, 0n, user.address, user.address)
      ).to.be.revertedWith("sequencer not ready");
      await expect(
        lending8.connect(user).withdrawCollateral(marketParams, 100n, user.address, user.address)
      ).to.be.revertedWith("sequencer not ready");
      await usdc.connect(owner).approve(await lending8.getAddress(), ethers.MaxUint256);
      await expect(
        lending8.connect(owner).liquidate(marketParams, user.address, 100n, 0n, "0x")
      ).to.be.revertedWith("sequencer not ready");

      await lending8.connect(user).supplyCollateral(marketParams, 100n, user.address, "0x");
      await lending8.connect(user).repay(marketParams, ONE_USDC, 0n, user.address, "0x");
    });
  });
});
