#!/usr/bin/env node
// Follow the runbooks in docs/runbooks on a temporary local Sui network with its own keys; the
// user's wallet and the public networks are never used. Each step a runbook has an address sign goes
// through the runbooks' build_tx, is signed by a key the client does not hold and is executed by
// execute_and_record, so the commands are the ones an operator runs against Testnet or Mainnet.
//   initial-publish.md: ADMIN publishes and holds ProtocolAdmin, VaultCreator and the UpgradeCap;
//     the records give the IDs and Published.toml; in the fallback, a deployer key hands the
//     Registry and the UpgradeCap to ADMIN in one transaction, and record_publication leaves the
//     Published.toml that the client wrote itself; a rerun or another network publishes nothing.
//   create-vault.md: an immutable share package and its currency, a vault created by CREATOR and
//     set up by the Owner, the IDs a later session reads from the records, and a deposit's dry run;
//     then creation and setup in one transaction, where the share's metadata still changes.
//   operations.md: capital out and back, gains reported and performance fees charged, a request
//     brought forward and finalized by an address with no role, fees collected; the events add up
//     to the vault's ledger.
//   settings.md: settings and metadata changed in one transaction, fee recipients replaced after
//     the old one is paid, a management-fee rate cancelled during its timelock and another applied,
//     a nomination withdrawn and VaultCreatorRole handed over.
//   upgrade.md: an upgrade that adds a dependency, a module and a dynamic field on an existing
//     vault; retirement stops the earlier package, and its rerun keeps the record of the raise.
//   incident-response.md: pause and revoke, then correct AUM and reopen in one transaction; the
//     Owner hands the vault to a new address, after which the old Owner's Auth aborts and build_tx
//     writes no bytes.
import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import {
  ROOT, command, copyPackage, created, emitted, otherAddress, publishedPackage, quote, runCommand,
  runbookFunctions, withLocalNetwork,
} from "./lib/sui_localnet.mjs";

const GAS_BUDGET = "500000000";
const CLOCK = "@0x6";
const COIN_REGISTRY = "@0xc";
const U64_MAX = String(2n ** 64n - 1n);
const DEPOSIT = 1_000_000_000n;
const DEPLOYED = 600_000_000n;
// The gain the Operator reports on deployed capital, and the shares then queued for withdrawal.
const GAIN = 30_000_000n;
const REQUESTED = 400_000_000n;
// The vault's per-report AUM bounds, which the AUM correction widens and then restores.
const AUM_INCREASE_BPS = "1000";
const AUM_DECREASE_BPS = "500";

// A wallet whose key lives in a keystore apart from the client's: a hot wallet, and a stand-in for an
// MPC wallet or a multisig. `build(sender, args)` runs build_tx in a directory of its own, the wallet
// signs the tx.b64 there, and `execute(work, path, signature)` runs execute_and_record there.
async function keystoreWallet(directory, { build, execute }) {
  await mkdir(directory);
  const keystore = join(directory, "sui.keystore");
  const config = join(directory, "client.yaml");
  await writeFile(config,
    `keystore:\n  File: ${JSON.stringify(keystore)}\n`
    + "envs:\n  - alias: offline\n    rpc: \"http://127.0.0.1:1\"\n"
    + "active_env: offline\nactive_address: ~\n",
  );
  const { address } = JSON.parse(await command([
    "sui", "client", "--client.config", config, "new-address", "ed25519", "--json",
  ]));
  const sign = async (bytes) => JSON.parse(await command([
    "sui", "keytool", "--keystore-path", keystore, "sign", "--address", address, "--data", bytes,
    "--json",
  ])).suiSignature;
  // One signed step, kept in `path` or, as the runbooks keep a step without a record, in result.json.
  const step = async (path, args) => {
    const { work, status, stdout, stderr } = await build(address, args);
    assert.equal(status, 0, stdout + stderr);
    const bytes = (await readFile(join(work, "tx.b64"), "utf8")).trim();
    const record = path ?? join(work, "result.json");
    await execute(work, record, await sign(bytes));
    return JSON.parse(await readFile(record, "utf8"));
  };
  return {
    address,
    // build_tx alone, for a transaction that must not get as far as signing.
    build: (...args) => build(address, args),
    run: (...args) => step(undefined, args),
    record: (path, ...args) => step(path, args),
  };
}

// The local network stands in for Testnet or Mainnet: the copy names it as an environment, so the
// CLI's publish and upgrade run as they do there.
async function packageCopy(source, destination, chainId) {
  await copyPackage(source, destination);
  const manifest = join(destination, "Move.toml");
  await writeFile(manifest,
    `${await readFile(manifest, "utf8")}\n[environments]\nlocalnet = "${chainId}"\n`,
  );
}

async function replaceIn(path, from, to) {
  const source = await readFile(path, "utf8");
  assert(source.includes(from), `${path} does not contain ${from}`);
  await writeFile(path, source.replace(from, to));
}

// A vault's ledger from its money events, oldest first, as an indexer adds them up. Every money
// event also carries the total assets and share supply after it, which the sums must match.
const LEDGER_CHANGES = {
  Deposited: (l, e) => { l.idle += e.assets; l.supply += e.shares; },
  Redeemed: (l, e) => { l.idle -= e.net_assets; l.fees += e.fee; l.supply -= e.shares; },
  WithdrawalRequested: (l, e) => { l.pending += e.shares; },
  WithdrawalCancelled: (l, e) => { l.pending -= e.shares; },
  WithdrawalFinalized: (l, e) => { l.idle -= e.assets; l.pending -= e.shares; l.supply -= e.shares; },
  OperatorWithdrew: (l, e) => { l.idle -= e.assets; l.deployed += e.assets; },
  OperatorDeposited: (l, e) => { l.idle += e.assets; l.deployed -= e.assets; },
  AumUpdated: (l, e) => { l.deployed = e.new_deployed_aum; },
  ManagementFeeCharged: (l, e) => { l.fees += e.fee; },
  PerformanceFeeCharged: (l, e) => { l.idle -= e.fee; },
  FeesCollected: (l, e) => { l.idle -= e.paid; l.fees -= e.paid; },
};
function foldLedger(transactions, packageAddress, vaultId) {
  const ledger = { idle: 0n, deployed: 0n, fees: 0n, supply: 0n, pending: 0n };
  const prefix = `${packageAddress}::events::`;
  for (const { type, parsedJson } of transactions.flatMap((transaction) => transaction.events ?? [])) {
    const change = LEDGER_CHANGES[type.slice(prefix.length).split("<")[0]];
    if (!type.startsWith(prefix) || !change || parsedJson.vault_id !== vaultId) continue;
    const event = Object.fromEntries(Object.entries(parsedJson)
      .map(([key, value]) => [key, /^\d+$/.test(value) ? BigInt(value) : value]));
    change(ledger, event);
    const assets = ledger.idle + ledger.deployed - ledger.fees;
    assert.equal(event.total_assets, assets > 0n ? assets : 0n, type);
    assert.equal(event.total_supply, ledger.supply, type);
    if ("deployed_aum" in event) assert.equal(event.deployed_aum, ledger.deployed, type);
    if ("remaining" in event) assert.equal(event.remaining, ledger.fees, type);
  }
  return ledger;
}

async function verifyRunbooks({ client, reject, temporary, clientArgs }) {
  const chainId = (await command([...clientArgs, "chain-identifier", "--format", "hex"])).trim();
  const records = join(temporary, "deployments/localnet");
  // The runbooks' functions in an operator's shell: in the repository root, with the local network
  // as the client's active environment.
  const functions = await runbookFunctions();
  const clientConfig = dirname(clientArgs[clientArgs.indexOf("--client.config") + 1]);
  const operatorShell = (script) => ["bash", "-c",
    `cd ${quote(ROOT)}\nexport SUI_CONFIG_DIR=${quote(clientConfig)} NETWORK=localnet\n${functions}\n${script}`,
  ];
  const shell = async (script) => (await command(operatorShell(script))).trim();
  // A runbook step that the functions refuse before anything executes.
  const refused = async (script, message) => {
    const { status, stderr } = await runCommand(operatorShell(script));
    assert.notEqual(status, 0, script);
    assert.match(stderr, message);
  };
  const read = {
    published: (record) => shell(`published ${quote(record)}`),
    created: (type, record) => shell(`created ${type} ${quote(record)}`),
    emitted: (type, field, record) => shell(`emitted ${type} ${field} ${quote(record)}`),
    roles: async (object) => (await shell(`roles ${quote(object)}`)).split("\n").map((line) => line.split("\t")),
  };
  const recordPublication = (path, record) => shell(`record_publication ${quote(path)} ${quote(record)}`);
  // The runbooks' signing: build_tx where the wallet finds tx.b64, then execute_and_record there.
  const signing = {
    build: async (sender, args) => {
      const work = await mkdtemp(join(temporary, "signing-"));
      const step = `build_tx ${[sender, ...args].map(quote).join(" ")}`;
      const built = await runCommand(operatorShell(`cd ${quote(work)}\n${step}`));
      return { work, ...built };
    },
    execute: async (work, path, signature) => {
      const printed = await shell(`cd ${quote(work)}\nexecute_and_record ${quote(path)} ${quote(signature)}`);
      assert.equal(printed.split("\n")[0], "success", printed);
    },
  };
  // The runbooks' run_and_record, for a transaction the client executes itself.
  const runAndRecord = (path, ...args) => `run_and_record ${quote(path)} sui client ${args.map(quote).join(" ")}`;
  const recordRun = async (path, ...args) => {
    assert.equal((await shell(runAndRecord(path, ...args))).split("\n")[0], "success");
    return JSON.parse(await readFile(path, "utf8"));
  };
  const user = await client("active-address");
  const subaccount = await otherAddress(client, user);
  const fund = (address) => client(
    "ptb", "--split-coins", "gas", "[20000000000]", "--assign", "coin",
    "--transfer-objects", "[coin]", `@${address}`, "--gas-budget", GAS_BUDGET, "--json",
  );
  const wallet = async (label) => {
    const signer = await keystoreWallet(join(temporary, label), signing);
    await fund(signer.address);
    return signer;
  };
  const admin = await wallet("admin-wallet");
  const owner = await wallet("owner-wallet");
  const successor = await wallet("successor-wallet");
  const operator = await wallet("operator-wallet");
  const verifySource = async (path) => assert.match(
    await command([...clientArgs, "verify-source", path]), /Source verification succeeded/,
  );

  // === initial-publish.md ===
  console.log("\ninitial-publish.md");
  const corePath = join(temporary, "core");
  await packageCopy(join(ROOT, "packages/upshift_vault"), corePath, chainId);
  const publishRecord = join(records, "core/publish.json");
  const published = await admin.record(publishRecord, "publish", corePath);
  const core = await read.published(publishRecord);
  assert.equal(core, publishedPackage(published, "registry"));
  const registryId = await read.created("::registry::Registry", publishRecord);
  assert.equal(registryId, created(published, `${core}::registry::Registry`).objectId);
  const upgradeCap = created(published, "0x2::package::UpgradeCap");
  assert.equal(await read.created("::package::UpgradeCap", publishRecord), upgradeCap.objectId);
  assert.equal(upgradeCap.owner.AddressOwner, admin.address);
  assert.deepEqual(emitted(published, core, "RoleGranted").map((event) => event.addr), [admin.address]);
  await recordPublication(corePath, publishRecord);
  await verifySource(corePath);
  const granted = await admin.record(join(records, "core/grant-vault-creator.json"),
    "ptb", "--move-call", `${core}::registry::auth<${core}::roles::ProtocolAdminRole>`,
    `@${registryId}`, "--assign", "admin_auth",
    "--move-call", `${core}::registry::grant_vault_creator`,
    `@${registryId}`, "admin_auth", `@${admin.address}`,
  );
  assert(emitted(granted, core, "RoleGranted")[0].role.endsWith("::roles::VaultCreatorRole"));
  const registry = (await client("object", registryId)).content;
  assert.equal(registry.protocol_admin_count, "1");
  assert.equal(registry.versioning.min_version, "1");
  const cap = (await client("object", upgradeCap.objectId)).content;
  assert.equal(Number(cap.policy), 0);
  assert.equal(cap.version, "1");
  assert.deepEqual(await read.roles(registryId), [
    ["ProtocolAdminRole", admin.address], ["VaultCreatorRole", admin.address],
  ]);
  // An object that does not exist fails instead of listing no one.
  await assert.rejects(read.roles(`0x${"e".repeat(64)}`));
  console.log("  PASS  ADMIN publishes and holds ProtocolAdmin, VaultCreator and the UpgradeCap");
  console.log("  PASS  the records give the IDs and Published.toml; verify-source succeeds");

  // The fallback for a wallet that cannot sign a publish: a deployer key publishes and hands
  // everything over in one transaction.
  const fallbackPath = join(temporary, "core-fallback");
  await packageCopy(join(ROOT, "packages/upshift_vault"), fallbackPath, chainId);
  // Its records stand apart from those of ADMIN's publish.
  const fallbackRecords = join(temporary, "fallback/deployments/localnet/core");
  const fallbackRecord = join(fallbackRecords, "publish.json");
  const publishFallback = runAndRecord(fallbackRecord, "publish", fallbackPath, "--json");
  // Another network's NETWORK stops before anything is published.
  await refused(`NETWORK=testnet\n${publishFallback}`, /the active environment is chain [0-9a-f]+, not testnet/);
  const deployed = await recordRun(fallbackRecord, "publish", fallbackPath, "--json");
  // Run again, the step publishes nothing and the record stays.
  await refused(publishFallback, /already holds a successful transaction/);
  assert.deepEqual(JSON.parse(await readFile(fallbackRecord, "utf8")), deployed);
  const fallback = publishedPackage(deployed, "registry");
  const fallbackRegistry = created(deployed, `${fallback}::registry::Registry`).objectId;
  const fallbackCap = created(deployed, "0x2::package::UpgradeCap").objectId;
  // The client wrote Published.toml itself; record_publication leaves it as it is.
  const written = await readFile(join(fallbackPath, "Published.toml"), "utf8");
  await recordPublication(fallbackPath, fallbackRecord);
  assert.equal(await readFile(join(fallbackPath, "Published.toml"), "utf8"), written);
  const handover = await recordRun(join(fallbackRecords, "handover.json"),
    "ptb", "--move-call", `${fallback}::registry::auth<${fallback}::roles::ProtocolAdminRole>`,
    `@${fallbackRegistry}`, "--assign", "admin_auth",
    "--move-call", `${fallback}::registry::grant_protocol_admin`,
    `@${fallbackRegistry}`, "admin_auth", `@${admin.address}`,
    "--move-call", `${fallback}::registry::revoke_protocol_admin`,
    `@${fallbackRegistry}`, "admin_auth", `@${user}`,
    "--transfer-objects", `[@${fallbackCap}]`, `@${admin.address}`, "--json",
  );
  assert.deepEqual(emitted(handover, fallback, "RoleGranted").map((event) => event.addr), [admin.address]);
  assert.deepEqual(emitted(handover, fallback, "RoleRevoked").map((event) => event.addr), [user]);
  assert.equal((await client("object", fallbackCap)).owner.AddressOwner, admin.address);
  await reject("auth::ENotAuthorized",
    "ptb", "--move-call", `${fallback}::registry::auth<${fallback}::roles::ProtocolAdminRole>`,
    `@${fallbackRegistry}`, "--gas-budget", GAS_BUDGET,
  );
  console.log("  PASS  fallback: a deployer key hands everything to ADMIN in one transaction");
  console.log("  PASS  fallback: a rerun or another network publishes nothing");

  // === create-vault.md ===
  console.log("\ncreate-vault.md");
  // The deposit asset: another currency from the template, minted to the user.
  const assetPath = join(temporary, "asset");
  await copyPackage(join(ROOT, "packages/upshift_share_template"), assetPath);
  const assetPublished = await client(
    "test-publish", assetPath, "--build-env", "testnet",
    "--pubfile-path", join(temporary, "published_asset.toml"),
    "--gas-budget", GAS_BUDGET, "--skip-dependency-verification",
  );
  const assetPackage = publishedPackage(assetPublished, "share");
  const assetType = `${assetPackage}::share::SHARE`;
  const assetCreated = await client(
    "ptb", "--move-call", `${assetPackage}::share::create_share`,
    `@${created(assetPublished, `${assetPackage}::share::ShareCreatorCap`).objectId}`, COIN_REGISTRY,
    "--assign", "caps", "--transfer-objects", "[caps.0, caps.1]", `@${user}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  const assetTreasury = created(assetCreated, `0x2::coin::TreasuryCap<${assetType}>`).objectId;
  const assetCurrency = created(assetCreated, `0x2::coin_registry::Currency<${assetType}>`).objectId;
  const mint = async (amount, to = user) => created(await client(
    "call", "--package", "0x2", "--module", "coin", "--function", "mint_and_transfer",
    "--type-args", assetType, "--args", assetTreasury, String(amount), to,
    "--gas-budget", GAS_BUDGET,
  ), `0x2::coin::Coin<${assetType}>`).objectId;

  // A vault's share package: the template with the vault's constants in the vault's records,
  // published immutable, and its currency.
  const shareCurrency = async (symbol, name) => {
    const vaultRecords = join(records, "vaults", symbol);
    const path = join(vaultRecords, "share");
    await mkdir(vaultRecords, { recursive: true });
    await packageCopy(join(ROOT, "packages/upshift_share_template"), path, chainId);
    const source = join(path, "sources/share.move");
    await replaceIn(source, 'b"UPSHARE"', `b"${symbol}"`);
    await replaceIn(source, 'b"Upshift Share"', `b"${name}"`);
    const publishRecord = join(vaultRecords, "publish-share.json");
    const published = await admin.record(publishRecord,
      "ptb", "--publish", path, "--assign", "upgrade_cap",
      "--move-call", "0x2::package::make_immutable", "upgrade_cap",
    );
    const sharePackage = await read.published(publishRecord);
    assert.equal(sharePackage, publishedPackage(published, "share"));
    const type = `${sharePackage}::share::SHARE`;
    assert(!published.objectChanges.some(
      (change) => change.type === "created" && change.objectType === "0x2::package::UpgradeCap",
    ), JSON.stringify(published.objectChanges));
    const creatorCap = created(published, `${sharePackage}::share::ShareCreatorCap`);
    assert.equal(await read.created("::share::ShareCreatorCap", publishRecord), creatorCap.objectId);
    assert.equal(creatorCap.owner.AddressOwner, admin.address);
    await recordPublication(path, publishRecord);
    assert.doesNotMatch(await readFile(join(path, "Published.toml"), "utf8"), /upgrade-capability/);
    await verifySource(path);
    const createRecord = join(vaultRecords, "create-share.json");
    const registered = await admin.record(createRecord,
      "ptb", "--move-call", `${sharePackage}::share::create_share`,
      `@${creatorCap.objectId}`, COIN_REGISTRY, "--assign", "caps",
      "--transfer-objects", "[caps.0, caps.1]", `@${admin.address}`,
    );
    const share = {
      type,
      records: vaultRecords,
      treasuryCap: await read.created("::coin::TreasuryCap", createRecord),
      metadataCap: await read.created("::coin_registry::MetadataCap", createRecord),
      currency: await read.created("::coin_registry::Currency", createRecord),
    };
    assert.equal(share.treasuryCap, created(registered, `0x2::coin::TreasuryCap<${type}>`).objectId);
    assert.equal(share.metadataCap, created(registered, `0x2::coin_registry::MetadataCap<${type}>`).objectId);
    assert.equal(share.currency, created(registered, `0x2::coin_registry::Currency<${type}>`).objectId);
    return share;
  };
  // Step 4's commands before the creation call: the fee and vault inputs and the authorization.
  // A performance fee rate turns that fee on, paid to the same collector and with no watermark window.
  const creationInputs = (vaultOwner, performanceFeeRate = "0", timelockDelay = "86400000") => [
    "--move-call", `${core}::fees::collector`, `@${owner.address}`, "1000000",
    "--assign", "collector",
    "--make-move-vec", `<${core}::fees::Collector>`, "[collector]", "--assign", "fee_collectors",
    "--make-move-vec", `<${core}::fees::Collector>`, performanceFeeRate === "0" ? "[]" : "[collector]",
    "--assign", "performance_recipients",
    "--move-call", `${core}::fees::new_params`,
    "100", performanceFeeRate, "50", performanceFeeRate === "0" ? "86400000" : "0",
    "fee_collectors", "performance_recipients",
    "--assign", "fee_params",
    "--move-call", `${core}::vault_params::new`,
    `@${vaultOwner}`, `vector[@${operator.address}]`,
    "1000", U64_MAX, U64_MAX, U64_MAX, AUM_INCREASE_BPS, AUM_DECREASE_BPS,
    "0", "604800000", timelockDelay, "fee_params",
    "--assign", "params",
    "--move-call", `${core}::registry::auth<${core}::roles::VaultCreatorRole>`,
    `@${registryId}`, "--assign", "creator_auth",
  ];
  const creationArguments = (share) => [
    `@${registryId}`, `@${share.treasuryCap}`, `@${share.metadataCap}`, `@${assetCurrency}`,
    `@${share.currency}`, "creator_auth", "params", CLOCK,
  ];

  const share = await shareCurrency("UPV1", "Upshift Vault 1");
  const shareType = share.type;
  const types = `<${assetType},${shareType}>`;
  const vaultRecord = join(share.records, "create-vault.json");
  const vaultCreated = await admin.record(vaultRecord,
    "ptb", ...creationInputs(owner.address),
    "--move-call", `${core}::coin_entry::create_vault_and_share${types}`, ...creationArguments(share),
  );
  const vaultId = await read.emitted("::events::VaultCreated", "vault_id", vaultRecord);
  const [{ vault_id: createdId, owner: vaultOwner }] = emitted(vaultCreated, core, "VaultCreated");
  assert.equal(vaultId, createdId);
  assert.equal(vaultOwner, owner.address);
  console.log("  PASS  the share package is immutable; CREATOR creates the vault");

  // The Owner sets the vault up in one transaction.
  const ownerAuth = (pkg) => [
    "--move-call", `${pkg}::vault::auth<${assetType},${shareType},${core}::roles::OwnerRole>`,
    `@${vaultId}`, `@${registryId}`, "--assign", "owner_auth",
  ];
  const ownerCall = (pkg, name, ...args) => [
    "--move-call", `${pkg}::vault::${name}${types}`, `@${vaultId}`, `@${registryId}`,
    "owner_auth", ...args,
  ];
  const configured = await owner.record(join(share.records, "configure.json"),
    "ptb", ...ownerAuth(core),
    ...ownerCall(core, "register_subaccount", `@${subaccount}`),
    ...ownerCall(core, "set_aum_cumulative_limits", "1000", "500"),
    ...ownerCall(core, "update_limits", "100000000000", "10000000000", "10000000000"),
  );
  assert.equal(emitted(configured, core, "SubaccountRegistered").length, 1);
  const vault = async () => (await client("object", vaultId)).content;
  const configuredVault = await vault();
  assert.equal(configuredVault.roles.owner, owner.address);
  assert.equal(configuredVault.subaccount_count, "1");
  assert.equal(configuredVault.deposit_cap, "100000000000");
  assert.equal(configuredVault.paused, false);
  assert.deepEqual(await read.roles(vaultId), [
    ["OwnerRole", owner.address], ["OperatorRole", operator.address],
  ]);
  console.log("  PASS  the Owner sets the vault up in one transaction");

  // A later session sets the IDs from the records, as the runbooks' README gives them.
  const readme = await readFile(join(ROOT, "docs/runbooks/README.md"), "utf8");
  const [, laterSession] = readme.match(/In a later session, set the IDs from the records:\n\n```sh\n([\s\S]*?)\n```/);
  const ids = await shell(`cd ${quote(temporary)}\nSYMBOL=UPV1\n${laterSession}\n`
    + 'printf "%s\\n" "$ORIGINAL" "$REGISTRY" "$UPGRADE_CAP" "$CORE" "$SHARE" "$VAULT" "$ASSET"');
  assert.deepEqual(ids.split("\n"),
    [core, registryId, upgradeCap.objectId, core, shareType, vaultId, assetType]);
  console.log("  PASS  a later session reads the IDs, the asset among them, from the records");

  // A deposit's dry run tries the holders' path and leaves the vault as it was.
  const tried = await runCommand([...clientArgs, "ptb",
    "--split-coins", `@${await mint(DEPOSIT)}`, "[1000]", "--assign", "payment",
    "--move-call", `${core}::coin_entry::deposit${types}`, `@${vaultId}`, `@${registryId}`, "payment",
    "--assign", "shares", "--transfer-objects", "[shares]", `@${user}`,
    "--sender", `@${user}`, "--dry-run"]);
  assert.match(tried.stdout, /execution status: success/i, tried.stdout + tried.stderr);
  assert.equal((await vault()).idle, "0");
  console.log("  PASS  a deposit's dry run succeeds and deposits nothing");

  // When CREATOR is also OWNER, steps 4 and 5 are one transaction: the vault is shared after the
  // Owner's calls. The share package is immutable, yet its name, description and icon change.
  // The vault has no timelock delay, so that settings.md can apply a management-fee rate at once.
  const combinedShare = await shareCurrency("UPV2", "Upshift Vault 2");
  const combinedTypes = `<${assetType},${combinedShare.type}>`;
  const combinedCreation = [
    "ptb", ...creationInputs(admin.address, "100000", "0"),
    "--move-call", `${core}::coin_entry::create_vault${combinedTypes}`,
    ...creationArguments(combinedShare), "--assign", "vault",
    "--move-call",
    `${core}::vault::auth<${assetType},${combinedShare.type},${core}::roles::OwnerRole>`,
    "vault", `@${registryId}`, "--assign", "owner_auth",
    "--move-call", `${core}::vault::register_subaccount${combinedTypes}`,
    "vault", `@${registryId}`, "owner_auth", `@${subaccount}`,
    "--move-call", `${core}::vault::attach_withdrawal_queue${combinedTypes}`,
    "vault", `@${registryId}`, "owner_auth",
    "--move-call", `${core}::vault::update_metadata${combinedTypes}`,
    "vault", `@${registryId}`, `@${combinedShare.currency}`, "owner_auth",
    '"Upshift Vault 2 Share"', '"Receipt for deposits"', '"https://example.com/v2.png"',
  ];
  // A vault cannot be dropped, so the transaction fails unless it ends by sharing the vault.
  const unshared = await admin.build(...combinedCreation);
  assert.notEqual(unshared.status, 0);
  assert.match(unshared.stdout, /failure due to UnusedValueWithoutDrop/);
  const combinedRecord = join(combinedShare.records, "create-vault.json");
  await admin.record(combinedRecord,
    ...combinedCreation,
    "--move-call", `${core}::coin_entry::share_vault${combinedTypes}`, "vault", `@${registryId}`,
  );
  const combinedId = await read.emitted("::events::VaultCreated", "vault_id", combinedRecord);
  const combinedVault = await client("object", combinedId);
  assert("Shared" in combinedVault.owner, JSON.stringify(combinedVault.owner));
  assert.equal(combinedVault.content.roles.owner, admin.address);
  assert.equal(combinedVault.content.subaccount_count, "1");
  assert.equal(combinedVault.content.queue_attached, true);
  const renamed = (await client("object", combinedShare.currency)).content;
  assert.equal(renamed.name, "Upshift Vault 2 Share");
  assert.equal(renamed.icon_url, "https://example.com/v2.png");
  assert.equal(renamed.symbol, "UPV2");
  console.log("  PASS  steps 4 and 5 in one transaction; the share's metadata still changes");

  // === operations.md ===
  console.log("\noperations.md");
  // The routine on the vault created in one transaction, which has a queue and a performance fee.
  // Every transaction that changes its ledger is kept, so that its events can be added up as an
  // indexer would.
  const routine = { id: combinedId, share: combinedShare.type, types: combinedTypes };
  const changes = [];
  const kept = async (transaction) => {
    const output = await transaction;
    changes.push(output);
    return output;
  };
  const routineAuth = (role) => [
    "--move-call", `${core}::vault::auth<${assetType},${routine.share},${core}::roles::${role}>`,
    `@${routine.id}`, `@${registryId}`, "--assign", role === "OwnerRole" ? "owner_auth" : "operator_auth",
  ];
  const routineCall = (name, ...args) => [
    "--move-call", `${core}::vault::${name}${routine.types}`, `@${routine.id}`, `@${registryId}`, ...args,
  ];
  const anyone = (...args) => client("ptb", ...args, "--gas-budget", GAS_BUDGET, "--json");
  const operatorRuns = (name, ...args) => kept(operator.run(
    "ptb", ...routineAuth("OperatorRole"), ...routineCall(name, "operator_auth", ...args),
  ));
  const holderDeposits = async (amount) => kept(anyone(
    "--move-call", `${core}::coin_entry::deposit${routine.types}`,
    `@${routine.id}`, `@${registryId}`, `@${await mint(amount)}`, "--assign", "shares",
    "--transfer-objects", "[shares]", `@${user}`,
  ));
  const shareCoin = (transaction) => created(transaction, `0x2::coin::Coin<${routine.share}>`).objectId;
  // A one-day cooldown, so that a request can be brought forward.
  await admin.run("ptb", ...routineAuth("OwnerRole"), ...routineCall("set_cooldown", "owner_auth", "86400000"));
  const held = shareCoin(await holderDeposits(DEPOSIT));

  const sent = await operatorRuns("operator_withdraw", `@${subaccount}`, String(DEPLOYED));
  assert.equal(emitted(sent, core, "OperatorWithdrew")[0].deployed_aum, String(DEPLOYED));
  const reported = await operatorRuns("operator_update_aum", String(DEPLOYED + GAIN), CLOCK);
  const [aum] = emitted(reported, core, "AumUpdated");
  assert.equal(aum.total_assets, String(DEPOSIT + GAIN));
  assert.equal(aum.total_supply, String(DEPOSIT));
  // A deposit after the gain charges no fee: its transaction emits the deposit's event alone.
  const entered = await holderDeposits(DEPOSIT / 10n);
  assert.deepEqual(entered.events.map(({ type }) => type.split("<")[0]),
    [`${core}::events::Deposited`]);
  // A further gain; anyone then charges the fee on both.
  await operatorRuns("operator_update_aum", String(DEPLOYED + 2n * GAIN), CLOCK);
  const charged = await kept(anyone(...routineCall("charge_performance_fees", CLOCK)));
  assert(BigInt(emitted(charged, core, "PerformanceFeeCharged")[0].fee) > 0n);

  const payout = `0x${"0".repeat(61)}b0b`;
  const request = async (requestId, amount) => emitted(await kept(anyone(
    "--split-coins", `@${held}`, `[${amount}]`, "--assign", "part",
    "--move-call", `${core}::coin_entry::request_withdrawal${routine.types}`,
    `@${routine.id}`, `@${registryId}`, "part", String(requestId), `@${payout}`, "none", CLOCK,
    "--assign", "request",
    "--move-call", `${core}::withdrawal::share<${routine.share}>`, "request",
  )), core, "WithdrawalRequested")[0].request_id;
  const first = await request(1, REQUESTED);
  const second = await request(2, DEPOSIT / 10n);
  const finalize = ["ptb", ...routineCall("finalize_withdrawal", `@${first}`, CLOCK),
    "--sender", `@${subaccount}`, "--gas-budget", GAS_BUDGET, "--json"];
  await reject("vault::ENotEligibleYet", ...finalize);
  const expedited = await operatorRuns("operator_expedite_withdrawal", `@${first}`, CLOCK);
  assert.equal(emitted(expedited, core, "WithdrawalExpedited").length, 1);
  const cancelled = await kept(anyone(
    "--move-call", `${core}::coin_entry::cancel_withdrawal${routine.types}`,
    `@${routine.id}`, `@${registryId}`, `@${second}`, "--assign", "returned",
    "--transfer-objects", "[returned]", `@${user}`,
  ));

  // The subaccount sends the capital back to the Operator as a Coin; here it is minted.
  const capital = await mint(DEPLOYED + 2n * GAIN, operator.address);
  const returned = await kept(operator.run("ptb",
    "--split-coins", `@${capital}`, `[${DEPLOYED + 2n * GAIN}]`, "--assign", "payment",
    ...routineAuth("OperatorRole"), ...routineCall("operator_deposit", "payment", "operator_auth")));
  assert.equal(emitted(returned, core, "OperatorDeposited")[0].deployed_aum, "0");
  console.log("  PASS  capital out and back, gains reported, performance fees charged");

  // An address with no role finalizes; the payout is the shares' value after the gains and fees.
  const finalized = await kept(client(...finalize));
  const [{ assets: paid }] = emitted(finalized, core, "WithdrawalFinalized");
  assert(BigInt(paid) > REQUESTED, paid);
  assert.deepEqual(finalized.balanceChanges
    .filter((change) => change.coinType === assetType && change.owner.AddressOwner === payout)
    .map((change) => change.amount), [paid]);

  // Without a queue a holder redeems at once, and the fee joins the collectable fees.
  await admin.run("ptb", ...routineAuth("OwnerRole"), ...routineCall("detach_withdrawal_queue", "owner_auth"));
  const redeemed = await kept(anyone(
    "--move-call", `${core}::coin_entry::redeem${routine.types}`,
    `@${routine.id}`, `@${registryId}`, `@${shareCoin(cancelled)}`, "--assign", "assets",
    "--transfer-objects", "[assets]", `@${user}`,
  ));
  const [{ fee: redemptionFee }] = emitted(redeemed, core, "Redeemed");
  // Charged and collected again at once, nothing accrues and no one is paid: both succeed silently.
  const fees = await kept(anyone(
    ...routineCall("charge_management_fee", CLOCK), ...routineCall("collect_fees"),
    ...routineCall("charge_management_fee", CLOCK), ...routineCall("collect_fees"),
  ));
  const [{ fee: managementFee }, ...recharged] = emitted(fees, core, "ManagementFeeCharged");
  assert.deepEqual(recharged, []);
  assert.deepEqual(emitted(fees, core, "FeesCollected").map(({ paid, remaining }) => [paid, remaining]),
    [[String(BigInt(managementFee) + BigInt(redemptionFee)), "0"]]);
  console.log("  PASS  a request brought forward, then finalized by anyone; fees collected");

  // The events add up to the vault's ledger, and the share balance changes to the shares held.
  const ledger = foldLedger(changes, core, routine.id);
  const state = (await client("object", routine.id)).content;
  const supply = (await client("object", combinedShare.treasuryCap)).content.total_supply.value;
  assert.deepEqual(ledger, {
    idle: BigInt(state.idle), deployed: BigInt(state.deployed_aum),
    fees: BigInt(state.total_collectable_fees), supply: BigInt(supply), pending: BigInt(state.pending_shares),
  });
  const shares = changes.flatMap((transaction) => transaction.balanceChanges ?? [])
    .filter((change) => change.coinType === routine.share)
    .reduce((sum, change) => sum + BigInt(change.amount), 0n);
  assert.equal(shares, ledger.supply - ledger.pending);
  console.log("  PASS  the events add up to the vault's ledger");

  const deposit = (pkg, payment) => [
    "ptb", "--move-call", `${pkg}::coin_entry::deposit${types}`,
    `@${vaultId}`, `@${registryId}`, `@${payment}`, "--assign", "shares",
    "--transfer-objects", "[shares]", `@${user}`, "--gas-budget", GAS_BUDGET, "--json",
  ];
  await client(...deposit(core, await mint(DEPOSIT)));
  const operatorCall = (pkg, name, ...args) => [
    "ptb",
    "--move-call", `${pkg}::vault::auth<${assetType},${shareType},${core}::roles::OperatorRole>`,
    `@${vaultId}`, `@${registryId}`, "--assign", "operator_auth",
    "--move-call", `${pkg}::vault::${name}${types}`, `@${vaultId}`, `@${registryId}`,
    "operator_auth", ...args,
  ];
  await operator.run(...operatorCall(core, "operator_withdraw", `@${subaccount}`, String(DEPLOYED)));

  // === settings.md ===
  console.log("\nsettings.md");
  // Settings and the share's metadata change in one transaction. A call that changes nothing emits
  // nothing, except the cumulative AUM bounds. Capital at a deregistered subaccount stays deployed.
  const changed = await owner.run(
    "ptb", ...ownerAuth(core),
    ...ownerCall(core, "set_min_deposit", "2000"),
    ...ownerCall(core, "set_cooldown", "86400000"),
    ...ownerCall(core, "set_fulfillment_window", "0"),
    ...ownerCall(core, "update_instant_redemption_fee", "25"),
    ...ownerCall(core, "update_limits", "100000000000", "10000000000", "10000000000"),
    ...ownerCall(core, "set_aum_cumulative_limits", "1000", "500"),
    ...ownerCall(core, "deregister_subaccount", `@${subaccount}`),
    "--move-call", `${core}::vault::update_metadata${types}`,
    `@${vaultId}`, `@${registryId}`, `@${share.currency}`, "owner_auth",
    '"Upshift Vault 1 Share"', '"Shares of vault 1"', '"https://example.com/v1.png"',
  );
  assert.deepEqual(emitted(changed, core, "ConfigUpdated").map(({ action }) => action), [
    "set_min_deposit", "set_cooldown", "set_fulfillment_window", "update_instant_redemption_fee",
    "set_aum_cumulative_limits", "update_metadata",
  ]);
  assert.equal(emitted(changed, core, "SubaccountDeregistered").length, 1);
  const settings = JSON.parse(await shell(`settings ${quote(vaultId)}`));
  assert.equal(settings.min_deposit, "2000");
  assert.equal(settings.cooldown_ms, "86400000");
  assert.equal(settings.fulfillment_window_ms, "0");
  assert.equal(settings.subaccount_count, "0");
  assert.equal(settings.fees.instant_redemption_fee_bps, "25");
  assert.equal((await vault()).deployed_aum, String(DEPLOYED));
  assert.equal((await client("object", share.currency)).content.name, "Upshift Vault 1 Share");
  console.log("  PASS  settings and metadata change in one transaction");

  // The current recipient is paid what has accrued, then the new list replaces it. The same list
  // takes the performance fee, which needs its recipients set first.
  const replaced = await owner.run(
    "ptb",
    "--move-call", `${core}::fees::collector`, `@${successor.address}`, "700000", "--assign", "first",
    "--move-call", `${core}::fees::collector`, `@${user}`, "300000", "--assign", "second",
    "--make-move-vec", `<${core}::fees::Collector>`, "[first, second]", "--assign", "collectors",
    "--move-call", `${core}::vault::charge_management_fee${types}`, `@${vaultId}`, `@${registryId}`, CLOCK,
    "--move-call", `${core}::vault::collect_fees${types}`, `@${vaultId}`, `@${registryId}`,
    ...ownerAuth(core),
    ...ownerCall(core, "update_fee_collectors", "collectors"),
    ...ownerCall(core, "update_performance_fee_collectors", "collectors"),
    ...ownerCall(core, "update_performance_fee", "100000"),
  );
  const [{ paid: collected }] = emitted(replaced, core, "FeesCollected");
  assert(BigInt(collected) > 0n, collected);
  assert.deepEqual(replaced.balanceChanges
    .filter((change) => change.coinType === assetType && change.owner.AddressOwner === owner.address)
    .map((change) => change.amount), [collected]);
  assert.deepEqual(emitted(replaced, core, "ConfigUpdated").map(({ action }) => action), [
    "update_fee_collectors", "update_performance_fee_collectors", "update_performance_fee",
  ]);
  const { fee_state: feeState } = await vault();
  const split = [[successor.address, "700000"], [user, "300000"]];
  assert.deepEqual(feeState.fee_collectors.map(({ addr, pct }) => [addr, pct]), split);
  assert.deepEqual(feeState.performance_fee_recipients.map(({ addr, pct }) => [addr, pct]), split);
  assert.equal(feeState.performance_fee_rate, "100000");
  console.log("  PASS  fee recipients replaced after the old one is paid; a performance fee turned on");

  // A management-fee rate waits for the one-day timelock, and is cancelled. On the vault created in
  // one transaction, which has no delay, a scheduled rate applies at once.
  const scheduled = await owner.run(
    "ptb", ...ownerAuth(core), ...ownerCall(core, "schedule_management_fee_change", "150", CLOCK),
  );
  const [{ value: scheduledRate, ready_at_ms: readyAt, expires_at_ms: expiresAt }] =
    emitted(scheduled, core, "ChangeScheduled");
  assert.equal(scheduledRate, "150");
  assert.equal(BigInt(expiresAt) - BigInt(readyAt), 1_209_600_000n);
  const early = await owner.build(
    "ptb", ...ownerAuth(core), ...ownerCall(core, "execute_management_fee_change", CLOCK),
  );
  assert.match(early.stdout, /failure due to MoveAbort.*Identifier\("timelock"\)/);
  const dropped = await owner.run(
    "ptb", ...ownerAuth(core), ...ownerCall(core, "cancel_management_fee_change"),
  );
  assert.equal(emitted(dropped, core, "ChangeCancelled")[0].value, "150");
  await admin.run("ptb", ...routineAuth("OwnerRole"),
    ...routineCall("schedule_management_fee_change", "owner_auth", "150", CLOCK));
  const applied = await admin.run("ptb", ...routineAuth("OwnerRole"),
    ...routineCall("execute_management_fee_change", "owner_auth", CLOCK));
  assert.deepEqual(emitted(applied, core, "ChangeExecuted").map(({ previous, value }) => [previous, value]),
    [["100", "150"]]);
  assert.equal((await client("object", routine.id)).content.fee_state.management_fee_bps, "150");
  console.log("  PASS  a management-fee rate cancelled during its timelock, another applied after it");

  // A withdrawn nomination leaves the Owner, and the nominee can no longer accept.
  await owner.run("ptb", ...ownerAuth(core), ...ownerCall(core, "nominate_owner", `@${successor.address}`, CLOCK));
  const withdrawn = await owner.run("ptb", ...ownerAuth(core), ...ownerCall(core, "cancel_owner_nomination"));
  assert.equal(emitted(withdrawn, core, "OwnerNominationCancelled")[0].nominee, successor.address);
  const late = await successor.build(
    "ptb", "--move-call", `${core}::vault::accept_owner${types}`, `@${vaultId}`, `@${registryId}`, CLOCK,
  );
  assert.match(late.stdout, /failure due to MoveAbort.*Identifier\("roles"\)/);
  assert.deepEqual(await read.roles(vaultId), [
    ["OwnerRole", owner.address], ["OperatorRole", operator.address],
  ]);
  console.log("  PASS  a nomination withdrawn before acceptance");

  // VaultCreatorRole changes hands in one transaction; no vault is created after this.
  const handed = await admin.run(
    "ptb", "--move-call", `${core}::registry::auth<${core}::roles::ProtocolAdminRole>`,
    `@${registryId}`, "--assign", "admin_auth",
    "--move-call", `${core}::registry::grant_vault_creator`,
    `@${registryId}`, "admin_auth", `@${successor.address}`,
    "--move-call", `${core}::registry::revoke_vault_creator`,
    `@${registryId}`, "admin_auth", `@${admin.address}`,
  );
  assert.deepEqual(emitted(handed, core, "RoleGranted").map((event) => event.addr), [successor.address]);
  assert.deepEqual(emitted(handed, core, "RoleRevoked").map((event) => event.addr), [admin.address]);
  assert.deepEqual(await read.roles(registryId), [
    ["ProtocolAdminRole", admin.address], ["VaultCreatorRole", successor.address],
  ]);
  console.log("  PASS  VaultCreatorRole handed over in one transaction");

  // === upgrade.md ===
  console.log("\nupgrade.md");
  // The upgrade does what the PAS release will: it adds a dependency, a module and a dynamic
  // field on a vault that already exists, and raises the compatibility marker.
  const dependencyPath = join(temporary, "dependency");
  await mkdir(join(dependencyPath, "sources"), { recursive: true });
  await writeFile(join(dependencyPath, "Move.toml"),
    `[package]\nname = "runbook_dependency"\nedition = "2024"\n\n[environments]\nlocalnet = "${chainId}"\n`,
  );
  await writeFile(join(dependencyPath, "sources/marker.move"),
    "module runbook_dependency::marker;\n\n"
    + "public struct Marker has store { value: u64 }\n\n"
    + "public fun new(value: u64): Marker { Marker { value } }\n",
  );
  await client("publish", dependencyPath, "--gas-budget", GAS_BUDGET);
  await replaceIn(join(corePath, "Move.toml"), "[environments]",
    '[dependencies]\nrunbook_dependency = { local = "../dependency" }\n\n[environments]');
  await replaceIn(join(corePath, "sources/versioning.move"),
    "public macro fun breaking_version(): u64 {\n    1\n}",
    "public macro fun breaking_version(): u64 {\n    2\n}");
  await replaceIn(join(corePath, "sources/vault.move"),
    "/// Share a new vault;",
    "public(package) fun uid_mut<Asset, Share>(vault: &mut Vault<Asset, Share>): &mut UID {\n"
    + "    &mut vault.id\n}\n\n/// Share a new vault;");
  await writeFile(join(corePath, "sources/extension.move"),
    "module upshift_vault::extension;\n\n"
    + "use runbook_dependency::marker;\n"
    + "use upshift_vault::{auth::Auth, registry::Registry, roles::OwnerRole, vault::Vault};\n\n"
    + "public struct ExtensionKey() has copy, drop, store;\n\n"
    + "public fun attach<Asset, Share>(\n"
    + "    vault: &mut Vault<Asset, Share>,\n"
    + "    registry: &Registry,\n"
    + "    _auth: &Auth<Share, OwnerRole>,\n"
    + "    value: u64,\n"
    + ") {\n"
    + "    registry.assert_valid_version();\n"
    + "    sui::dynamic_field::add(vault.uid_mut(), ExtensionKey(), marker::new(value));\n"
    + "}\n",
  );
  const upgradeRecord = join(records, "core/upgrade-2.json");
  const upgraded = await admin.record(upgradeRecord,
    "upgrade", corePath, "--upgrade-capability", upgradeCap.objectId,
  );
  const latest = await read.published(upgradeRecord);
  assert.equal(latest, publishedPackage(upgraded, "extension"));
  // The runbooks read the latest CORE from the UpgradeCap.
  assert.equal((await client("object", upgradeCap.objectId)).content.package, latest);
  await recordPublication(corePath, upgradeRecord);
  const publication = await readFile(join(corePath, "Published.toml"), "utf8");
  assert(publication.includes(`published-at = "${latest}"\noriginal-id = "${core}"\nversion = 2\n`), publication);
  assert(publication.includes(`upgrade-capability = "${upgradeCap.objectId}"`), publication);
  await verifySource(corePath);
  console.log("  PASS  ADMIN upgrades; Published.toml records version 2");

  // Until retirement both versions run. The earlier one keeps its own marker, so it retires nothing.
  await client(...deposit(core, await mint(DEPOSIT)));
  // `user` holds no Registry role: any address may retire.
  const retire = (pkg) => client(
    "ptb", "--move-call", `${pkg}::registry::retire_older_versions`, `@${registryId}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  const minVersion = async () => (await client("object", registryId)).content.versioning.min_version;
  assert.deepEqual(emitted(await retire(core), core, "MinVersionRaised"), []);
  assert.equal(await minVersion(), "1");
  const retireRecord = join(records, "core/upgrade-2-retire.json");
  const retireStep = ["ptb", "--move-call", `${latest}::registry::retire_older_versions`, `@${registryId}`, "--json"];
  const retired = await recordRun(retireRecord, ...retireStep);
  assert.deepEqual(emitted(retired, core, "MinVersionRaised"), [
    { registry_id: registryId, previous_min_version: "1", min_version: "2" },
  ]);
  assert.equal(await minVersion(), "2");
  // Run again, the step keeps the record of the raise instead of one without the event.
  await refused(runAndRecord(retireRecord, ...retireStep), /already holds a successful transaction/);
  assert.deepEqual(JSON.parse(await readFile(retireRecord, "utf8")), retired);
  console.log("  PASS  a rerun of the retirement keeps the record of the raise");
  assert.deepEqual(emitted(await retire(latest), core, "MinVersionRaised"), []);
  assert.equal((await client("object", upgradeCap.objectId)).content.version, "2");
  const old = await admin.build(
    "ptb", "--move-call", `${core}::registry::assert_valid_version`, `@${registryId}`,
  );
  assert.match(old.stdout, /failure due to MoveAbort.*Identifier\("versioning"\)/);
  const payment = await mint(DEPOSIT);
  await reject("versioning::EVersionRetired", ...deposit(core, payment));
  await client(...deposit(latest, payment));
  await owner.run(
    "ptb", ...ownerAuth(latest),
    "--move-call", `${latest}::extension::attach${types}`,
    `@${vaultId}`, `@${registryId}`, "owner_auth", "7",
  );
  const fields = (await client("dynamic-field", vaultId)).dynamicFields;
  assert(fields.some((field) => field.name.name === `${latest}::extension::ExtensionKey`),
    JSON.stringify(fields.map((field) => field.name)));
  console.log("  PASS  retirement stops the earlier package; the new module works on an old vault");

  // === incident-response.md ===
  console.log("\nincident-response.md");
  // A compromised Operator under-reports deployed AUM; the Owner pauses and revokes it.
  await operator.run(...operatorCall(latest, "operator_update_aum", String(DEPLOYED * 96n / 100n), CLOCK));
  const contained = await owner.run(
    "ptb", ...ownerAuth(latest),
    ...ownerCall(latest, "pause"),
    ...ownerCall(latest, "revoke_operator", `@${operator.address}`),
  );
  assert.equal(emitted(contained, core, "Paused").length, 1);
  assert.equal(emitted(contained, core, "RoleRevoked").length, 1);
  const blocked = await mint(DEPOSIT);
  await reject("vault::EPaused", ...deposit(latest, blocked));
  const revoked = await operator.build(...operatorCall(latest, "operator_update_aum", String(DEPLOYED), CLOCK));
  assert.match(revoked.stdout, /failure due to MoveAbort.*Identifier\("auth"\).*Some\("new"\)/);

  // While paused no report may raise AUM, so the Owner corrects it and reopens in one transaction.
  const corrected = await owner.run(
    "ptb", ...ownerAuth(latest),
    ...ownerCall(latest, "grant_operator", `@${owner.address}`),
    "--move-call",
    `${latest}::vault::auth<${assetType},${shareType},${core}::roles::OperatorRole>`,
    `@${vaultId}`, `@${registryId}`, "--assign", "operator_auth",
    ...ownerCall(latest, "unpause"),
    ...ownerCall(latest, "set_aum_limits", "10000", "10000"),
    ...ownerCall(latest, "set_aum_cumulative_limits", "10000", "10000"),
    "--move-call", `${latest}::vault::operator_update_aum${types}`,
    `@${vaultId}`, `@${registryId}`, "operator_auth", String(DEPLOYED), CLOCK,
    ...ownerCall(latest, "set_aum_limits", AUM_INCREASE_BPS, AUM_DECREASE_BPS),
    ...ownerCall(latest, "set_aum_cumulative_limits", "1000", "500"),
    ...ownerCall(latest, "revoke_operator", `@${owner.address}`),
  );
  assert.equal(emitted(corrected, core, "AumUpdated").length, 1);
  const recovered = await vault();
  assert.equal(recovered.deployed_aum, String(DEPLOYED));
  assert.equal(recovered.paused, false);
  assert.equal(recovered.aum_limits.increase_bps, AUM_INCREASE_BPS);
  assert.equal(recovered.aum_limits.cumulative_decrease_bps, "500");
  await client(...deposit(latest, blocked));
  console.log("  PASS  pause and revoke, then correct AUM and reopen in one transaction");

  // The Owner hands the vault to a new address, which accepts within 24 hours.
  await owner.run("ptb", ...ownerAuth(latest), ...ownerCall(latest, "nominate_owner", `@${successor.address}`, CLOCK));
  const [ownerLine, nomineeLine, ...others] = await read.roles(vaultId);
  assert.deepEqual(ownerLine, ["OwnerRole", owner.address]);
  assert.equal(nomineeLine[1], successor.address);
  assert.match(nomineeLine[2], /^nominated until \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/);
  assert.deepEqual(others, []);
  await successor.run(
    "ptb", "--move-call", `${latest}::vault::accept_owner${types}`,
    `@${vaultId}`, `@${registryId}`, CLOCK,
  );
  assert.equal((await vault()).roles.owner, successor.address);
  assert.deepEqual(await read.roles(vaultId), [["OwnerRole", successor.address]]);
  // build_tx names the aborting module and function, and writes no bytes to sign; auth::new aborts
  // only for a missing role.
  const stale = await owner.build("ptb", ...ownerAuth(latest));
  assert.notEqual(stale.status, 0);
  assert.match(stale.stdout, /failure due to MoveAbort.*Identifier\("auth"\).*Some\("new"\)/);
  await assert.rejects(readFile(join(stale.work, "tx.b64")));
  console.log("  PASS  the Owner hands the vault to a new address");
}

console.log("test_runbooks: the runbooks on a temporary local Sui network, signed by keys apart from the client.");
await withLocalNetwork("upshift-runbooks-", verifyRunbooks);
