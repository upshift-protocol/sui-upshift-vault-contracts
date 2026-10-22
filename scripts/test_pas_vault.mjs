#!/usr/bin/env node
// Publish PAS and the working tree's core package on a temporary local Sui network with its own keys,
// and run a PAS vault's flows; the user's wallet and the public networks are never used. The Move
// unit tests check what each call computes and when it aborts; this checks the route a front end
// takes:
//   the vault's transfer template names the package by its MVR name and the vault;
//   listed holders deposit, transfer, redeem and withdraw through PTBs, and the Owner takes shares
//     back from an account and from a pending request.
// The upgrade from the latest release is test_upgrade.mjs.
import assert from "node:assert/strict";
import { join } from "node:path";
import {
  ROOT,
  copyPackage,
  created,
  fetchPas,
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
const PAS_PACKAGE_NAME = "@upshiftfinance/vault";

const pass = (text) => console.log(`  PASS  ${text}`);

async function verifyPasVault({ client, reject, temporary }) {
  // The temporary genesis framework comes from the CLI, not Move.lock.
  const pubfile = join(temporary, "published.toml");
  const publish = (path) =>
    client(
      "test-publish",
      path,
      "--build-env",
      "testnet",
      "--pubfile-path",
      pubfile,
      "--gas-budget",
      GAS_BUDGET,
      "--skip-dependency-verification",
    );

  // 1. PAS, and the pas and ptb copies the working tree is built against.
  const pasCopies = await fetchPas(join(temporary, "pas-source"));
  const { pasPackage, namespace, templates } = await publishPas(client, pasCopies, publish);
  pass(`PAS published at ${pasPackage}`);

  // 2. The working tree's core package.
  const corePath = join(temporary, "core");
  await copyPackage(join(ROOT, "packages/upshift_vault"), corePath);
  await usePasCopies(join(corePath, "Move.toml"), pasCopies);
  const published = await publish(corePath);
  const core = publishedPackage(published, "registry");
  const sender = published.transaction.data.sender;
  const registryId = created(published, `${core}::registry::Registry`).objectId;
  pass(`core published at ${core}`);

  const addresses = JSON.stringify(await client("addresses")).match(/0x[0-9a-f]{64}/g) ?? [];
  const [alice, bob, payout] = [...new Set(addresses)].filter((address) => address !== sender);
  assert(payout, "Genesis keystore needs four addresses");
  const owner = sender;

  const ptb = (who, ...args) =>
    client("ptb", ...args, "--sender", `@${who}`, "--gas-budget", GAS_BUDGET, "--json");
  await ptb(
    owner,
    "--move-call",
    `${core}::registry::auth<${core}::roles::ProtocolAdminRole>`,
    `@${registryId}`,
    "--assign",
    "authorization",
    "--move-call",
    `${core}::registry::grant_vault_creator`,
    `@${registryId}`,
    "authorization",
    `@${owner}`,
  );

  const publishCurrency = async (label) => {
    const path = join(temporary, `currency_${label}`);
    await copyPackage(join(ROOT, "packages/upshift_share_template"), path);
    const template = await publish(path);
    const packageId = publishedPackage(template, "share");
    const type = `${packageId}::share::SHARE`;
    const creator = created(template, `${packageId}::share::ShareCreatorCap`);
    const registered = await ptb(
      owner,
      "--move-call",
      `${packageId}::share::create_share`,
      `@${creator.objectId}`,
      COIN_REGISTRY,
      "--assign",
      "caps",
      "--transfer-objects",
      "[caps.0, caps.1]",
      `@${owner}`,
    );
    return {
      type,
      treasury: created(registered, `0x2::coin::TreasuryCap<${type}>`).objectId,
      metadata: created(registered, `0x2::coin_registry::MetadataCap<${type}>`).objectId,
      currency: created(registered, `0x2::coin_registry::Currency<${type}>`).objectId,
    };
  };
  const mint = async (currency, amount, to) =>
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
        to,
        "--gas-budget",
        GAS_BUDGET,
      ),
      `0x2::coin::Coin<${currency.type}>`,
    ).objectId;
  const asset = await publishCurrency("asset");
  const pasShare = await publishCurrency("pas_share");

  // No cooldown, so a request can be finalized at once.
  const creationOf = (entry, share, deposit_cap) => [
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
    `@${owner}`,
    `vector[@${owner}]`,
    "0",
    deposit_cap,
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
    entry,
    ...(entry.includes("pas_entry")
      ? [`@${registryId}`, `@${namespace}`, `@${templates}`]
      : [`@${registryId}`]),
    `@${share.treasury}`,
    `@${share.metadata}`,
    `@${asset.currency}`,
    `@${share.currency}`,
    "authorization",
    "params",
    CLOCK,
  ];
  const typesOf = (share) => `<${asset.type},${share.type}>`;
  const vaultOf = (transaction) => {
    const vaults = transaction.objectChanges.filter(
      (change) =>
        change.type === "created" && change.objectType.startsWith(`${core}::vault::Vault<`),
    );
    assert.equal(vaults.length, 1, JSON.stringify(vaults));
    return vaults[0].objectId;
  };
  // 3. A PAS vault, and the template that makes its share transfers call this package.
  const creation = await ptb(
    owner,
    ...creationOf(
      `${core}::pas_entry::create_vault_and_share${typesOf(pasShare)}`,
      pasShare,
      "10000000",
    ),
  );
  const vaultId = vaultOf(creation);
  const policyId = created(
    creation,
    `${pasPackage}::policy::Policy<0x2::balance::Balance<${pasShare.type}>>`,
  ).objectId;
  const fields = (await client("dynamic-field", templates)).dynamicFields;
  const approval = fields.filter(({ fieldObject }) =>
    fieldObject.json.name.endsWith(`::pas_entry::ShareTransferApproval<${pasShare.type.slice(2)}>`),
  );
  assert.equal(
    approval.length,
    1,
    JSON.stringify(fields.map(({ fieldObject }) => fieldObject.json.name)),
  );
  const templateCommand = Buffer.from(approval[0].fieldObject.json.value.pos1, "base64").toString(
    "latin1",
  );
  const typeArguments = [asset.type, pasShare.type].map((type) => type.slice(2));
  for (const part of [
    PAS_PACKAGE_NAME,
    "pas_entry",
    "approve_transfer",
    vaultId.slice(2),
    registryId.slice(2),
    ...typeArguments,
  ]) {
    assert(templateCommand.includes(part), `template command has no ${part}`);
  }
  assert(fields.every(({ fieldObject }) => !/Unlock|Clawback/.test(fieldObject.json.name)));
  pass(
    `template registered: ShareTransferApproval calls ${PAS_PACKAGE_NAME}::pas_entry::approve_transfer on ${vaultId}`,
  );

  // 4. The Owner lists ALICE, BOB and PAYOUT; ALICE deposits into her PAS account.
  const pasTypes = typesOf(pasShare);
  const ownerAuth = [
    "--move-call",
    `${core}::vault::auth<${asset.type},${pasShare.type},${core}::roles::OwnerRole>`,
    `@${vaultId}`,
    `@${registryId}`,
    "--assign",
    "owner_auth",
  ];
  await ptb(
    owner,
    ...ownerAuth,
    ...[
      [alice, 10_000],
      [bob, 10_000],
      [payout, 10_000],
    ].flatMap(([address, bps]) => [
      "--move-call",
      `${core}::pas_entry::set_allowed${pasTypes}`,
      `@${vaultId}`,
      `@${registryId}`,
      "owner_auth",
      `@${address}`,
      String(bps),
    ]),
  );
  const account = async (who) =>
    created(
      await ptb(
        owner,
        "--move-call",
        `${pasPackage}::account::create_and_share`,
        `@${namespace}`,
        `@${who}`,
      ),
      `${pasPackage}::account::Account`,
    ).objectId;
  const accounts = {
    owner: await account(owner),
    alice: await account(alice),
    bob: await account(bob),
  };
  // PAS keeps an account's balance as the address balance of the account object.
  const balancesOf = async (address) => (await client("balance", address))[0];
  const sharesIn = async (accountId) =>
    BigInt(
      (await balancesOf(accountId)).find(({ balance }) => balance.coinType === pasShare.type)
        ?.balance.addressBalance ?? 0,
    );
  const deposited = await ptb(
    alice,
    "--move-call",
    `${core}::pas_entry::deposit${pasTypes}`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${await mint(asset, DEPOSIT, alice)}`,
    `@${accounts.alice}`,
    "0",
  );
  assert.equal(deposited.effects.status.status, "success");
  assert.equal(await sharesIn(accounts.alice), DEPOSIT);
  pass(`listed ALICE, BOB and PAYOUT; ALICE's account holds ${DEPOSIT} shares after her deposit`);

  // 5. One PTB sends, approves and resolves a transfer; an unlisted recipient is refused.
  const transfer = (who, from, to, amount) => [
    "--move-call",
    `${pasPackage}::account::new_auth`,
    "--assign",
    "auth",
    "--move-call",
    `${pasPackage}::account::send_balance<${pasShare.type}>`,
    `@${from}`,
    "auth",
    `@${to}`,
    String(amount),
    "--assign",
    "request",
    "--move-call",
    `${core}::pas_entry::approve_transfer${pasTypes}`,
    `@${vaultId}`,
    `@${registryId}`,
    "request",
    "--move-call",
    `${pasPackage}::send_funds::resolve_balance<${pasShare.type}>`,
    "request",
    `@${policyId}`,
  ];
  await reject(
    "pas_entry::ENotListed",
    "ptb",
    ...transfer(alice, accounts.alice, accounts.owner, 1),
    "--sender",
    `@${alice}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  await ptb(alice, ...transfer(alice, accounts.alice, accounts.bob, 300_000));
  assert.equal(await sharesIn(accounts.alice), 700_000n);
  assert.equal(await sharesIn(accounts.bob), 300_000n);
  pass("ALICE sent 300000 shares to BOB in one PTB; a transfer to an unlisted account aborts");

  // 6. BOB redeems; ALICE's request is finalized, and another is cancelled.
  const unlock = (accountId, amount) => [
    "--move-call",
    `${pasPackage}::account::new_auth`,
    "--assign",
    "auth",
    "--move-call",
    `${pasPackage}::account::unlock_balance<${pasShare.type}>`,
    `@${accountId}`,
    "auth",
    String(amount),
    "--assign",
    "unlock",
  ];
  const redeemed = await ptb(
    bob,
    ...unlock(accounts.bob, 100_000),
    "--move-call",
    `${core}::pas_entry::redeem${pasTypes}`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${policyId}`,
    "unlock",
    "0",
    "--assign",
    "assets",
    "--transfer-objects",
    "[assets]",
    `@${bob}`,
  );
  const redeemedCoin = created(redeemed, `0x2::coin::Coin<${asset.type}>`).objectId;
  const fee = (100_000n * INSTANT_FEE_BPS + 9_999n) / 10_000n;
  assert.equal(BigInt((await client("object", redeemedCoin)).content.balance), 100_000n - fee);
  assert.equal(await sharesIn(accounts.bob), 200_000n);
  pass(`BOB redeemed 100000 shares for ${100_000n - fee} assets after the instant fee`);

  // Instant redemption ends once the queue is attached.
  await ptb(
    owner,
    ...ownerAuth,
    "--move-call",
    `${core}::vault::attach_withdrawal_queue${pasTypes}`,
    `@${vaultId}`,
    `@${registryId}`,
    "owner_auth",
  );
  const request = async (requestId, amount) => {
    const requested = await ptb(
      alice,
      ...unlock(accounts.alice, amount),
      "--move-call",
      `${core}::pas_entry::request_withdrawal${pasTypes}`,
      `@${vaultId}`,
      `@${registryId}`,
      `@${policyId}`,
      "unlock",
      String(requestId),
      `@${payout}`,
      "none",
      CLOCK,
      "--assign",
      "request",
      "--move-call",
      `${core}::withdrawal::share<${pasShare.type}>`,
      "request",
    );
    const object = created(requested, `${core}::withdrawal::WithdrawalRequest<${pasShare.type}>`);
    assert("Shared" in object.owner);
    return object.objectId;
  };
  const [first, second, third] = [
    await request(1, 300_000),
    await request(2, 100_000),
    await request(3, 50_000),
  ];
  assert.equal(await sharesIn(accounts.alice), 250_000n);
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
    pasShare.type,
    "--args",
    vaultId,
    registryId,
    first,
    "0x6",
    "--sender",
    payout,
    "--gas-budget",
    GAS_BUDGET,
  );
  assert.equal(finalized.effects.status.status, "success");
  const held = (await balancesOf(payout)).find(({ balance }) => balance.coinType === asset.type);
  assert.equal(held.balance.addressBalance, "300000");
  pass("ALICE's request of 300000 shares finalized: 300000 assets to PAYOUT's address balance");

  await ptb(
    alice,
    "--move-call",
    `${core}::pas_entry::cancel_withdrawal${pasTypes}`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${second}`,
    `@${accounts.alice}`,
  );
  assert.equal(await sharesIn(accounts.alice), 350_000n);
  pass("ALICE cancelled a request: its 100000 shares are back in her account");

  // 7. The Owner takes shares from BOB's account and from ALICE's pending request.
  await ptb(
    owner,
    ...ownerAuth,
    "--move-call",
    `${pasPackage}::account::clawback_balance<${pasShare.type}>`,
    `@${accounts.bob}`,
    "150000",
    "--assign",
    "clawback",
    "--move-call",
    `${core}::pas_entry::clawback${pasTypes}`,
    `@${vaultId}`,
    `@${registryId}`,
    "owner_auth",
    `@${policyId}`,
    "clawback",
    `@${accounts.owner}`,
  );
  assert.equal(await sharesIn(accounts.bob), 50_000n);
  assert.equal(await sharesIn(accounts.owner), 150_000n);
  pass("OWNER clawed back 150000 shares from BOB's account into the Owner's account");

  await ptb(
    owner,
    ...ownerAuth,
    "--move-call",
    `${core}::pas_entry::seize_request${pasTypes}`,
    `@${vaultId}`,
    `@${registryId}`,
    "owner_auth",
    `@${third}`,
    `@${accounts.owner}`,
  );
  assert.equal(await sharesIn(accounts.owner), 200_000n);
  assert.equal((await client("object", vaultId)).content.pending_requests, "0");
  pass("OWNER seized ALICE's pending request: its 50000 shares joined the Owner's account");
}

console.log("test_pas_vault: a PAS vault's flows on a temporary local Sui network.\n");
await withLocalNetwork("upshift-pas-vault-", verifyPasVault);
