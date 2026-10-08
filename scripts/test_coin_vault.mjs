#!/usr/bin/env node
// Create a Coin vault on an isolated local Sui network, then deposit into it and redeem.
import assert from "node:assert/strict";
import { join } from "node:path";
import { ROOT, copyPackage, created, withLocalNetwork } from "./lib/sui_localnet.mjs";

const GAS_BUDGET = "500000000";
const CLOCK = "@0x6";
const COIN_REGISTRY = "@0xC";
const U64_MAX = "18446744073709551615";
const SHARE_OFFSET = 1_000n;
const INSTANT_FEE_BPS = 50n;
const DEPOSIT = 1_000_000n;

function emitted(transaction, packageAddress, name) {
  return (transaction.events ?? [])
    .filter((event) => event.type.startsWith(`${packageAddress}::events::${name}`))
    .map((event) => event.parsedJson);
}

async function verifyCoinVault({ client, reject, temporary }) {
  const publish = (path, label, ...options) => client(
    "test-publish", path, ...options, "--build-env", "testnet",
    "--pubfile-path", join(temporary, `published_${label}.toml`),
    "--gas-budget", GAS_BUDGET, "--skip-dependency-verification",
  );

  const corePath = join(temporary, "core");
  await copyPackage(join(ROOT, "packages/upshift_vault"), corePath);
  const published = await publish(corePath, "core", "--publish-unpublished-deps");
  const core = published.objectChanges.find(
    (change) => change.type === "published" && change.modules.includes("registry"),
  ).packageId;
  const sender = published.transaction.data.sender;
  const registryId = created(published, `${core}::registry::Registry`).objectId;
  await client(
    "ptb", "--move-call", `${core}::registry::auth<${core}::roles::ProtocolAdminRole>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${core}::registry::grant_vault_creator`,
    `@${registryId}`, "authorization", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );

  // Each template publish yields a distinct 9-decimal currency; one serves as the deposit asset.
  const publishCurrency = async (label) => {
    const path = join(temporary, `currency_${label}`);
    await copyPackage(join(ROOT, "packages/upshift_share_template"), path);
    const template = await publish(path, label);
    const packageId = template.objectChanges.find((change) => change.type === "published").packageId;
    const type = `${packageId}::share::SHARE`;
    const creator = created(template, `${packageId}::share::ShareCreatorCap`);
    const registered = await client(
      "ptb", "--move-call", `${packageId}::share::create_share`,
      `@${creator.objectId}`, COIN_REGISTRY, "--assign", "caps",
      "--transfer-objects", "[caps.0, caps.1]", `@${sender}`,
      "--gas-budget", GAS_BUDGET, "--json",
    );
    return {
      type,
      treasury: created(registered, `0x2::coin::TreasuryCap<${type}>`).objectId,
      metadata: created(registered, `0x2::coin_registry::MetadataCap<${type}>`).objectId,
      currency: created(registered, `0x2::coin_registry::Currency<${type}>`).objectId,
    };
  };
  const mint = async (currency, amount) => created(await client(
    "call", "--package", "0x2", "--module", "coin", "--function", "mint_and_transfer",
    "--type-args", currency.type, "--args", currency.treasury, String(amount), sender,
    "--gas-budget", GAS_BUDGET,
  ), `0x2::coin::Coin<${currency.type}>`).objectId;
  const balance = async (coinId) => BigInt((await client("object", coinId)).content.balance);

  const asset = await publishCurrency("asset");
  const share = await publishCurrency("share");
  const types = `<${asset.type},${share.type}>`;

  // Vault creation runs in its own transaction: create_share shares the Currency it registers,
  // and an object shared by a transaction is not available to that transaction's later commands.
  const createVault = (currency) => [
    "ptb",
    "--make-move-vec", `<${core}::fees::Collector>`, "[]", "--assign", "fee_collectors",
    "--make-move-vec", `<${core}::fees::Collector>`, "[]", "--assign", "performance_recipients",
    "--move-call", `${core}::fees::new_params`,
    "0", "0", String(INSTANT_FEE_BPS), "0", "fee_collectors", "performance_recipients",
    "--assign", "fees",
    "--move-call", `${core}::vault_params::new`,
    `@${sender}`, `vector[@${sender}]`, String(SHARE_OFFSET),
    "0", U64_MAX, U64_MAX, U64_MAX, "1000", "500", "false", "vector[]",
    "86400000", "604800000", "172800000", "fees",
    "--assign", "params",
    "--move-call", `${core}::registry::auth<${core}::roles::VaultCreatorRole>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${core}::coin_entry::create_vault_and_share<${asset.type},${currency.type}>`,
    `@${registryId}`, `@${currency.treasury}`, `@${currency.metadata}`,
    `@${asset.currency}`, `@${currency.currency}`, "authorization", "params", CLOCK,
    "--gas-budget", GAS_BUDGET, "--json",
  ];

  const creation = await client(...createVault(share));
  const vaults = creation.objectChanges.filter(
    (change) => change.type === "created" && change.objectType.startsWith(`${core}::vault::Vault<`),
  );
  assert.equal(vaults.length, 1, JSON.stringify(vaults));
  const vaultId = vaults[0].objectId;
  assert("Shared" in vaults[0].owner);
  assert.deepEqual(emitted(creation, core, "VaultCreated"), [
    { vault_id: vaultId, owner: sender, is_pas: false, share_offset: String(SHARE_OFFSET) },
  ]);
  const operatorGrants = emitted(creation, core, "RoleGranted");
  assert.equal(operatorGrants.length, 1, JSON.stringify(operatorGrants));
  assert.equal(operatorGrants[0].scope_id, vaultId);
  assert.equal(operatorGrants[0].addr, sender);
  assert(operatorGrants[0].role.endsWith("::roles::OperatorRole"));
  // Both capabilities keep their object IDs as children of the vault.
  const children = (await client("dynamic-field", vaultId)).dynamicFields;
  assert(children.every((child) => child.parent === vaultId), JSON.stringify(children));
  assert.deepEqual(
    children.map((child) => child.childId).sort(),
    [share.treasury, share.metadata].sort(),
  );
  const vault = async () => (await client("object", vaultId)).content;
  const empty = await vault();
  assert.deepEqual(empty.mode, { "@variant": "Coin" });
  assert.equal(empty.roles.owner, sender);
  assert.equal(empty.decimals, 9);
  assert.equal(BigInt(empty.idle), 0n);
  assert.equal(BigInt(empty.fee_state.high_watermark), 1_000_000_000n);
  console.log("PASS Coin vault creation: shared vault, capabilities attached, events");

  const payment = await mint(asset, DEPOSIT);
  const deposited = await client(
    "ptb", "--move-call", `${core}::coin_entry::deposit${types}`,
    `@${vaultId}`, `@${registryId}`, `@${payment}`, CLOCK, "--assign", "shares",
    "--transfer-objects", "[shares]", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  const shares = created(deposited, `0x2::coin::Coin<${share.type}>`).objectId;
  assert.equal(await balance(shares), DEPOSIT);
  assert.deepEqual(emitted(deposited, core, "Deposited"), [{
    vault_id: vaultId, payer: sender, receiver: sender,
    assets: String(DEPOSIT), shares: String(DEPOSIT),
    total_assets: String(DEPOSIT), total_supply: String(DEPOSIT),
  }]);
  assert.equal(BigInt((await vault()).idle), DEPOSIT);
  console.log("PASS Coin deposit: shares minted at par to the sender");

  // The instant fee rounds up; it stays in the vault as collectable fees.
  const fee = (DEPOSIT * INSTANT_FEE_BPS + 9_999n) / 10_000n;
  const redeemed = await client(
    "ptb", "--move-call", `${core}::coin_entry::redeem${types}`,
    `@${vaultId}`, `@${registryId}`, `@${shares}`, CLOCK, "--assign", "assets",
    "--transfer-objects", "[assets]", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  const assets = created(redeemed, `0x2::coin::Coin<${asset.type}>`).objectId;
  assert.equal(await balance(assets), DEPOSIT - fee);
  assert.deepEqual(emitted(redeemed, core, "Redeemed"), [{
    vault_id: vaultId, holder: sender, recipient: sender,
    shares: String(DEPOSIT), gross_assets: String(DEPOSIT),
    net_assets: String(DEPOSIT - fee), fee: String(fee),
    total_assets: "0", total_supply: "0",
  }]);
  const drained = await vault();
  assert.equal(BigInt(drained.idle), fee);
  assert.equal(BigInt(drained.total_collectable_fees), fee);
  console.log("PASS Coin instant redemption: shares burned, net assets paid, fee retained");

  // Capabilities sit with their holder between create_share and vault creation.
  // Shares minted in that gap make creation abort.
  const preminted = await publishCurrency("preminted");
  await mint(preminted, 1n);
  await reject("vault::ENonzeroShareSupply", ...createVault(preminted));
  console.log("PASS Coin vault creation rejects a share currency with supply already minted");
}

await withLocalNetwork("upshift-coin-vault-", verifyCoinVault);
