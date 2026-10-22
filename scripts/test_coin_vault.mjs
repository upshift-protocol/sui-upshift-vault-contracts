#!/usr/bin/env node
// Run the PTBs a holder's front end builds for a Coin vault, on a temporary local Sui network with
// its own keys; the user's wallet and the public networks are never used. The Move unit tests
// check what each call computes and when it aborts; this checks that the PTBs build and execute as
// a front end sends them:
//   deposit returns a share Coin, and redeem an asset Coin less the instant fee, to the sender;
//   request_withdrawal makes a request that its own PTB must share; an address with no role
//     finalizes it, paying the payout's address balance and creating no Coin; cancel_withdrawal
//     returns the shares and leaves no request pending.
import assert from "node:assert/strict";
import { join } from "node:path";
import {
  ROOT,
  copyPackage,
  created,
  fetchPas,
  otherAddress,
  publishPas,
  publishedPackage,
  usePasCopies,
  withLocalNetwork,
} from "./lib/sui_localnet.mjs";

const GAS_BUDGET = "500000000";
const CLOCK = "@0x6";
const COIN_REGISTRY = "@0xC";
const U64_MAX = String(2n ** 64n - 1n);
const INSTANT_FEE_BPS = 50n;
const DEPOSIT = 1_000_000n;

async function verifyCoinVault({ client, temporary }) {
  // The temporary genesis framework comes from the CLI, not Move.lock.
  const publish = (path, label) =>
    client(
      "test-publish",
      path,
      "--build-env",
      "testnet",
      "--pubfile-path",
      join(temporary, `published_${label}.toml`),
      "--gas-budget",
      GAS_BUDGET,
      "--skip-dependency-verification",
    );

  const corePath = join(temporary, "core");
  await copyPackage(join(ROOT, "packages/upshift_vault"), corePath);
  // The core package depends on PAS, which has to be on the same network first.
  const pasCopies = await fetchPas(join(temporary, "pas-source"));
  // PAS and core share one publication file, so core finds the addresses of PAS and PTB in it.
  await publishPas(client, pasCopies, (path) => publish(path, "core"));
  await usePasCopies(join(corePath, "Move.toml"), pasCopies);
  const published = await publish(corePath, "core");
  const core = publishedPackage(published, "registry");
  const sender = published.transaction.data.sender;
  const registryId = created(published, `${core}::registry::Registry`).objectId;
  await client(
    "ptb",
    "--move-call",
    `${core}::registry::auth<${core}::roles::ProtocolAdminRole>`,
    `@${registryId}`,
    "--assign",
    "authorization",
    "--move-call",
    `${core}::registry::grant_vault_creator`,
    `@${registryId}`,
    "authorization",
    `@${sender}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );

  // Each template publish yields a distinct currency; one serves as the deposit asset.
  const publishCurrency = async (label) => {
    const path = join(temporary, `currency_${label}`);
    await copyPackage(join(ROOT, "packages/upshift_share_template"), path);
    const template = await publish(path, label);
    const packageId = publishedPackage(template, "share");
    const type = `${packageId}::share::SHARE`;
    const creator = created(template, `${packageId}::share::ShareCreatorCap`);
    const registered = await client(
      "ptb",
      "--move-call",
      `${packageId}::share::create_share`,
      `@${creator.objectId}`,
      COIN_REGISTRY,
      "--assign",
      "caps",
      "--transfer-objects",
      "[caps.0, caps.1]",
      `@${sender}`,
      "--gas-budget",
      GAS_BUDGET,
      "--json",
    );
    return {
      type,
      treasury: created(registered, `0x2::coin::TreasuryCap<${type}>`).objectId,
      metadata: created(registered, `0x2::coin_registry::MetadataCap<${type}>`).objectId,
      currency: created(registered, `0x2::coin_registry::Currency<${type}>`).objectId,
    };
  };
  const mint = async (currency, amount) =>
    created(
      await client(
        "call",
        "--package",
        "0x2",
        "--module",
        "coin",
        "--function",
        "mint_and_transfer",
        "--type-args",
        currency.type,
        "--args",
        currency.treasury,
        String(amount),
        sender,
        "--gas-budget",
        GAS_BUDGET,
      ),
      `0x2::coin::Coin<${currency.type}>`,
    ).objectId;
  const balance = async (coinId) => BigInt((await client("object", coinId)).content.balance);

  const asset = await publishCurrency("asset");
  const share = await publishCurrency("share");
  const types = `<${asset.type},${share.type}>`;

  // The sender creates the vault and owns it. No cooldown, so a request can be finalized at once.
  const creation = await client(
    "ptb",
    "--make-move-vec",
    `<${core}::fees::Collector>`,
    "[]",
    "--assign",
    "fee_collectors",
    "--make-move-vec",
    `<${core}::fees::Collector>`,
    "[]",
    "--assign",
    "performance_recipients",
    "--move-call",
    `${core}::fees::new_params`,
    "0",
    "0",
    String(INSTANT_FEE_BPS),
    "86400000",
    "fee_collectors",
    "performance_recipients",
    "--assign",
    "fees",
    "--move-call",
    `${core}::vault_params::new`,
    `@${sender}`,
    `vector[@${sender}]`,
    "0",
    U64_MAX,
    U64_MAX,
    U64_MAX,
    "1000",
    "500",
    "0",
    "604800000",
    "86400000",
    "fees",
    "--assign",
    "params",
    "--move-call",
    `${core}::registry::auth<${core}::roles::VaultCreatorRole>`,
    `@${registryId}`,
    "--assign",
    "authorization",
    "--move-call",
    `${core}::coin_entry::create_vault_and_share${types}`,
    `@${registryId}`,
    `@${share.treasury}`,
    `@${share.metadata}`,
    `@${asset.currency}`,
    `@${share.currency}`,
    "authorization",
    "params",
    CLOCK,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  const vaults = creation.objectChanges.filter(
    (change) => change.type === "created" && change.objectType.startsWith(`${core}::vault::Vault<`),
  );
  assert.equal(vaults.length, 1, JSON.stringify(vaults));
  const vaultId = vaults[0].objectId;
  const vault = async () => (await client("object", vaultId)).content;

  const depositOf = (payment) => [
    "ptb",
    "--move-call",
    `${core}::coin_entry::deposit${types}`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${payment}`,
    "--assign",
    "shares",
    "--transfer-objects",
    "[shares]",
    `@${sender}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  ];
  const deposit = async (amount) =>
    created(await client(...depositOf(await mint(asset, amount))), `0x2::coin::Coin<${share.type}>`)
      .objectId;

  const shares = await deposit(DEPOSIT);
  assert.equal(await balance(shares), DEPOSIT);
  console.log(`  PASS  deposit: ${DEPOSIT} shares to the sender`);
  const redeemed = await client(
    "ptb",
    "--move-call",
    `${core}::coin_entry::redeem${types}`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${shares}`,
    "--assign",
    "assets",
    "--transfer-objects",
    "[assets]",
    `@${sender}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  const fee = (DEPOSIT * INSTANT_FEE_BPS + 9_999n) / 10_000n;
  assert.equal(
    await balance(created(redeemed, `0x2::coin::Coin<${asset.type}>`).objectId),
    DEPOSIT - fee,
  );
  console.log(
    `  PASS  redeem: ${DEPOSIT - fee} back after the ${Number(INSTANT_FEE_BPS) / 100}% fee`,
  );

  await client(
    "ptb",
    "--move-call",
    `${core}::vault::auth<${asset.type},${share.type},${core}::roles::OwnerRole>`,
    `@${vaultId}`,
    `@${registryId}`,
    "--assign",
    "authorization",
    "--move-call",
    `${core}::vault::attach_withdrawal_queue${types}`,
    `@${vaultId}`,
    `@${registryId}`,
    "authorization",
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  const queued = await deposit(DEPOSIT);

  // A request has `key` only, so the PTB that makes it must share it. The payout address is
  // neither the request's owner nor the address that finalizes it.
  const payout = `0x${"0".repeat(61)}b0b`;
  const request = async (requestId, amount) => {
    const requested = await client(
      "ptb",
      "--split-coins",
      `@${queued}`,
      `[${amount}]`,
      "--assign",
      "part",
      "--move-call",
      `${core}::coin_entry::request_withdrawal${types}`,
      `@${vaultId}`,
      `@${registryId}`,
      "part",
      String(requestId),
      `@${payout}`,
      "none",
      CLOCK,
      "--assign",
      "request",
      "--move-call",
      `${core}::withdrawal::share<${share.type}>`,
      "request",
      "--gas-budget",
      GAS_BUDGET,
      "--json",
    );
    const object = created(requested, `${core}::withdrawal::WithdrawalRequest<${share.type}>`);
    assert("Shared" in object.owner);
    return object.objectId;
  };
  const first = await request(1, 400_000n);
  const second = await request(2, 250_000n);
  console.log("  PASS  request_withdrawal: the request is shared");

  // A request that names no finalizer can be finalized by anyone; an address with no role does.
  // The price is par, so 400,000 shares pay 400,000 to the payout's address balance.
  const outsider = await otherAddress(client, sender);
  const finalized = await client(
    "call",
    "--package",
    core,
    "--module",
    "vault",
    "--function",
    "finalize_withdrawal",
    "--type-args",
    asset.type,
    share.type,
    "--args",
    vaultId,
    registryId,
    first,
    "0x6",
    "--sender",
    outsider,
    "--gas-budget",
    GAS_BUDGET,
  );
  assert.equal(finalized.transaction.data.sender, outsider);
  assert.deepEqual(
    finalized.balanceChanges
      .filter((change) => change.coinType === asset.type)
      .map((change) => [change.owner.AddressOwner, change.amount]),
    [[payout, "400000"]],
  );
  assert(!finalized.objectChanges.some((change) => change.type === "created"));
  const [held] = (await client("balance", payout))[0];
  assert.equal(held.balance.coinType, asset.type);
  assert.equal(held.balance.addressBalance, "400000");
  assert.deepEqual(held.coins, []);
  console.log(
    `  PASS  finalize_withdrawal by anyone: ${held.balance.addressBalance} to the payout's address balance`,
  );

  const cancelled = await client(
    "ptb",
    "--move-call",
    `${core}::coin_entry::cancel_withdrawal${types}`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${second}`,
    "--assign",
    "returned",
    "--transfer-objects",
    "[returned]",
    `@${sender}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  assert.equal(
    await balance(created(cancelled, `0x2::coin::Coin<${share.type}>`).objectId),
    250_000n,
  );
  assert.equal((await vault()).pending_requests, "0");
  console.log("  PASS  cancel_withdrawal: the request's shares come back");
}

console.log("test_coin_vault: a holder's PTBs on a temporary local Sui network.\n");
await withLocalNetwork("upshift-coin-vault-", verifyCoinVault);
