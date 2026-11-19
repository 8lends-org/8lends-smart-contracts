import dotenv from "dotenv";
import hre, { ethers } from "hardhat";
import { upgrades } from "hardhat";
import * as readline from "readline";
import { loadConfig, saveConfig, saveDeployment } from "./utils/config";
import { describeDeployment, immutablesOf, printDeploymentRecord, verifyOnExplorer } from "./utils/provenance";

import { requireRealNetwork } from "./utils/network-guard";

dotenv.config();

function askConfirm(question: string): Promise<boolean> {
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  return new Promise((resolve) => {
    rl.question(question, (answer) => {
      rl.close();
      const normalized = answer.trim().toLowerCase();
      resolve(normalized === "yes" || normalized === "y");
    });
  });
}

type Config = Record<string, string>;

type DeployDescriptor = {
  useProxy: boolean;
  initializer?: string;
  getProxyArgs?: (config: Config, owner: string) => unknown[];
  getConstructorArgs?: (config: Config) => unknown[];
  configKey: string;
  configKeyImpl?: string;
};

const DEPLOY_DESCRIPTORS: Record<string, DeployDescriptor> = {
  WETH: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (_config, owner) => [owner, "Test WETH", "WETH", 18],
    configKey: "WETH",
    configKeyImpl: "WETH_impl",
  },
  WBTC: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (_config, owner) => [owner, "Test WBTC", "WBTC", 8],
    configKey: "WBTC",
    configKeyImpl: "WBTC_impl",
  },
  USDC: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (_config, owner) => [owner, "Test USDC", "USDC", 6],
    configKey: "USDC",
    configKeyImpl: "USDC_impl",
  },
  Treasury: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: () => [],
    configKey: "Treasury",
    configKeyImpl: "Treasury_impl",
  },
  TreasuryLending: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: () => [],
    configKey: "TreasuryLending",
    configKeyImpl: "TreasuryLending_impl",
  },
  TreasurySales: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: () => [],
    configKey: "TreasurySales",
    configKeyImpl: "TreasurySales_impl",
  },
  Lending8: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (_config, owner) => [owner],
    configKey: "Lending8",
    configKeyImpl: "Lending8_impl",
  },
  Oracle: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (_config, owner) => [owner],
    configKey: "Oracle",
    configKeyImpl: "Oracle_impl",
  },
  ManagerRegistry: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: () => [],
    configKey: "ManagerRegistry",
    configKeyImpl: "ManagerRegistry_impl",
  },
  Fundraise: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config, _owner) => {
      const trustedSignerKey = process.env.TRUSTED_SIGNER_PRIVATE_KEY;
      if (!trustedSignerKey) throw new Error("TRUSTED_SIGNER_PRIVATE_KEY not set");
      const trustedSigner = new ethers.Wallet(trustedSignerKey, ethers.provider);
      if (!config.Treasury || !config.ManagerRegistry || !config.RewardSystem) {
        throw new Error("Treasury, ManagerRegistry, RewardSystem required in config");
      }
      return [config.Treasury, config.ManagerRegistry, trustedSigner.address, config.RewardSystem];
    },
    configKey: "Fundraise",
    configKeyImpl: "Fundraise_impl",
  },
  RewardSystem: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.Token || !config.USDC || !config.uniswapV2Router) {
        throw new Error("ManagerRegistry, token, USDC, uniswapV2Router required in config");
      }
      return [config.ManagerRegistry, config.Token, config.USDC, config.uniswapV2Router];
    },
    configKey: "RewardSystem",
    configKeyImpl: "RewardSystem_impl",
  },
  Rewards2: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.Token || !config.USDC || !config.uniswapV2Router) {
        throw new Error("ManagerRegistry, token, USDC, uniswapV2Router required in config");
      }
      return [config.ManagerRegistry, config.Token, config.USDC, config.uniswapV2Router];
    },
    configKey: "Rewards2",
    configKeyImpl: "Rewards2_impl",
  },
  Market: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry) throw new Error("ManagerRegistry required in config");
      return [config.ManagerRegistry];
    },
    configKey: "Market",
    configKeyImpl: "Market_impl",
  },
  LimitedSeller: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (
        !config.Fundraise ||
        !config.ManagerRegistry ||
        !config.uniswapV2Router ||
        !config.USDC ||
        !config.Token
      ) {
        console.log("Fundraise:", config.Fundraise);
        console.log("ManagerRegistry:", config.ManagerRegistry);
        console.log("uniswapV2Router:", config.uniswapV2Router);
        console.log("USDC:", config.USDC);
        console.log("token:", config.Token);
        throw new Error(
          "Fundraise, ManagerRegistry, uniswapV2Router, USDC, token required in config"
        );
      }
      const percent = process.env.LIMITED_SELLER_PERCENT ?? "60000"; // 6% in 1e6 basis points
      return [
        config.Fundraise,
        config.uniswapV2Router,
        config.USDC,
        config.Token,
        percent,
        config.ManagerRegistry,
      ];
    },
    configKey: "LimitedSeller",
    configKeyImpl: "LimitedSeller_impl",
  },
  Buyback: {
    useProxy: true,
    initializer: "initialize",
    // Deployed closed. A zero price makes sell() revert, so the contract can be funded and marked
    // as a pool days ahead of the exchange window; BUYBACK_PRICE opens it at deploy, setPrice any
    // time after. A default price here would turn into a live offer the moment the mark lands.
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.Token || !config.USDC) {
        throw new Error("ManagerRegistry, token, USDC required in config");
      }
      const price = process.env.BUYBACK_PRICE?.trim() || "0";
      if (!/^\d+$/.test(price)) {
        throw new Error(
          `BUYBACK_PRICE="${price}" is not a non-negative integer in USDC's 6 decimals ` +
            `(20000 = $0.02 per token; 0 leaves the buyback closed).`
        );
      }
      console.log("Buyback price:", price === "0" ? "0 (closed, open it with setPrice)" : price);
      return [config.ManagerRegistry, config.Token, config.USDC, price];
    },
    configKey: "Buyback",
    configKeyImpl: "Buyback_impl",
  },
  // ── vault and seller ───────────────────────────────────────────────────────
  //
  // Deploy order: TreasurySales -> Vault -> SupplyReserve -> Seller. Seller is initialised with
  // the other three, so it goes last. Wiring, ownership and the Fundraise upgrade are separate
  // owner calls, not part of these deploys.

  Vault: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      const needed = ["Token", "USDC", "ManagerRegistry", "Fundraise"];
      const missing = needed.filter((k) => !config[k]);
      if (missing.length > 0) throw new Error(`Missing in config: ${missing.join(", ")}`);
      // The Fundraise proxy, not its implementation: sellFor accepts only this caller.
      return [config.Token, config.USDC, config.ManagerRegistry, config.Fundraise];
    },
    configKey: "Vault",
    configKeyImpl: "Vault_impl",
  },
  // Not upgradeable and the token is immutable. A wrong deploy is fixed by a new reserve and
  // pulling the inventory into it, so check the token address before confirming.
  SupplyReserve: {
    useProxy: false,
    getConstructorArgs: (config) => {
      if (!config.Token) throw new Error("Token required in config");
      return [config.Token];
    },
    configKey: "SupplyReserve",
  },
  // The signer and the multiplier are launch parameters to be approved, so neither has a default:
  // a placeholder here would become the live price or the live purchase key.
  Seller: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      const needed = ["ManagerRegistry", "Token", "USDC", "Vault", "SupplyReserve", "TreasurySales"];
      const missing = needed.filter((k) => !config[k]);
      if (missing.length > 0) {
        throw new Error(`Missing in config: ${missing.join(", ")} (deploy TreasurySales, Vault, SupplyReserve first)`);
      }

      const signer = process.env.SELLER_TRUSTED_SIGNER?.trim();
      if (!signer || !ethers.isAddress(signer)) {
        throw new Error(`SELLER_TRUSTED_SIGNER="${signer ?? ""}" is not an address. Set the approved purchase signing key's address.`);
      }

      const multiplier = process.env.SELLER_PRICE_MULTIPLIER?.trim();
      if (!multiplier || !/^\d+$/.test(multiplier) || BigInt(multiplier) < 1_000_000n) {
        throw new Error(
          `SELLER_PRICE_MULTIPLIER="${multiplier ?? ""}" must be an integer in 1e6 basis points, ` +
            `at least 1000000 (1.1 = 1100000, 1.2 = 1200000, 1.5 = 1500000).`
        );
      }

      console.log("Seller trusted signer:", signer);
      console.log("Seller price multiplier:", multiplier, `(${Number(multiplier) / 1e6}x the floor)`);
      return [
        config.ManagerRegistry,
        config.Token,
        config.USDC,
        config.Vault,
        config.SupplyReserve,
        config.TreasurySales,
        signer,
        multiplier,
      ];
    },
    configKey: "Seller",
    configKeyImpl: "Seller_impl",
  },
  Token: {
    useProxy: false,
    getConstructorArgs: () => [],
    configKey: "Token",
  },
  AdaptiveCurveIrm: {
    useProxy: false,
    getConstructorArgs: (config) => {
      const lending8 = config.Lending8;
      if (!lending8) throw new Error("Lending8 required in config");
      return [lending8];
    },
    configKey: "AdaptiveCurveIrm",
  },
  FlashLiquidator: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config, owner) => {
      if (!config.Lending8) throw new Error("Lending8 required in config");
      if (!config.uniswapV2Router) throw new Error("uniswapV2Router required in config");
      return [config.Lending8, owner, config.uniswapV2Router];
    },
    configKey: "FlashLiquidator",
    configKeyImpl: "FlashLiquidator_impl",
  },
  BTC8L: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (_config, owner) => [owner],
    configKey: "BTC8L",
    configKeyImpl: "BTC8L_impl",
  },
  AmlEscrow: {
    useProxy: false,
    getConstructorArgs: () => [],
    configKey: "AmlEscrow",
  },
  EscrowFactory: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.AmlEscrow) throw new Error("AmlEscrow required in config (deploy AmlEscrow first)");
      if (!config.Fundraise) throw new Error("Fundraise required in config");
      if (!config.USDC) throw new Error("USDC required in config");
      if (!config.ManagerRegistry) throw new Error("ManagerRegistry required in config");
      // Approving an AML request is the operator role, so the registry has to be known from the
      // first block: there is no fallback, and a factory without one answers nothing.
      return [config.AmlEscrow, config.Fundraise, config.USDC, config.ManagerRegistry];
    },
    configKey: "EscrowFactory",
    configKeyImpl: "EscrowFactory_impl",
  },
  WelcomeBonus: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.Fundraise || !config.USDC) {
        throw new Error("ManagerRegistry, Fundraise, USDC required in config");
      }
      const bonusAmount = process.env.WELCOME_BONUS_AMOUNT ?? "30000000"; // 30 USDC (6 decimals)
      return [config.ManagerRegistry, config.Fundraise, config.USDC, bonusAmount];
    },
    configKey: "WelcomeBonus",
    configKeyImpl: "WelcomeBonus_impl",
  },
  // The four terms are the campaign, and marketing moves them: they are arguments here and setters
  // on the contract, not constants. A participant keeps whatever they were when he entered.
  EasyStart: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.USDC) {
        throw new Error("ManagerRegistry and USDC required in config");
      }
      return [
        config.ManagerRegistry,
        config.USDC,
        process.env.EASY_START_DEPOSIT ?? "97000000", // 97 USDC
        process.env.EASY_START_TERM ?? String(6 * 24 * 60 * 60), // 6 days
        process.env.EASY_START_PAYOUT_COUNT ?? "2",
        process.env.EASY_START_REWARD ?? "4000000", // 4 USDC, the whole gift
      ];
    },
    configKey: "EasyStart",
    configKeyImpl: "EasyStart_impl",
  },

  MaclearBonus: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.USDC) {
        throw new Error("ManagerRegistry, USDC required in config");
      }
      const bonusAmount = process.env.MACLEAR_BONUS_AMOUNT ?? "20000000"; // 20 USDC (6 decimals)
      return [config.ManagerRegistry, config.USDC, bonusAmount];
    },
    configKey: "MaclearBonus",
    configKeyImpl: "MaclearBonus_impl",
  },
  CryptoCourseBonus: {
    useProxy: true,
    initializer: "initialize",
    // Amounts are per course and per reward, set after deploy with setCashAmount /
    // setVoucherAmount. Paying is gated by the operator role in ManagerRegistry, as in the sibling
    // bonus contracts, so the payer is granted with setOperatorStatus rather than passed here.
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.USDC) {
        throw new Error("ManagerRegistry, USDC required in config");
      }
      return [config.ManagerRegistry, config.USDC];
    },
    configKey: "CryptoCourseBonus",
    configKeyImpl: "CryptoCourseBonus_impl",
  },
  // ── mandate ────────────────────────────────────────────────────────────────
  //
  // Order matters and part of it cannot be undone:
  //   registry upgrade -> MandateFactory -> factory address into the registry ->
  //   MandateRouter -> MandateEscrowV1 -> register it in the factory ->
  //   Fundraise upgrade -> Market upgrade

  MandateFactory: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config, owner) => {
      const kycSigner = process.env.KYC_SIGNER ?? config.trustedSigner;
      if (!kycSigner) throw new Error("Set KYC_SIGNER, or trustedSigner in the chain config");
      // Read to tell an admin from anyone else when the KYC signer is revoked. Passed at
      // initialize rather than set afterwards, so there is no window where revoking is owner-only.
      if (!config.ManagerRegistry) throw new Error("ManagerRegistry required in config");
      return [owner, kycSigner, config.ManagerRegistry];
    },
    configKey: "MandateFactory",
    configKeyImpl: "MandateFactory_impl",
  },

  MandateRouter: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config, owner) => {
      if (!config.ManagerRegistry || !config.Fundraise) {
        throw new Error("ManagerRegistry and Fundraise required in config");
      }
      return [owner, config.ManagerRegistry, config.Fundraise];
    },
    configKey: "MandateRouter",
    configKeyImpl: "MandateRouter_impl",
  },

  // Not a proxy, and the one deployment that cannot be taken back: every address below is burned
  // into the bytecode, and clones point at it forever. Deploy it only after the router exists, and
  // never redeploy the four dependencies — a replaced Fundraise or registry orphans every mandate
  // already created.
  MandateEscrowV1: {
    useProxy: false,
    getConstructorArgs: (config) => {
      const needed = ["USDC", "Fundraise", "ManagerRegistry", "MandateRouter", "Lending8"];
      const missing = needed.filter((k) => !config[k]);
      if (missing.length > 0) {
        throw new Error(`Missing in config: ${missing.join(", ")}`);
      }
      return [config.USDC, config.Fundraise, config.ManagerRegistry, config.MandateRouter, config.Lending8];
    },
    configKey: "MandateEscrowV1",
  },

  CustomBonus: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.USDC) {
        throw new Error("ManagerRegistry, USDC required in config");
      }
      return [config.ManagerRegistry, config.USDC];
    },
    configKey: "CustomBonus",
    configKeyImpl: "CustomBonus_impl",
  },
  LeagueBonus: {
    useProxy: true,
    initializer: "initialize",
    getProxyArgs: (config) => {
      if (!config.ManagerRegistry || !config.USDC) {
        throw new Error("ManagerRegistry, USDC required in config");
      }
      // [Bronze, Silver, Gold, Diamond] in 6 decimals — the League enum reserves None at 0, so real
      // leagues start at 1 and Bronze is configurable like the rest. Every amount must be passed
      // explicitly: there are no defaults, because the payout sizes are a business decision and a
      // placeholder here would become a real on-chain obligation. Use 0 for a league that is not
      // paid. Changeable after deploy via setBonusAmount.
      const bonusAmounts = ["BRONZE", "SILVER", "GOLD", "DIAMOND"].map((league) => {
        const envKey = `LEAGUE_BONUS_${league}`;
        const raw = process.env[envKey]?.trim();
        if (!raw) {
          throw new Error(
            `${envKey} not set. Set the confirmed amount in 6 decimals for every league ` +
              `(LEAGUE_BONUS_BRONZE, _SILVER, _GOLD, _DIAMOND); use 0 for a league that is not paid.`
          );
        }
        if (!/^\d+$/.test(raw)) {
          throw new Error(`${envKey}="${raw}" is not a non-negative integer in 6 decimals (e.g. 30000000 for 30 USDC).`);
        }
        return raw;
      });
      console.log("LeagueBonus amounts [Bronze, Silver, Gold, Diamond]:", bonusAmounts.join(", "));
      return [config.ManagerRegistry, config.USDC, bonusAmounts];
    },
    configKey: "LeagueBonus",
    configKeyImpl: "LeagueBonus_impl",
  },
};

async function main(): Promise<void> {
  await requireRealNetwork();
  const contractName = process.env.CONTRACT;
  if (!contractName) {
    throw new Error("Set CONTRACT env (e.g. CONTRACT=TreasuryLending)");
  }
  const descriptor = DEPLOY_DESCRIPTORS[contractName];
  if (!descriptor) {
    const known = Object.keys(DEPLOY_DESCRIPTORS).join(", ");
    throw new Error(`Unknown CONTRACT=${contractName}. Known: ${known}`);
  }

  const net = await ethers.provider.getNetwork();
  console.log("\nNetwork name:", net.name, "\n");
  const config = loadConfig<Config>(net.chainId);

  const [signer] = await ethers.getSigners();
  const owner = await signer.getAddress();
  console.log("Deploying", contractName, descriptor.useProxy ? "(upgradeable proxy)" : "");
  console.log("Owner:", owner);
  const balance = await ethers.provider.getBalance(owner);
  console.log("Owner native balance:", ethers.formatEther(balance));

  const confirmed = await askConfirm(
    `\nDo you want to deploy ${contractName} to ${net.name} (chainId: ${net.chainId})? (yes/no): `
  );
  if (!confirmed) {
    console.log("Deployment cancelled.");
    return;
  }

  const Factory = await hre.ethers.getContractFactory(contractName);
  let proxyOrContractAddress: string;
  // Hoisted: the record below needs both, and the impl stays null for a non-proxy deployment.
  let implAddress: string | null = null;
  let deployedAtBlock: number | undefined;
  let constructorArgs: unknown[] = [];

  if (descriptor.useProxy) {
    const args = descriptor.getProxyArgs!(config, owner);
    const Proxy = await upgrades.deployProxy(Factory, args, {
      kind: "uups",
      initializer: descriptor.initializer ?? "initialize",
    });
    await Proxy.waitForDeployment();
    proxyOrContractAddress = await Proxy.getAddress();
    // The proxy's own creation is the moment the code went live; the implementation was deployed
    // in an earlier transaction and pointed at nothing until this one.
    deployedAtBlock = (await Proxy.deploymentTransaction()?.wait())?.blockNumber;
    console.log(contractName, "(proxy) deployed to:", proxyOrContractAddress);
    (config as Record<string, string>)[descriptor.configKey] = proxyOrContractAddress;
    if (descriptor.configKeyImpl) {
      await new Promise((resolve) => setTimeout(resolve, 12000));
      implAddress = await upgrades.erc1967.getImplementationAddress(proxyOrContractAddress);
      console.log(contractName, "implementation:", implAddress);
      (config as Record<string, string>)[descriptor.configKeyImpl!] = implAddress;
    }
  } else {
    constructorArgs = descriptor.getConstructorArgs!(config);
    const Contract = await Factory.deploy(...constructorArgs);
    await Contract.waitForDeployment();
    proxyOrContractAddress = await Contract.getAddress();
    deployedAtBlock = (await Contract.deploymentTransaction()?.wait())?.blockNumber;
    console.log(contractName, "deployed to:", proxyOrContractAddress);
    (config as Record<string, string>)[descriptor.configKey] = proxyOrContractAddress;
  }

  if (contractName === "Fundraise") {
    const pk = process.env.TRUSTED_SIGNER_PRIVATE_KEY;
    if (pk) {
      const trustedSigner = new ethers.Wallet(pk, ethers.provider);
      (config as Record<string, string>).trustedSigner = trustedSigner.address;
    }
  }

  // A fresh deployment is the one case where every field is known for certain: it was built from
  // this tree and went live in a block we just watched. Leaving them empty would throw that away.
  await verifyOnExplorer(hre, implAddress ?? proxyOrContractAddress, constructorArgs);
  const { notes, ...deploymentRecord } = await describeDeployment(
    hre,
    contractName,
    proxyOrContractAddress,
    implAddress,
    { deployedAtBlock, immutables: immutablesOf(contractName, config) }
  );

  // Recorded before the config is written, and the order is load-bearing. saveConfig routes each
  // key to one of the two files, and it tells ours from an external address by looking for an
  // existing record or a companion `Name_impl` key. A contract deployed for the first time without
  // a proxy has neither, so writing the config first files its address among the external ones.
  saveDeployment(net.chainId, descriptor.configKey, deploymentRecord);
  saveConfig(net.chainId, config);
  console.log("Config updated:", descriptor.configKey, "=", proxyOrContractAddress);

  printDeploymentRecord(deploymentRecord, notes);
}

main().catch((error: unknown) => {
  console.error(error);
  process.exitCode = 1;
  process.exit(1);
});