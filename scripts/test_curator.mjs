#!/usr/bin/env node
// Run the curator flow in scripts/curator as a partner runs it, on a temporary local Sui network
// with its own keys; the user's wallet and the public networks are never used. A copy of the
// repository names the local network as an environment, a mock USDC and PAS are published there,
// and each script runs as a separate command from the copy's root, unattended (CURATOR_YES=1).
//   First run: fresh keys funded from the genesis wallet, the publish (a rerun publishes nothing),
//     roles from run-time inputs (a rerun changes nothing), a queued Coin vault, then the user and
//     admin sequences, and single operations that switch the vault to instant redemption.
//   Guards: mainnet needs CURATOR_MAINNET=1, and then the active chain must be mainnet.
//   Reset: the run is archived and its Published.toml entry removed, so the second run publishes
//     a new core package; then a queued PAS vault and both sequences, with a clawback and seizure.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { cp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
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
const pass = (text) => console.log(`  PASS  ${text}`);

// The local network stands in for Testnet: each copied package names it as an environment.
async function withLocalnet(manifest, chainId) {
  await writeFile(
    manifest,
    `${await readFile(manifest, "utf8")}\n[environments]\nlocalnet = "${chainId}"\n`,
  );
}

async function repositoryCopy(destination, chainId, pasCopies) {
  const skip = (path) =>
    !["build", "traces", "Published.toml", "runs", "curator.env"].includes(basename(path));
  for (const directory of ["packages", "docs", "scripts"]) {
    await cp(join(ROOT, directory), join(destination, directory), {
      recursive: true,
      filter: skip,
    });
  }
  for (const name of ["upshift_vault", "upshift_share_template"]) {
    await withLocalnet(join(destination, "packages", name, "Move.toml"), chainId);
  }
  await usePasCopies(join(destination, "packages/upshift_vault/Move.toml"), pasCopies);
}

// The runner's own CURATOR_* settings (a config, the mainnet opt-in) must not reach the test.
const baseEnv = Object.fromEntries(
  Object.entries(process.env).filter(([name]) => !name.startsWith("CURATOR_")),
);

// A curator script, run from the copy's root as the partner runs it.
function curator(repo, env) {
  return (script, ...args) =>
    new Promise((resolve) => {
      const child = spawn("bash", [join(repo, "scripts/curator", script), ...args], {
        cwd: repo,
        env: { ...baseEnv, CURATOR_YES: "1", ...env },
        stdio: ["ignore", "pipe", "pipe"],
      });
      let stdout = "";
      let stderr = "";
      child.stdout.on("data", (data) => (stdout += data));
      child.stderr.on("data", (data) => (stderr += data));
      child.on("close", (status) => resolve({ status, stdout, stderr }));
    });
}

async function verifyCurator({ client, temporary, clientArgs }) {
  const clientConfig = dirname(clientArgs[clientArgs.indexOf("--client.config") + 1]);
  const funder = await client("active-address");
  const repo = join(temporary, "repo");

  // PAS, from copies that name the network, and the repository copy built against them.
  const chain = (await command([...clientArgs, "chain-identifier", "--format", "hex"])).trim();
  const fetched = await fetchPas(join(temporary, "pas-source"));
  const pasCopies = { pas: join(temporary, "pas"), ptb: join(temporary, "ptb") };
  for (const name of ["pas", "ptb"]) {
    await copyPackage(fetched[name], pasCopies[name]);
    await withLocalnet(join(pasCopies[name], "Move.toml"), chain);
  }
  const { namespace, templates } = await publishPas(client, pasCopies, (path) =>
    client("publish", path, "--gas-budget", GAS_BUDGET),
  );
  await repositoryCopy(repo, chain, pasCopies);

  // A mock USDC with 6 decimals, from the share template, minted to the genesis wallet.
  const assetPath = join(temporary, "usdc");
  await copyPackage(join(ROOT, "packages/upshift_share_template"), assetPath);
  const source = join(assetPath, "sources/share.move");
  await writeFile(
    source,
    (await readFile(source, "utf8")).replace("const DECIMALS: u8 = 9;", "const DECIMALS: u8 = 6;"),
  );
  const assetPublished = await client(
    "test-publish",
    assetPath,
    "--build-env",
    "testnet",
    "--pubfile-path",
    join(temporary, "published_usdc.toml"),
    "--gas-budget",
    GAS_BUDGET,
    "--skip-dependency-verification",
  );
  const assetPackage = publishedPackage(assetPublished, "share");
  const asset = `${assetPackage}::share::SHARE`;
  const assetCreated = await client(
    "ptb",
    "--move-call",
    `${assetPackage}::share::create_share`,
    `@${created(assetPublished, `${assetPackage}::share::ShareCreatorCap`).objectId}`,
    "@0xc",
    "--assign",
    "caps",
    "--transfer-objects",
    "[caps.0, caps.1]",
    `@${funder}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  const treasury = created(assetCreated, `0x2::coin::TreasuryCap<${asset}>`).objectId;
  const assetCurrency = created(assetCreated, `0x2::coin_registry::Currency<${asset}>`).objectId;
  await client(
    "call",
    "--package",
    "0x2",
    "--module",
    "coin",
    "--function",
    "mint_and_transfer",
    "--type-args",
    asset,
    "--args",
    treasury,
    "100000000",
    funder,
    "--gas-budget",
    GAS_BUDGET,
  );

  const config = join(repo, "scripts/curator/curator.env");
  const example = await readFile(join(repo, "scripts/curator/curator.example.env"), "utf8");
  await writeFile(
    config,
    example.replace("NETWORK=testnet", "NETWORK=localnet").replace("FUNDER=", `FUNDER=${funder}`) +
      `ASSET=${asset}\nASSET_CURRENCY=${assetCurrency}\n` +
      `PAS_NAMESPACE=${namespace}\nPAS_TEMPLATES=${templates}\n`,
  );
  const run = curator(repo, { SUI_CONFIG_DIR: clientConfig });
  const ok = async (script, ...args) => {
    const result = await run(script, ...args);
    assert.equal(
      result.status,
      0,
      `${script} ${args.join(" ")}\n${result.stdout}\n${result.stderr}`,
    );
    return result.stdout;
  };
  const fails = async (runner, pattern, script, ...args) => {
    const result = await runner(script, ...args);
    assert.notEqual(result.status, 0, `${script} should have failed\n${result.stdout}`);
    assert.match(result.stderr, pattern);
  };
  const corePackage = async () =>
    publishedPackage(
      JSON.parse(await readFile(join(runDir, "deployments/core/publish.json"), "utf8")),
      "vault",
    );
  const env = async () =>
    Object.fromEntries(
      (await readFile(config, "utf8"))
        .split("\n")
        .filter((line) => /^[A-Z_]+=./.test(line))
        .map((line) => line.split("=")),
    );
  const runDir = join(repo, "scripts/curator/runs/localnet/current");
  // Every record of the current run, and the event types they emitted.
  const records = async () => {
    const files = (await readdir(runDir, { recursive: true })).filter(
      (f) => f.endsWith(".json") && !f.startsWith("share/"),
    );
    return Promise.all(
      files.map(async (f) => ({ f, json: JSON.parse(await readFile(join(runDir, f), "utf8")) })),
    );
  };
  const events = async () =>
    new Set(
      (await records()).flatMap(({ json }) =>
        (json.events ?? []).map((e) => e.type.replace(/<.*/, "").split("::").at(-1)),
      ),
    );
  const allSucceeded = async () => {
    for (const { f, json } of await records()) {
      assert.equal(json.effects?.status?.status, "success", `${f} did not succeed`);
    }
  };
  const publishedEntry = async () => {
    try {
      return (await readFile(join(repo, "packages/upshift_vault/Published.toml"), "utf8")).includes(
        "[published.localnet]",
      );
    } catch {
      return false;
    }
  };

  // === First run: a queued Coin vault ===
  console.log("\nfirst run: Coin vault, queued");
  await ok("00_accounts.sh", "keys");
  const roles = await env();
  for (const role of ["ADMIN", "CREATOR", "OWNER", "OPERATOR", "USER_A", "USER_B", "FINALIZER"]) {
    assert.match(roles[role] ?? "", /^0x[0-9a-f]{64}$/, `${role} was not filled in`);
  }
  await ok("00_accounts.sh", "fund");
  pass("00: a new key for each empty role, funded from FUNDER's Coin objects in one PTB");

  await ok("01_publish.sh");
  assert.match(await ok("01_publish.sh"), /skip .*publish\.json: done already/);
  assert(await publishedEntry());
  const firstPackage = await corePackage();
  pass(`01: ADMIN published ${firstPackage}; a rerun publishes nothing`);

  await ok("02_grant_roles.sh", "--vault-creator", "CREATOR", "--protocol-admin", "OPERATOR");
  assert.match(
    await ok("02_grant_roles.sh", "--vault-creator", "CREATOR", "--protocol-admin", "OPERATOR"),
    /nothing to change/,
  );
  pass("02: VaultCreator and a second ProtocolAdmin from run-time inputs; a rerun changes nothing");

  await ok("03_create_vault.sh", "--kind", "coin", "--mode", "queued", "--timelock-ms", "5000");
  pass("03: a queued Coin vault from the defaults and one override");
  await ok("04_user.sh", "all");
  assert.match(await ok("05_admin.sh", "all"), /a deposit while paused: refused, as expected/);
  // Rerunning a finished sequence sends nothing.
  assert.doesNotMatch(await ok("04_user.sh", "all"), /^== /m);
  await allSucceeded();
  const coinEvents = await events();
  for (const name of [
    "Deposited",
    "WithdrawalRequested",
    "WithdrawalCancelled",
    "WithdrawalExpedited",
    "WithdrawalFinalized",
    "OperatorWithdrew",
    "OperatorDeposited",
    "AumUpdated",
    // No ManagementFeeCharged or FeesCollected: over this test's minutes the management fee on
    // 1.5 USDC rounds to 0, and only it and instant-redemption fees are collected (a performance
    // fee is paid when charged).
    "PerformanceFeeCharged",
    "ChangeScheduled",
    "ChangeCancelled",
    "ChangeExecuted",
    "Paused",
    "Unpaused",
    "ConfigUpdated",
  ]) {
    assert(coinEvents.has(name), `the Coin run emitted no ${name}`);
  }
  pass("04 + 05 all: every step succeeded, and a rerun sends nothing");

  await ok("05_admin.sh", "detach-queue");
  await ok("04_user.sh", "redeem", "100000", "--as", "USER_B");
  assert.match(await ok("04_user.sh", "balance", "--as", "USER_B"), /shares/);
  const ops = (await readdir(join(runDir, "ops"))).filter((f) => f.endsWith(".json")).sort();
  assert.deepEqual(ops, ["001-detach-queue.json", "002-redeem.json"]);
  pass("single ops: detach the queue, then an instant redemption, numbered in ops/");

  // === Guards ===
  console.log("\nguards");
  const mainnet = join(repo, "scripts/curator/mainnet.env");
  await writeFile(
    mainnet,
    (await readFile(config, "utf8")).replace("NETWORK=localnet", "NETWORK=mainnet"),
  );
  const onMainnet = { SUI_CONFIG_DIR: clientConfig, CURATOR_CONFIG: mainnet };
  await fails(curator(repo, onMainnet), /CURATOR_MAINNET=1/, "01_publish.sh");
  await fails(curator(repo, { ...onMainnet, CURATOR_MAINNET: "1" }), /not mainnet/, "reset.sh");
  await fails(run, /unknown operation/, "05_admin.sh", "no-such-op");
  pass("mainnet needs CURATOR_MAINNET=1 and a mainnet chain; an unknown op is refused");

  // A runbook's bytes awaiting signatures at the root: no step overwrites them, and reset keeps them.
  const foreign = join(repo, "tx.b64");
  await writeFile(foreign, "RUNBOOK_BYTES");
  await fails(run, /did not build/, "05_admin.sh", "pause");

  // === Reset and a second run: a queued PAS vault ===
  console.log("\nreset, then a PAS vault");
  await ok("reset.sh");
  const archives = await readdir(join(repo, "scripts/curator/runs/localnet/archive"));
  assert.equal(archives.length, 1);
  assert(!(await publishedEntry()), "Published.toml still records localnet");
  assert.equal(await readFile(foreign, "utf8"), "RUNBOOK_BYTES");
  await rm(foreign);
  pass(
    `reset: the run is in archive/${archives[0]}, Published.toml has no localnet entry, and another's tx.b64 is untouched`,
  );

  await ok("01_publish.sh");
  const secondPackage = await corePackage();
  assert.notEqual(secondPackage, firstPackage);
  await ok("02_grant_roles.sh", "--vault-creator", "CREATOR");
  await ok("03_create_vault.sh", "--kind", "pas", "--symbol", "CURPAS", "--timelock-ms", "5000");
  assert.match(
    await ok("04_user.sh", "all"),
    /a transfer to an unlisted address \(OWNER\): refused, as expected/,
  );
  assert.match(await ok("05_admin.sh", "all"), /a deposit while paused: refused, as expected/);
  await allSucceeded();
  const pasEvents = await events();
  for (const name of [
    "PasVaultCreated",
    "AllocationUpdated",
    "DepositedSet",
    "SharesSeized",
    "WithdrawalFinalized",
    "WithdrawalCancelled",
  ]) {
    assert(pasEvents.has(name), `the PAS run emitted no ${name}`);
  }
  pass(`second run: a new core package ${secondPackage}, a PAS vault, both sequences`);
  assert.match(await ok("status.sh", "--markdown"), /\| PAS Policy \| `0x[0-9a-f]+` \|/);
  pass("status.sh --markdown lists the run's IDs");
}

console.log(
  "test_curator: the curator flow, twice with a reset, on a temporary local Sui network.",
);
await withLocalNetwork("upshift-curator-", verifyCurator);
