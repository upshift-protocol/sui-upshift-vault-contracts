#!/usr/bin/env node
// Check that the working tree can upgrade each network's latest release, on a temporary local Sui
// network with its own keys; the user's wallet and the public networks are never used. A release is
// a tag `release/<network>/v<N>` that the publish and upgrade runbooks create. For each network's
// highest tag, the core package at that commit is published, a Coin vault and a PAS vault take a
// deposit each, and the working tree upgrades it under the compatibility check:
//   the upgrade passes the compatibility check, or the script names the tag it cannot upgrade from;
//   when the working tree raised `breaking_version!()`, retirement through the new package stops
//     the release and the new package still deposits into the release's vaults; otherwise both
//     packages deposit;
//   the PAS deposits count in the holder's allocation that the release created.
// Each version that the core package's Published.toml records needs its tag, so an untagged publish
// fails here. Before the first release there is neither, and it checks nothing more.
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { mkdir, readFile, rename, rm } from "node:fs/promises";
import { join } from "node:path";
import {
  ROOT,
  command,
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

const pass = (text) => console.log(`  PASS  ${text}`);
const git = (...args) => command(["git", "-C", ROOT, ...args]);

// The version that the core package's Published.toml records for each network. The runbooks
// commit it after tagging the release.
async function publishedVersions() {
  const path = join(ROOT, "packages/upshift_vault/Published.toml");
  const versions = new Map();
  if (!existsSync(path)) return versions;
  let network;
  for (const line of (await readFile(path, "utf8")).split("\n")) {
    if (line.startsWith("[")) network = line.match(/^\[published\.([^\]]+)\]$/)?.[1];
    const version = line.match(/^version = (\d+)$/)?.[1];
    if (network && version) versions.set(network, Number(version));
  }
  return versions;
}

// The highest release tag of each network, one baseline per commit; none before the first release.
async function baselines() {
  const tags = (await git("tag", "--list", "release/*/v*")).split("\n").filter(Boolean);
  for (const [network, version] of await publishedVersions()) {
    const tag = `release/${network}/v${version}`;
    assert(
      tags.includes(tag),
      `Published.toml records ${network} at version ${version}, but the tag ${tag} is missing; tag the published commit as the runbooks do`,
    );
  }
  const latest = new Map();
  for (const tag of tags) {
    const match = tag.match(/^release\/([^/]+)\/v(\d+)$/);
    if (match && Number(match[2]) > (latest.get(match[1])?.version ?? 0)) {
      latest.set(match[1], { tag, version: Number(match[2]) });
    }
  }
  const byCommit = new Map();
  for (const { tag } of latest.values()) {
    const commit = (await git("rev-list", "-n", "1", tag)).trim();
    byCommit.set(commit, [...(byCommit.get(commit) ?? []), tag]);
  }
  return [...byCommit].map(([commit, tags]) => ({ commit, name: tags.join(", ") }));
}

// The PAS revision that the package's Move.toml pins.
async function pasRevision(packagePath) {
  const manifest = await readFile(join(packagePath, "Move.toml"), "utf8");
  return manifest.match(/^pas = \{.*\brev = "([0-9a-f]{40})"/m)?.[1];
}

// The package's compatibility marker.
async function breakingVersion(packagePath) {
  const source = await readFile(join(packagePath, "sources/versioning.move"), "utf8");
  const match = source.match(/macro fun breaking_version\(\): u64 \{\s*(\d+)\s*\}/);
  assert(match, `${packagePath} has no breaking_version`);
  return Number(match[1]);
}

const verifyUpgradeFrom =
  ({ commit, name }) =>
  async ({ client, reject, temporary }) => {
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

    // 1. PAS, which the release and the working tree depend on.
    const pasCopies = await fetchPas(join(temporary, "pas-source"));
    const { pasPackage, namespace, templates } = await publishPas(client, pasCopies, publish);

    // 2. The release's core package, as it is on the network.
    const archive = join(temporary, "release.tar");
    const extracted = join(temporary, "release-source");
    await mkdir(extracted);
    await git("archive", "--format=tar", `--output=${archive}`, commit, "packages/upshift_vault");
    await command(["tar", "-xf", archive, "-C", extracted]);
    // The upgrade finds the publication by the package's path, so the release sits where the
    // working tree later replaces it. A Published.toml in the archive is the network's, not this one's.
    const corePath = join(temporary, "core");
    await rename(join(extracted, "packages/upshift_vault"), corePath);
    await rm(join(corePath, "Published.toml"), { force: true });
    // Only the working tree's PAS is published here, so the release must pin the same revision.
    assert.equal(
      await pasRevision(corePath),
      await pasRevision(join(ROOT, "packages/upshift_vault")),
      `${name} pins another PAS revision than the working tree, and this script publishes only the working tree's`,
    );
    await usePasCopies(join(corePath, "Move.toml"), pasCopies);
    const releaseMarker = await breakingVersion(corePath);
    const published = await publish(corePath);
    const core = publishedPackage(published, "registry");
    const owner = published.transaction.data.sender;
    const registryId = created(published, `${core}::registry::Registry`).objectId;
    const upgradeCap = created(published, "0x2::package::UpgradeCap").objectId;

    // 3. A Coin vault and a PAS vault with one deposit each, made through the release.
    const ptb = (...args) =>
      client("ptb", ...args, "--sender", `@${owner}`, "--gas-budget", GAS_BUDGET, "--json");
    await ptb(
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
    const mint = async (currency) =>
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
          String(DEPOSIT),
          owner,
          "--gas-budget",
          GAS_BUDGET,
        ),
        `0x2::coin::Coin<${currency.type}>`,
      ).objectId;
    const asset = await publishCurrency("asset");
    const share = await publishCurrency("share");
    const pasShare = await publishCurrency("pas_share");
    const [types, pasTypes] = [share, pasShare].map(({ type }) => `<${asset.type},${type}>`);

    // No cooldown. Types name the defining package, calls any package of the line; these public
    // functions exist in every version.
    const creationOf = (entry, vaultShare, inputs) => [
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
      `${entry}<${asset.type},${vaultShare.type}>`,
      ...inputs,
      `@${vaultShare.treasury}`,
      `@${vaultShare.metadata}`,
      `@${asset.currency}`,
      `@${vaultShare.currency}`,
      "authorization",
      "params",
      CLOCK,
    ];
    const vaultOf = (transaction) => {
      const vaults = transaction.objectChanges.filter(
        (change) =>
          change.type === "created" && change.objectType.startsWith(`${core}::vault::Vault<`),
      );
      assert.equal(vaults.length, 1, JSON.stringify(vaults));
      return vaults[0].objectId;
    };
    const vaultId = vaultOf(
      await ptb(
        ...creationOf(`${core}::coin_entry::create_vault_and_share`, share, [`@${registryId}`]),
      ),
    );
    const pasVaultId = vaultOf(
      await ptb(
        ...creationOf(`${core}::pas_entry::create_vault_and_share`, pasShare, [
          `@${registryId}`,
          `@${namespace}`,
          `@${templates}`,
        ]),
      ),
    );
    // The Owner lists itself without a limit and holds its PAS shares in its own account.
    await ptb(
      "--move-call",
      `${core}::vault::auth<${asset.type},${pasShare.type},${core}::roles::OwnerRole>`,
      `@${pasVaultId}`,
      `@${registryId}`,
      "--assign",
      "owner_auth",
      "--move-call",
      `${core}::pas_entry::set_allowed${pasTypes}`,
      `@${pasVaultId}`,
      `@${registryId}`,
      "owner_auth",
      `@${owner}`,
      "10000",
    );
    const account = created(
      await ptb(
        "--move-call",
        `${pasPackage}::account::create_and_share`,
        `@${namespace}`,
        `@${owner}`,
      ),
      `${pasPackage}::account::Account`,
    ).objectId;
    // One PTB deposits into both vaults through the given package.
    const depositThrough = async (pkg) => [
      "--move-call",
      `${pkg}::coin_entry::deposit${types}`,
      `@${vaultId}`,
      `@${registryId}`,
      `@${await mint(asset)}`,
      "--assign",
      "shares",
      "--transfer-objects",
      "[shares]",
      `@${owner}`,
      "--move-call",
      `${pkg}::pas_entry::deposit${pasTypes}`,
      `@${pasVaultId}`,
      `@${registryId}`,
      `@${await mint(asset)}`,
      `@${account}`,
      "0",
    ];
    // The assets the Owner's allocation counts as deposited.
    const depositedByOwner = async () => {
      const { dynamicFields } = await client("dynamic-field", pasVaultId);
      const entries = dynamicFields.filter(
        ({ name, fieldObject }) =>
          name.name === `${core}::pas_state::AllocationKey` && fieldObject.json.name.pos0 === owner,
      );
      assert.equal(entries.length, 1, JSON.stringify(dynamicFields));
      return BigInt(entries[0].fieldObject.json.value.deposited);
    };
    await ptb(...(await depositThrough(core)));
    assert.equal(await depositedByOwner(), DEPOSIT);
    pass(
      `${name}: the release at ${core} took a deposit of ${DEPOSIT} into a Coin vault and one into a PAS vault`,
    );

    // 4. The working tree upgrades the release under the compatibility check.
    await rm(corePath, { recursive: true });
    await copyPackage(join(ROOT, "packages/upshift_vault"), corePath);
    await usePasCopies(join(corePath, "Move.toml"), pasCopies);
    const treeMarker = await breakingVersion(corePath);
    assert(
      treeMarker >= releaseMarker,
      `The working tree's breaking_version ${treeMarker} is below ${name}'s ${releaseMarker}; the tag is for a later release`,
    );
    let upgraded;
    try {
      upgraded = await client(
        "test-upgrade",
        corePath,
        "--upgrade-capability",
        upgradeCap,
        "--build-env",
        "testnet",
        "--pubfile-path",
        pubfile,
        "--gas-budget",
        GAS_BUDGET,
        "--skip-dependency-verification",
      );
    } catch (error) {
      throw new Error(
        `The working tree cannot upgrade from the release ${name}:\n${error.message}`,
        { cause: error },
      );
    }
    const latest = publishedPackage(upgraded, "registry");
    assert.notEqual(latest, core);
    pass(`${name}: the working tree upgrades it; the new package is at ${latest}`);

    // 5. Retirement stops the release only when the working tree raised the marker.
    if (treeMarker > releaseMarker) {
      await ptb("--move-call", `${latest}::registry::retire_older_versions`, `@${registryId}`);
      await reject(
        "versioning::EVersionRetired",
        "ptb",
        ...(await depositThrough(core)),
        "--sender",
        `@${owner}`,
        "--gas-budget",
        GAS_BUDGET,
        "--json",
      );
      await ptb(...(await depositThrough(latest)));
      assert.equal(await depositedByOwner(), 2n * DEPOSIT);
      pass(
        `${name}: after retirement the release aborts with EVersionRetired and the working tree deposits into its vaults`,
      );
    } else {
      await ptb(...(await depositThrough(core)));
      await ptb(...(await depositThrough(latest)));
      assert.equal(await depositedByOwner(), 3n * DEPOSIT);
      pass(`${name}: the marker is unchanged, so the release and the working tree both deposit`);
    }
    pass(`${name}: each PAS deposit counts in the allocation that the release created`);
  };

console.log(
  "test_upgrade: the working tree's upgrade from each network's latest release on a temporary local Sui network.\n",
);
const releases = await baselines();
if (releases.length === 0) {
  pass("no release yet: no release tag, and Published.toml records no network");
}
for (const baseline of releases) {
  console.log(`${baseline.name} (${baseline.commit})`);
  await withLocalNetwork("upshift-upgrade-", verifyUpgradeFrom(baseline));
}
