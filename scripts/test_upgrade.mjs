#!/usr/bin/env node
// Check that the working tree can upgrade each network's latest release, on a temporary local Sui
// network with its own keys; the user's wallet and the public networks are never used. A release is
// a tag `release/<network>/v<N>` that the publish and upgrade runbooks create. For each network's
// highest tag, the core package at that commit is published, a Coin vault takes a deposit, and the
// working tree upgrades it under the compatibility check:
//   the upgrade passes the compatibility check, or the script names the tag it cannot upgrade from;
//   when the working tree raised `breaking_version!()`, retirement through the new package stops
//     the release and the new package still deposits into the release's vault; otherwise both
//     packages deposit.
// Before the first release, with no tag and no network in the core package's Published.toml, it
// checks nothing more.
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
const TAG_FORM = "release/<network>/v<N>";

const pass = (text) => console.log(`  PASS  ${text}`);
const git = (...args) => command(["git", "-C", ROOT, ...args]);

// The networks the core package's Published.toml records, which the runbooks commit after tagging.
async function publishedNetworks() {
  const path = join(ROOT, "packages/upshift_vault/Published.toml");
  if (!existsSync(path)) return [];
  return [...(await readFile(path, "utf8")).matchAll(/^\[published\.([^\]]+)\]/gm)].map(
    (match) => match[1],
  );
}

// The highest release tag of each network, one baseline per commit; none before the first release.
async function baselines() {
  const latest = new Map();
  for (const tag of (await git("tag", "--list", "release/*/v*")).split("\n")) {
    const match = tag.match(/^release\/([^/]+)\/v(\d+)$/);
    if (match && Number(match[2]) > (latest.get(match[1])?.version ?? 0)) {
      latest.set(match[1], { tag, version: Number(match[2]) });
    }
  }
  if (latest.size === 0) {
    const networks = await publishedNetworks();
    assert.equal(
      networks.length,
      0,
      `Published.toml records ${networks.join(", ")}, but no release tag was found; expected a tag of the form ${TAG_FORM}, such as release/testnet/v1`,
    );
  }
  const byCommit = new Map();
  for (const { tag } of latest.values()) {
    const commit = (await git("rev-list", "-n", "1", tag)).trim();
    byCommit.set(commit, [...(byCommit.get(commit) ?? []), tag]);
  }
  return [...byCommit].map(([commit, tags]) => ({ commit, name: tags.join(", ") }));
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
    await publishPas(client, pasCopies, publish);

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
    await usePasCopies(join(corePath, "Move.toml"), pasCopies);
    const releaseMarker = await breakingVersion(corePath);
    const published = await publish(corePath);
    const core = publishedPackage(published, "registry");
    const owner = published.transaction.data.sender;
    const registryId = created(published, `${core}::registry::Registry`).objectId;
    const upgradeCap = created(published, "0x2::package::UpgradeCap").objectId;

    // 3. A Coin vault with one deposit, made through the release.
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
    const types = `<${asset.type},${share.type}>`;

    // No cooldown. Types name the defining package, calls any package of the line; these public
    // functions exist in every version.
    const creation = await ptb(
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
      `${core}::coin_entry::create_vault_and_share${types}`,
      `@${registryId}`,
      `@${share.treasury}`,
      `@${share.metadata}`,
      `@${asset.currency}`,
      `@${share.currency}`,
      "authorization",
      "params",
      CLOCK,
    );
    const vaults = creation.objectChanges.filter(
      (change) =>
        change.type === "created" && change.objectType.startsWith(`${core}::vault::Vault<`),
    );
    assert.equal(vaults.length, 1, JSON.stringify(vaults));
    const vaultId = vaults[0].objectId;
    const depositThrough = (pkg, payment) => [
      "--move-call",
      `${pkg}::coin_entry::deposit${types}`,
      `@${vaultId}`,
      `@${registryId}`,
      `@${payment}`,
      "--assign",
      "shares",
      "--transfer-objects",
      "[shares]",
      `@${owner}`,
    ];
    await ptb(...depositThrough(core, await mint(asset)));
    pass(`${name}: the release at ${core} took a deposit of ${DEPOSIT} into a Coin vault`);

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
        ...depositThrough(core, await mint(asset)),
        "--sender",
        `@${owner}`,
        "--gas-budget",
        GAS_BUDGET,
        "--json",
      );
      await ptb(...depositThrough(latest, await mint(asset)));
      pass(
        `${name}: after retirement the release aborts with EVersionRetired and the working tree deposits into its vault`,
      );
    } else {
      await ptb(...depositThrough(core, await mint(asset)));
      await ptb(...depositThrough(latest, await mint(asset)));
      pass(`${name}: the marker is unchanged, so the release and the working tree both deposit`);
    }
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
