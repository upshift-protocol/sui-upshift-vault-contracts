#!/usr/bin/env node
// Run the runbooks in docs/runbooks as written, on a temporary local Sui network with its own keys;
// the user's wallet and the public networks are never used. A copy of the repository names the
// local network as an environment, and each runbook's blocks run there in one bash session, with
// only the `0x...` and other example values replaced. The signing addresses keep their keys in the
// client's keystore, so `sign_tx` signs as a hot wallet would; one step is signed outside the
// block, as a wallet's signer runs it. What a runbook leaves to holders,
// such as deposits and requests, the test does itself, and it checks what each step did.
//   initial-publish.md: ADMIN publishes and holds ProtocolAdmin and the UpgradeCap; CREATOR is
//     granted, and a second ProtocolAdmin is proposed and accepts; the release is tagged (the copy
//     is a throwaway git repository with no remote, so the tag runs and its push is skipped); in
//     the fallback, a deployer key proposes ADMIN, ADMIN accepts, and the deployer steps down and
//     hands over the UpgradeCap, and a rerun or another network publishes nothing.
//   create-vault.md: an immutable share package and its currency, after another object as the
//     asset's Currency is refused and a source with other decimals is neither built nor
//     published; a vault created by CREATOR, accepted and set up by the Owner, read again in a
//     new shell, and a deposit's dry run; then creation and setup in one transaction, which fails
//     without its last call; then a PAS vault, whose list is empty until the Owner lists addresses
//     (settings.md), set_deposited and the allocation read, and the Owner's seizure from an
//     account and from a pending request (incident-response.md).
//   operations.md: capital out and back, gains reported and performance fees charged, a request
//     brought forward and finalized by an address with no role, fees collected; the events add up
//     to the vault's ledger.
//   settings.md: settings, fee recipients, fee rates and metadata changed; a management-fee rate
//     waits for its timelock on one vault, shown by settings until it is cancelled, and applies at
//     once on the other; a nomination withdrawn; VaultCreatorRole handed over.
//   upgrade.md: an upgrade that adds a dependency, a module and a dynamic field on an existing
//     vault; retirement stops the earlier package, and its rerun keeps the record of the raise;
//     the upgrade is tagged.
//   incident-response.md: pause, signed outside the block, and revoke, then correct AUM and reopen in
//     one transaction, and a correction above twice AUM one doubling at a time; a Pauser pauses
//     but cannot unpause; the Owner hands the vault over, after which the old Owner's build_tx
//     writes no bytes.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { access, cp, mkdir, readFile, writeFile } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
import {
  ROOT,
  command,
  copyPackage,
  created,
  emitted,
  fetchPas,
  otherAddress,
  publishPas,
  publishedPackage,
  quote,
  usePasCopies,
  withLocalNetwork,
} from "./lib/sui_localnet.mjs";

const GAS_BUDGET = "500000000";
const CLOCK = "@0x6";
const DEPOSIT = 1_000_000_000n;
const DEPLOYED = 600_000_000n;
// The gain the Operator reports on deployed capital, and the shares then queued for withdrawal.
const GAIN = 30_000_000n;
const REQUESTED = 400_000_000n;

// The `sh` code blocks of a runbook, each under the heading it follows.
async function runbook(name) {
  const blocks = [];
  let heading = "";
  let lines = null;
  for (const line of (await readFile(join(ROOT, "docs/runbooks", name), "utf8")).split("\n")) {
    if (lines === null && /^#{1,4} /.test(line)) heading = line.replace(/^#+ /, "");
    if (lines === null && line.trim() === "```sh") lines = [];
    else if (lines !== null && line.trim() === "```") {
      blocks.push({ heading, code: lines.join("\n") });
      lines = null;
    } else if (lines !== null) lines.push(line);
  }
  return (heading, index = 0) => {
    const found = blocks.filter((block) => block.heading === heading);
    assert(found[index], `${name} has no block ${index} under "${heading}"`);
    return found[index].code;
  };
}

// The commands of a block, each with its continued lines. An assignment whose name `values` holds
// gets that value; one left with an example value such as `0x...` fails the test.
function commands(code, values) {
  const out = [];
  let current = "";
  for (const raw of code.split("\n")) {
    const line = raw.trim();
    if (!current && (line === "" || line.startsWith("#"))) continue;
    const assignment = current ? null : line.match(/^([A-Z_][A-Z0-9_]*)=(\S*)/);
    if (assignment && assignment[1] in values) {
      out.push(`${assignment[1]}=${quote(values[assignment[1]])}`);
      continue;
    }
    assert(!assignment?.[2].includes("..."), `no value for ${assignment?.[1]}`);
    current = current ? `${current}\n${raw}` : line;
    if (!line.endsWith("\\")) {
      out.push(current);
      current = "";
    }
  }
  return out;
}

// One bash process at the repository copy's root, as an operator's terminal is: variables and
// functions persist from one command to the next.
class Session {
  constructor(cwd, env) {
    this.process = spawn("bash", ["--norc", "--noprofile"], {
      cwd,
      env: { ...process.env, ...env },
    });
    this.values = { NETWORK: "localnet" };
    this.stdout = "";
    this.stderr = "";
    this.process.stdout.on("data", (data) => {
      this.stdout += data;
      this.wake?.();
    });
    this.process.stderr.on("data", (data) => {
      this.stderr += data;
      this.wake?.();
    });
    this.process.on("exit", (code) => {
      this.exited = code ?? "a signal";
      this.wake?.();
    });
  }

  async run(script) {
    const mark = `__done_${Math.random().toString(36).slice(2)}`;
    this.stdout = "";
    this.stderr = "";
    this.process.stdin.write(
      `{ ${script}\n} < /dev/null\nprintf '\\n${mark} %s\\n' "$?"\necho ${mark} >&2\n`,
    );
    for (;;) {
      const done = this.stdout.match(new RegExp(`\\n${mark} (\\d+)\\n`));
      assert(
        this.exited === undefined,
        `the shell exited with ${this.exited}\n${this.stdout}${this.stderr}`,
      );
      if (done && this.stderr.includes(`${mark}\n`)) {
        return {
          status: Number(done[1]),
          stdout: this.stdout.slice(0, done.index),
          stderr: this.stderr.slice(0, this.stderr.indexOf(`${mark}\n`)),
        };
      }
      await new Promise((resolve) => {
        this.wake = resolve;
      });
    }
  }

  // Run a runbook block. With `fails`, the first command that matches it must fail, and the block
  // stops there.
  async block(code, { values = {}, replace = [], skip = () => false, fails } = {}) {
    for (const [from, to] of replace) {
      assert(code.includes(from), `the block does not contain ${from}`);
      code = code.replaceAll(from, to);
    }
    let stdout = "";
    for (const step of commands(code, { ...this.values, ...values })) {
      if (skip(step)) continue;
      const result = await this.run(step);
      stdout += result.stdout;
      if (fails && fails.test(step)) {
        assert.notEqual(result.status, 0, `${step}\n${result.stdout}`);
        return { stdout, failure: result };
      }
      assert.equal(result.status, 0, `${step}\n${result.stdout}${result.stderr}`);
    }
    assert(!fails, `nothing failed in ${fails}`);
    return { stdout };
  }

  async value(name) {
    return (await this.run(`printf '%s' "\${${name}}"`)).stdout;
  }

  close() {
    this.process.stdin.end();
  }
}

// A vault's ledger from its money events, oldest first, as an indexer adds them up. Every money
// event also carries the total assets and share supply after it, which the sums must match.
const LEDGER_CHANGES = {
  Deposited: (l, e) => {
    l.idle += e.assets;
    l.supply += e.shares;
  },
  Redeemed: (l, e) => {
    l.idle -= e.net_assets;
    l.fees += e.fee;
    l.supply -= e.shares;
  },
  WithdrawalRequested: (l, e) => {
    l.pending += e.shares;
  },
  WithdrawalCancelled: (l, e) => {
    l.pending -= e.shares;
  },
  WithdrawalFinalized: (l, e) => {
    l.idle -= e.assets;
    l.pending -= e.shares;
    l.supply -= e.shares;
  },
  OperatorWithdrew: (l, e) => {
    l.idle -= e.assets;
    l.deployed += e.assets;
  },
  OperatorDeposited: (l, e) => {
    l.idle += e.assets;
    l.deployed -= e.assets;
  },
  AumUpdated: (l, e) => {
    l.deployed = e.new_deployed_aum;
  },
  ManagementFeeCharged: (l, e) => {
    l.fees += e.fee;
  },
  PerformanceFeeCharged: (l, e) => {
    l.idle -= e.fee;
  },
  FeesCollected: (l, e) => {
    l.idle -= e.paid;
    l.fees -= e.paid;
  },
};
function foldLedger(transactions, packageAddress, vaultId) {
  const ledger = { idle: 0n, deployed: 0n, fees: 0n, supply: 0n, pending: 0n };
  const prefix = `${packageAddress}::events::`;
  for (const { type, parsedJson } of transactions.flatMap(
    (transaction) => transaction.events ?? [],
  )) {
    const change = LEDGER_CHANGES[type.slice(prefix.length).split("<")[0]];
    if (!type.startsWith(prefix) || !change || parsedJson.vault_id !== vaultId) continue;
    const event = Object.fromEntries(
      Object.entries(parsedJson).map(([key, value]) => [
        key,
        /^\d+$/.test(value) ? BigInt(value) : value,
      ]),
    );
    change(ledger, event);
    const assets = ledger.idle + ledger.deployed - ledger.fees;
    assert.equal(event.total_assets, assets > 0n ? assets : 0n, type);
    assert.equal(event.total_supply, ledger.supply, type);
    if ("deployed_aum" in event) assert.equal(event.deployed_aum, ledger.deployed, type);
    if ("remaining" in event) assert.equal(event.remaining, ledger.fees, type);
  }
  return ledger;
}

// The local network stands in for Testnet or Mainnet: the copy names it as an environment, so the
// CLI's publish and upgrade run as they do there.
async function packageCopy(source, destination, chainId) {
  await copyPackage(source, destination);
  const manifest = join(destination, "Move.toml");
  await writeFile(
    manifest,
    `${await readFile(manifest, "utf8")}\n[environments]\nlocalnet = "${chainId}"\n`,
  );
}

// The repository as a release checkout, with the local network as an environment of each package.
// The core package depends on the PAS copies, which are already on the network.
async function repositoryCopy(destination, chainId, pasCopies) {
  const skip = (path) => !["build", "traces", "Published.toml"].includes(basename(path));
  for (const directory of ["packages", "docs", "scripts"]) {
    await cp(join(ROOT, directory), join(destination, directory), {
      recursive: true,
      filter: skip,
    });
  }
  for (const name of ["upshift_vault", "upshift_share_template"]) {
    const manifest = join(destination, "packages", name, "Move.toml");
    await writeFile(
      manifest,
      `${await readFile(manifest, "utf8")}\n[environments]\nlocalnet = "${chainId}"\n`,
    );
  }
  await usePasCopies(join(destination, "packages/upshift_vault/Move.toml"), pasCopies);
}

async function replaceIn(path, from, to) {
  const source = await readFile(path, "utf8");
  assert(source.includes(from), `${path} does not contain ${from}`);
  await writeFile(path, source.replace(from, to));
}

// A block as a wallet's signer runs it: up to build_tx, then a signature made outside the block in
// SIGNATURE, then the block from execute_and_record on, as the runbooks' README says.
async function signedOutside(sh, code, signer) {
  let built = false;
  await sh.block(code, {
    skip: (step) => {
      if (built) return true;
      built = step.startsWith("build_tx ");
      return false;
    },
  });
  assert(built, "the block has no build_tx");
  const signing = await sh.run(
    `SIGNATURE=$(sui keytool sign --address "\${${signer}}" --data "$(cat tx.b64)" --json | jq -er .suiSignature)`,
  );
  assert.equal(signing.status, 0, signing.stderr);
  let signed = false;
  return sh.block(code, {
    skip: (step) => {
      if (signed) return false;
      signed = step.startsWith("SIGNATURE=$(sign_tx ");
      return true;
    },
  });
}

// A transaction no runbook gives, signed and executed as the runbooks' steps are.
const OWNER_AUTH =
  '--move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" ' +
  '"@${VAULT}" "@${REGISTRY}" --assign owner_auth';
const ownerCall = (target, args = "") =>
  `build_tx OWNER ptb ${OWNER_AUTH} ` +
  `--move-call "\${CORE}::${target}<\${ASSET},\${SHARE}>" "@\${VAULT}" "@\${REGISTRY}" owner_auth ${args}` +
  ' && SIGNATURE=$(sign_tx OWNER) && execute_and_record result.json "${SIGNATURE}"';

async function verifyRunbooks({ client, reject, temporary, clientArgs }) {
  const chainId = (await command([...clientArgs, "chain-identifier", "--format", "hex"])).trim();
  const clientConfig = dirname(clientArgs[clientArgs.indexOf("--client.config") + 1]);
  const repo = join(temporary, "repo");
  // The client publishes the copies of PAS (which name the network, so Published.toml records it)
  // and core resolves them.
  const fetched = await fetchPas(join(temporary, "pas-source"));
  const pasCopies = { pas: join(temporary, "pas"), ptb: join(temporary, "ptb") };
  await packageCopy(fetched.pas, pasCopies.pas, chainId);
  await packageCopy(fetched.ptb, pasCopies.ptb, chainId);
  const {
    pasPackage,
    namespace: pasNamespace,
    templates: pasTemplates,
  } = await publishPas(client, pasCopies, (path) =>
    client("publish", path, "--gas-budget", GAS_BUDGET),
  );
  await repositoryCopy(repo, chainId, pasCopies);
  // The copy is a throwaway repository with one commit, so the tagging steps can run. It has no
  // remote, so each step's push is skipped.
  const gitInCopy = (...args) =>
    command([
      "git",
      "-C",
      repo,
      "-c",
      "user.name=Runbook Test",
      "-c",
      "user.email=runbook@example.invalid",
      ...args,
    ]);
  await gitInCopy("init", "--quiet");
  // No signing here, as the copy has no keys; the tag steps still run `git tag -m` as written.
  await gitInCopy("config", "user.name", "Runbook Test");
  await gitInCopy("config", "user.email", "runbook@example.invalid");
  await gitInCopy("config", "commit.gpgsign", "false");
  await gitInCopy("config", "tag.gpgsign", "false");
  await gitInCopy("commit", "--quiet", "--allow-empty", "-m", "Release commit");
  // The tag step's commands are the tag and its push, and only the tag runs.
  const tagging = async (code, tag) => {
    assert.deepEqual(commands(code, {}), [
      'git tag -m "$(release_tag)" "$(release_tag)"',
      'git push origin "$(release_tag)"',
    ]);
    await sh.block(code, { skip: (step) => /^git push /.test(step) });
    assert.equal((await gitInCopy("tag", "--list", "release/*")).trim().split("\n").at(-1), tag);
    assert.equal((await gitInCopy("cat-file", "-t", tag)).trim(), "tag");
    // This only proves the commands ran in the throwaway repository: its one commit is HEAD.
    assert.equal(
      (await gitInCopy("rev-list", "-n", "1", tag)).trim(),
      (await gitInCopy("rev-parse", "HEAD")).trim(),
    );
  };
  const user = await client("active-address");
  const subaccount = await otherAddress(client, user);
  // Signing addresses with keys in the client's keystore, each funded for gas.
  const signer = async () => {
    const { address } = JSON.parse(
      await command([
        "sui",
        "client",
        "--client.config",
        join(clientConfig, "client.yaml"),
        "new-address",
        "ed25519",
        "--json",
      ]),
    );
    await client(
      "ptb",
      "--split-coins",
      "gas",
      "[20000000000]",
      "--assign",
      "coin",
      "--transfer-objects",
      "[coin]",
      `@${address}`,
      "--gas-budget",
      GAS_BUDGET,
      "--json",
    );
    return address;
  };
  const [admin, creator, owner, operator, successor, second, pauser] = [
    await signer(),
    await signer(),
    await signer(),
    await signer(),
    await signer(),
    await signer(),
    await signer(),
  ];
  const session = (cwd) => new Session(cwd, { SUI_CONFIG_DIR: clientConfig });
  const sh = session(repo);
  const json = async (path) => JSON.parse(await readFile(join(repo, path), "utf8"));
  const result = () => json("result.json");
  const lines = (stdout) => stdout.trim().split("\n");
  const succeeds = async (script) => {
    const ran = await sh.run(script);
    assert.equal(ran.status, 0, `${script}\n${ran.stdout}${ran.stderr}`);
    return ran;
  };
  const symbol = (name) => ({ values: { SYMBOL: name } });
  // What the runbooks' settings and roles print for the object a shell variable names.
  const printed = async (name, variable) =>
    JSON.parse((await succeeds(`${name} "\${${variable}}"`)).stdout);
  // CI runs the Move tests; the runbooks' copy of that command is skipped here.
  const moveTest = (step) => /^sui move .* test /.test(step);

  // === initial-publish.md ===
  console.log("\ninitial-publish.md");
  const publishing = await runbook("initial-publish.md");
  sh.values = { ...sh.values, ADMIN: admin, CREATOR: creator, SECOND_ADMIN: second };
  await sh.block(publishing("Before you start"), { skip: moveTest });
  const published = await sh.block(publishing("1. Publish (`ADMIN`)"));
  const publishRecord = await json("deployments/localnet/core/publish.json");
  const core = publishedPackage(publishRecord, "registry");
  const registryId = created(publishRecord, `${core}::registry::Registry`).objectId;
  const upgradeCap = created(publishRecord, "0x2::package::UpgradeCap");
  assert.equal(upgradeCap.owner.AddressOwner, admin);
  assert.deepEqual(
    emitted(publishRecord, core, "RoleGranted").map((event) => event.addr),
    [admin],
  );
  assert.deepEqual(lines(published.stdout).slice(-4), [
    `CORE=${core}`,
    `ORIGINAL=${core}`,
    `REGISTRY=${registryId}`,
    `UPGRADE_CAP=${upgradeCap.objectId}`,
  ]);
  const recorded = await sh.block(publishing("2. Record the publication"));
  assert.match(
    recorded.stdout,
    /record_publication: packages\/upshift_vault\/Published.toml, \[published.localnet\]:/,
  );
  assert.match(recorded.stdout, /Source verification succeeded/);
  await sh.block(publishing("3. Grant VaultCreatorRole (`ADMIN`)"));
  assert(
    emitted(
      await json("deployments/localnet/core/grant-vault-creator.json"),
      core,
      "RoleGranted",
    )[0].role.endsWith("::roles::VaultCreatorRole"),
  );
  const secondAdmin = "4. Add a second ProtocolAdmin (`ADMIN`, then `SECOND_ADMIN`), if decided";
  await sh.block(publishing(secondAdmin, 0));
  assert.deepEqual(
    emitted(
      await json("deployments/localnet/core/propose-protocol-admin.json"),
      core,
      "ProtocolAdminProposed",
    ).map((event) => event.addr),
    [second],
  );
  // Proposed only: no role, and not counted, until SECOND_ADMIN signs.
  assert.equal((await client("object", registryId)).content.protocol_admin_count, "1");
  await sh.block(publishing(secondAdmin, 1));
  assert.deepEqual(
    emitted(
      await json("deployments/localnet/core/accept-protocol-admin.json"),
      core,
      "RoleGranted",
    ).map((event) => event.addr),
    [second],
  );
  await sh.block(publishing("5. Check"));
  const registryRoles = await printed("roles", "REGISTRY");
  assert.equal(registryRoles.type, `${core}::registry::Registry`);
  assert.deepEqual(registryRoles.roles, {
    ProtocolAdminRole: [admin, second].sort(),
    VaultCreatorRole: [creator],
  });
  const registry = (await client("object", registryId)).content;
  assert.equal(registry.protocol_admin_count, "2");
  assert.equal(registry.versioning.min_version, "1");
  const cap = (await client("object", upgradeCap.objectId)).content;
  assert.equal(Number(cap.policy), 0);
  assert.equal(cap.version, "1");
  await tagging(publishing("6. Tag the release"), "release/localnet/v1");
  console.log(
    "  PASS  ADMIN publishes and holds ProtocolAdmin and the UpgradeCap; CREATOR joins, and a second admin once it accepts; the release is tagged",
  );

  // The fallback in a checkout of its own: the client's active address deploys and hands over.
  const fallbackRepo = join(temporary, "fallback");
  await repositoryCopy(fallbackRepo, chainId, pasCopies);
  const fallback = session(fallbackRepo);
  fallback.values = { ...fallback.values, ADMIN: admin, CREATOR: creator };
  await fallback.block(publishing("Before you start"), { skip: (step) => /^sui move /.test(step) });
  const fallbackSteps = publishing("Fallback: publish from a deployer key");
  const deployerPublish = commands(fallbackSteps, {})[1];
  // Another network's NETWORK stops before anything is published.
  const elsewhere = await fallback.run(`NETWORK=testnet\n${deployerPublish}`);
  assert.match(elsewhere.stderr, /the active environment is chain [0-9a-f]+, not testnet/);
  await fallback.run("NETWORK=localnet");
  // The deployer proposes ADMIN, ADMIN accepts, then the deployer steps down.
  await fallback.block(fallbackSteps);
  await fallback.block(publishing("Fallback: publish from a deployer key", 1));
  await fallback.block(publishing("Fallback: publish from a deployer key", 2));
  const fallbackRecord = async (name) =>
    JSON.parse(await readFile(join(fallbackRepo, "deployments/localnet/core", name), "utf8"));
  const fallbackCore = publishedPackage(await fallbackRecord("publish.json"), "registry");
  assert.deepEqual(
    emitted(
      await fallbackRecord("handover-propose.json"),
      fallbackCore,
      "ProtocolAdminProposed",
    ).map((event) => event.addr),
    [admin],
  );
  assert.deepEqual(
    emitted(await fallbackRecord("handover-accept.json"), fallbackCore, "RoleGranted").map(
      (event) => event.addr,
    ),
    [admin],
  );
  const handover = await fallbackRecord("handover.json");
  assert.deepEqual(
    emitted(handover, fallbackCore, "RoleRevoked").map((event) => event.addr),
    [user],
  );
  assert.equal(
    (await client("object", await fallback.value("UPGRADE_CAP"))).owner.AddressOwner,
    admin,
  );
  // Run again, the publish executes nothing and the record stays.
  assert.match(
    (await fallback.run(deployerPublish)).stderr,
    /already holds a successful transaction/,
  );
  // The client wrote Published.toml itself; step 2 leaves it as it is.
  assert.match(
    (await fallback.block(publishing("2. Record the publication"))).stdout,
    /already holds this record/,
  );
  await reject(
    "auth::ENotAuthorized",
    "ptb",
    "--move-call",
    `${fallbackCore}::registry::auth<${fallbackCore}::roles::ProtocolAdminRole>`,
    `@${await fallback.value("REGISTRY")}`,
    "--gas-budget",
    GAS_BUDGET,
  );
  fallback.close();
  console.log(
    "  PASS  fallback: a deployer key hands all to ADMIN once ADMIN accepts; a rerun or another network publishes nothing",
  );

  // === create-vault.md ===
  console.log("\ncreate-vault.md");
  const creating = await runbook("create-vault.md");
  // The deposit asset: another currency from the template, minted to the user.
  const assetPath = join(temporary, "asset");
  await cp(join(ROOT, "packages/upshift_share_template"), assetPath, {
    recursive: true,
    filter: (path) => !["build", "traces"].includes(basename(path)),
  });
  const assetPublished = await client(
    "test-publish",
    assetPath,
    "--build-env",
    "testnet",
    "--pubfile-path",
    join(temporary, "published_asset.toml"),
    "--gas-budget",
    GAS_BUDGET,
    "--skip-dependency-verification",
  );
  const assetPackage = publishedPackage(assetPublished, "share");
  const assetType = `${assetPackage}::share::SHARE`;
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
    `@${user}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  const assetTreasury = created(assetCreated, `0x2::coin::TreasuryCap<${assetType}>`).objectId;
  const assetCurrency = created(
    assetCreated,
    `0x2::coin_registry::Currency<${assetType}>`,
  ).objectId;
  const mint = async (amount, to = user) =>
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
        assetType,
        "--args",
        assetTreasury,
        String(amount),
        to,
        "--gas-budget",
        GAS_BUDGET,
      ),
      `0x2::coin::Coin<${assetType}>`,
    ).objectId;

  // Steps 1 to 3 for a vault: its share package, published immutable, and its currency. The share's
  // module and type take the vault's names.
  const shareCurrency = async (name, title, values) => {
    const module = name.toLowerCase();
    await sh.block(creating("Before you start"), symbol(name));
    await sh.block(creating("Before you start", 1), { values });
    await sh.block(creating("1. Prepare the share package"));
    // Another object as the asset's Currency stops the block before it writes anything.
    const shareDir = join(repo, await sh.value("SHARE_DIR"));
    await sh.run('KEPT_CURRENCY="${ASSET_CURRENCY}"; ASSET_CURRENCY="${REGISTRY}"');
    const wrong = await sh.block(creating("1. Prepare the share package", 1), {
      fails: /^\[ ! -e/,
    });
    assert.match(wrong.failure.stderr, /not 0x2::coin_registry::Currency</);
    await assert.rejects(access(shareDir));
    await assert.rejects(access(`${shareDir}.new`));
    await sh.run('ASSET_CURRENCY="${KEPT_CURRENCY}"');
    await sh.block(creating("1. Prepare the share package", 1));
    await assert.rejects(access(`${shareDir}.new`));
    // The block sets the fixed constants; the name is set by hand.
    const source = join(shareDir, `sources/${module}.move`);
    const constants = await readFile(source, "utf8");
    assert(constants.includes(`const SYMBOL: vector<u8> = b"${name}";`), constants);
    assert(constants.includes("const DECIMALS: u8 = 9;"), constants);
    await replaceIn(source, 'b"Upshift Share"', `b"${title}"`);
    // Run again, as on a later network, the block stops at once and leaves the package as it is.
    await sh.block(creating("1. Prepare the share package", 1), { fails: /^\[ ! -e/ });
    assert((await readFile(source, "utf8")).includes(`b"${title}"`));
    // A source whose decimals are not this network's asset's is neither built nor published.
    await replaceIn(source, "const DECIMALS: u8 = 9;", "const DECIMALS: u8 = 6;");
    await sh.block(creating("1. Prepare the share package", 2), { fails: /^grep -qx/ });
    await sh.block(creating("2. Publish it immutable (`CREATOR`)"), { fails: /^grep -qx/ });
    await assert.rejects(access(join(repo, await sh.value("RECORD"))));
    await replaceIn(source, "const DECIMALS: u8 = 6;", "const DECIMALS: u8 = 9;");
    await sh.block(creating("1. Prepare the share package", 2));
    const publishedShare = await sh.block(creating("2. Publish it immutable (`CREATOR`)"));
    assert.match(publishedShare.stdout, /Source verification succeeded/);
    const records = await sh.value("VAULT_RECORDS");
    const share = await json(`${records}/publish-share.json`);
    assert(
      !share.objectChanges.some(
        (change) => change.type === "created" && change.objectType === "0x2::package::UpgradeCap",
      ),
      JSON.stringify(share.objectChanges),
    );
    const sharePublication = await readFile(
      join(repo, await sh.value("SHARE_DIR"), "Published.toml"),
      "utf8",
    );
    assert.doesNotMatch(sharePublication, /upgrade-capability/);
    assert.equal(
      (await client("object", await sh.value("CREATOR_CAP"))).owner.AddressOwner,
      creator,
    );
    await sh.block(creating("3. Create the currency (`CREATOR`)"));
    const type = await sh.value("SHARE");
    assert.equal(type, `${await sh.value("SHARE_PACKAGE")}::${module}::${name}`);
    return { records, type };
  };
  const decided = { FEE_RECIPIENT: owner, SUBACCOUNT: subaccount };
  sh.values = {
    ...sh.values,
    CREATOR: creator,
    OWNER: owner,
    OPERATOR: operator,
    ASSET: assetType,
    ASSET_CURRENCY: assetCurrency,
    PAS_NAMESPACE: pasNamespace,
    PAS_TEMPLATES: pasTemplates,
  };
  const first = await shareCurrency("UPV1", "Upshift Vault 1", decided);
  const createdVault = await sh.block(creating("4. Create the vault (`CREATOR`)"));
  const vaultId = await sh.value("VAULT");
  assert(createdVault.stdout.includes(`VAULT=${vaultId}`), createdVault.stdout);
  const vaultRecord = await json(`${first.records}/create-vault.json`);
  // CREATOR is the Owner until OWNER accepts.
  assert.deepEqual(
    emitted(vaultRecord, core, "VaultCreated").map((event) => event.owner),
    [creator],
  );
  assert.deepEqual(
    emitted(vaultRecord, core, "OwnerNominated").map((event) => event.nominee),
    [owner],
  );
  assert.deepEqual(
    emitted(vaultRecord, core, "RoleGranted").map((event) => event.addr),
    [operator],
  );
  await sh.block(creating("5. Accept and configure the vault (`OWNER`)"));
  const configured = await json(`${first.records}/configure.json`);
  assert.deepEqual(
    emitted(configured, core, "OwnerAccepted").map((e) => [e.previous_owner, e.new_owner]),
    [[creator, owner]],
  );
  assert.equal(emitted(configured, core, "SubaccountRegistered").length, 1);
  const vault = async (id = vaultId) => (await client("object", id)).content;
  await sh.block(creating("6. Check"));
  const decidedSettings = await printed("settings", "VAULT");
  assert.equal(decidedSettings.vault, vaultId);
  assert.equal(decidedSettings.type, `${core}::vault::Vault<${assetType},${first.type}>`);
  assert.equal(decidedSettings.paused, false);
  assert.equal(decidedSettings.deposit_cap, "100000000000");
  assert.equal(decidedSettings.subaccount_count, "1");
  assert.deepEqual(decidedSettings.fees.fee_collectors, [{ addr: owner, pct: "1000000" }]);
  const vaultRoles = await printed("roles", "VAULT");
  assert.equal(vaultRoles.object, vaultId);
  assert.equal(vaultRoles.owner, owner);
  assert.deepEqual(vaultRoles.roles, { OperatorRole: [operator] });
  console.log(
    "  PASS  the share package is immutable; CREATOR creates the vault and the Owner accepts and sets it up",
  );

  // A new shell reads the same IDs back from the records.
  const later = session(repo);
  later.values = sh.values;
  await later.block(creating("Before you start"), symbol("UPV1"));
  for (const name of [
    "CORE",
    "REGISTRY",
    "SHARE",
    "VAULT",
    "ASSET",
    "TREASURY_CAP",
    "SHARE_CURRENCY",
  ]) {
    assert.equal(await later.value(name), await sh.value(name), name);
  }
  later.close();
  // A deposit's dry run tries the holders' path and leaves the vault as it was.
  const tried = await sh.block(creating("6. Check", 1), {
    values: { HOLDER: user, CAPITAL: await mint(DEPOSIT) },
  });
  assert.match(tried.stdout, /execution status: success/i);
  assert.equal((await vault()).idle, "0");
  console.log(
    "  PASS  a new shell reads the vault back from its records; a deposit's dry run deposits nothing",
  );

  // When CREATOR is also OWNER, steps 4 and 5 are one transaction. This vault has a performance fee
  // with no watermark window and no timelock delay, so that a management-fee rate applies at once.
  sh.values = { ...sh.values, OWNER: creator };
  const combinedShare = await shareCurrency("UPV2", "Upshift Vault 2", {
    ...decided,
    PERFORMANCE_FEE_RATE: "100000",
    WATERMARK_WINDOW_MS: "0",
    TIMELOCK_DELAY_MS: "0",
  });
  const combined = creating("Steps 4 and 5 in one transaction");
  const shareVault =
    ' \\\n  --move-call "${CORE}::coin_entry::share_vault<${ASSET},${SHARE}>" vault "@${REGISTRY}"';
  assert(combined.includes(shareVault));
  // A vault cannot be dropped, so the transaction fails unless it ends by sharing the vault.
  const unshared = await sh.block(combined.replace(shareVault, ""), { fails: /^build_tx/ });
  assert.match(unshared.failure.stdout, /failure due to UnusedValueWithoutDrop/);
  await sh.block(combined);
  const combinedId = await sh.value("VAULT");
  const combinedVault = await client("object", combinedId);
  assert("Shared" in combinedVault.owner, JSON.stringify(combinedVault.owner));
  assert.equal(combinedVault.content.roles.owner, creator);
  assert.equal(combinedVault.content.queue_attached, true);
  console.log("  PASS  steps 4 and 5 in one transaction, which fails without sharing the vault");

  // A PAS vault, created by CREATOR and owned by `owner`. Its list is empty until the Owner lists
  // addresses, so no user flow runs before that.
  const coinValues = sh.values;
  sh.values = { ...sh.values, OWNER: owner };
  const pasShare = await shareCurrency("UPV3", "Upshift Vault 3", decided);
  await sh.block(creating("4. Create the vault (`CREATOR`)", 1));
  const pasVaultId = await sh.value("VAULT");
  const pasRecord = await json(`${pasShare.records}/create-vault.json`);
  const pasCreated = emitted(pasRecord, core, "PasVaultCreated");
  assert.deepEqual(
    pasCreated.map((event) => event.vault_id),
    [pasVaultId],
  );
  assert.deepEqual(
    emitted(pasRecord, core, "VaultCreated").map((event) => event.owner),
    [creator],
  );
  assert.deepEqual(
    emitted(pasRecord, core, "OwnerNominated").map((event) => event.nominee),
    [owner],
  );
  const pasVault = await client("object", pasVaultId);
  assert("Shared" in pasVault.owner);
  assert.equal(pasVault.objType, `${core}::vault::Vault<${assetType},${pasShare.type}>`);
  const policyId = pasCreated[0].policy_id;
  assert.match(
    (await client("object", policyId)).objType,
    new RegExp(`^${pasPackage}::policy::Policy<0x0*2::balance::Balance<${pasShare.type}>>$`),
  );
  await sh.block(creating("5. Accept and configure the vault (`OWNER`)"));
  assert.equal((await client("object", pasVaultId)).content.roles.owner, owner);
  const pasTypes = `<${assetType},${pasShare.type}>`;
  const ptbAs = (who, ...args) =>
    client("ptb", ...args, "--sender", `@${who}`, "--gas-budget", GAS_BUDGET, "--json");
  const holderAccount = created(
    await ptbAs(
      user,
      "--move-call",
      `${pasPackage}::account::create_and_share`,
      `@${pasNamespace}`,
      `@${user}`,
    ),
    `${pasPackage}::account::Account`,
  ).objectId;
  const sharesIn = async (accountId) =>
    BigInt(
      (await client("balance", accountId))[0].find(
        ({ balance }) => balance.coinType === pasShare.type,
      )?.balance.addressBalance ?? 0,
    );
  const depositArgs = async (amount) => [
    "--move-call",
    `${core}::pas_entry::deposit${pasTypes}`,
    `@${pasVaultId}`,
    `@${registryId}`,
    `@${await mint(amount)}`,
    `@${holderAccount}`,
    "0",
  ];
  // The empty list blocks the deposit.
  await reject(
    "vault::ENotListed",
    "ptb",
    ...(await depositArgs(DEPOSIT)),
    "--sender",
    `@${user}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  console.log(
    "  PASS  CREATOR creates a PAS vault and its Policy; with an empty list a deposit aborts",
  );

  // settings.md: list the addresses, then read, correct and remove an allocation.
  const listing = "List an address and its deposit allocation (`OWNER`)";
  const listBook = await runbook("settings.md");
  const allocationEvents = async () =>
    emitted(await result(), core, "AllocationUpdated").map(({ addr, bps }) => [addr, bps]);
  // The read prints the holder's bps and assets deposited as JSON.
  const allocationOf = async (holder, bps, deposited) => {
    await succeeds(`HOLDER=${holder}`);
    const read = await sh.block(listBook(listing, 2));
    assert.deepEqual(JSON.parse(read.stdout), { holder, bps, deposited });
  };
  await sh.block(listBook(listing, 0), { values: { HOLDER: subaccount, ALLOCATION_BPS: "10000" } });
  assert.deepEqual(await allocationEvents(), [[subaccount, "10000"]]);
  await sh.block(listBook(listing, 0), { values: { HOLDER: user } });
  assert.deepEqual(await allocationEvents(), [[user, "2500"]]);
  await allocationOf(user, "2500", "0");
  await allocationOf(subaccount, "10000", "0");
  await allocationOf(operator, "0", "0");
  const deposited = await ptbAs(user, ...(await depositArgs(DEPOSIT)));
  assert.equal(deposited.effects.status.status, "success");
  assert.equal(await sharesIn(holderAccount), DEPOSIT);
  await allocationOf(user, "2500", String(DEPOSIT));
  await sh.block(listBook(listing, 1), { values: { HOLDER: user, DEPOSITED: "777000000" } });
  assert.deepEqual(
    emitted(await result(), core, "DepositedSet").map((event) => [event.addr, event.deposited]),
    [[user, "777000000"]],
  );
  await allocationOf(user, "2500", "777000000");
  console.log(
    "  PASS  the Owner lists addresses; a listed holder deposits; the allocation reads back",
  );

  // incident-response.md: a request waits; the Owner de-lists the holder and takes shares from her
  // account and from the request.
  const unlock = (amount) => [
    "--move-call",
    `${pasPackage}::account::new_auth`,
    "--assign",
    "auth",
    "--move-call",
    `${pasPackage}::account::unlock_balance<${pasShare.type}>`,
    `@${holderAccount}`,
    "auth",
    String(amount),
    "--assign",
    "unlock",
  ];
  const requested = await ptbAs(
    user,
    ...unlock(400_000),
    "--move-call",
    `${core}::pas_entry::request_withdrawal${pasTypes}`,
    `@${pasVaultId}`,
    `@${registryId}`,
    `@${policyId}`,
    "unlock",
    "1",
    `@${subaccount}`,
    "none",
    CLOCK,
    "--assign",
    "request",
    "--move-call",
    `${core}::withdrawal::share<${pasShare.type}>`,
    "request",
  );
  const pendingRequest = created(
    requested,
    `${core}::withdrawal::WithdrawalRequest<${pasShare.type}>`,
  ).objectId;
  assert.equal(await sharesIn(holderAccount), DEPOSIT - 400_000n);
  await sh.block(listBook(listing, 0), { values: { HOLDER: user, ALLOCATION_BPS: "0" } });
  assert.deepEqual(await allocationEvents(), [[user, "0"]]);
  await reject(
    "vault::ENotListed",
    "ptb",
    ...(await depositArgs(DEPOSIT)),
    "--sender",
    `@${user}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  await allocationOf(user, "0", "777000000");

  const seizing = await runbook("incident-response.md");
  const seizure = "6. Seize shares (`OWNER`)";
  await sh.block(seizing("Before you start"), symbol("UPV3"));
  await sh.block(seizing(seizure, 0));
  assert.equal(await sh.value("PAS"), pasPackage);
  assert.equal(await sh.value("POLICY"), policyId);
  await sh.block(seizing(seizure, 1));
  const ownerAccount = await sh.value("OWNER_ACCOUNT");
  assert.equal((await client("object", ownerAccount)).objType, `${pasPackage}::account::Account`);
  const remaining = await sharesIn(holderAccount);
  await sh.block(seizing(seizure, 2), { values: { HOLDER_ACCOUNT: holderAccount } });
  const seized = async () =>
    emitted(await result(), core, "SharesSeized").map((event) => [
      event.from,
      event.to,
      event.shares,
      event.request_id,
    ]);
  assert.deepEqual(await seized(), [[user, owner, "1000000", null]]);
  assert.equal(await sharesIn(holderAccount), remaining - 1_000_000n);
  assert.equal(await sharesIn(ownerAccount), 1_000_000n);
  await sh.block(seizing(seizure, 3), { values: { REQUEST: pendingRequest } });
  assert.deepEqual(await seized(), [[user, owner, "400000", pendingRequest]]);
  assert.equal(await sharesIn(ownerAccount), 1_400_000n);
  assert.equal((await vault(pasVaultId)).pending_requests, "0");
  // The seizure leaves the used amount as it was.
  await allocationOf(user, "0", "777000000");
  console.log(
    "  PASS  the Owner seizes shares from an account and from a pending request, into the Owner's account",
  );

  // A PAS vault owned by its creator: there is no nomination, so step 5 leaves out accept_owner.
  sh.values = { ...coinValues, OWNER: creator };
  const selfOwnedShare = await shareCurrency("UPV4", "Upshift Vault 4", decided);
  await sh.block(creating("4. Create the vault (`CREATOR`)", 1));
  const selfOwnedId = await sh.value("VAULT");
  const selfOwnedEvents = async (record, type) =>
    emitted(await json(`${selfOwnedShare.records}/${record}`), core, type);
  assert.deepEqual(await selfOwnedEvents("create-vault.json", "OwnerNominated"), []);
  await sh.block(creating("5. Accept and configure the vault (`OWNER`)"));
  assert.deepEqual(await selfOwnedEvents("configure.json", "OwnerAccepted"), []);
  assert.equal((await client("object", selfOwnedId)).content.roles.owner, creator);
  console.log("  PASS  a PAS vault owned by its creator is configured without an acceptance");
  sh.values = coinValues;

  // === operations.md ===
  console.log("\noperations.md");
  // The routine on the vault created in one transaction, which has a queue and a performance fee.
  // Every transaction that changes its ledger is kept, so that its events can be added up as an
  // indexer would.
  const operating = await runbook("operations.md");
  const configuring = await runbook("settings.md");
  const routine = {
    id: combinedId,
    share: combinedShare.type,
    types: `<${assetType},${combinedShare.type}>`,
  };
  await sh.block(operating("Before you start"), symbol("UPV2"));
  await sh.block(configuring("Before you start"), symbol("UPV2"));
  const changes = [];
  const kept = async (transaction) => {
    const output = await transaction;
    changes.push(output);
    return output;
  };
  const step = async (code, options) => {
    const ran = await sh.block(code, options);
    if (!options?.fails) changes.push(await result());
    return ran;
  };
  const anyone = (...args) => client("ptb", ...args, "--gas-budget", GAS_BUDGET, "--json");
  const holderDeposits = async (amount) =>
    kept(
      anyone(
        "--move-call",
        `${core}::coin_entry::deposit${routine.types}`,
        `@${routine.id}`,
        `@${registryId}`,
        `@${await mint(amount)}`,
        "--assign",
        "shares",
        "--transfer-objects",
        "[shares]",
        `@${user}`,
      ),
    );
  const shareCoin = (transaction) =>
    created(transaction, `0x2::coin::Coin<${routine.share}>`).objectId;
  // A one-day cooldown, so that a request can be brought forward.
  await sh.block(configuring("Change settings (`OWNER`)"));
  assert.deepEqual(
    emitted(await result(), core, "ConfigUpdated").map(({ action }) => action),
    ["set_min_deposit", "set_cooldown"],
  );
  const held = shareCoin(await holderDeposits(DEPOSIT));

  await step(operating("Send capital to a subaccount (`OPERATOR`)"), {
    values: { SUBACCOUNT: subaccount, AMOUNT: String(DEPLOYED) },
  });
  assert.equal(emitted(await result(), core, "OperatorWithdrew")[0].deployed_aum, String(DEPLOYED));
  await step(operating("Report deployed AUM (`OPERATOR`)"), {
    values: { DEPLOYED_AUM: String(DEPLOYED + GAIN) },
  });
  const [aum] = emitted(await result(), core, "AumUpdated");
  assert.equal(aum.total_assets, String(DEPOSIT + GAIN));
  assert.equal(aum.total_supply, String(DEPOSIT));
  // A deposit after the gain charges no fee: its transaction emits the deposit's event alone.
  const entered = await holderDeposits(DEPOSIT / 10n);
  assert.deepEqual(
    entered.events.map(({ type }) => type.split("<")[0]),
    [`${core}::events::Deposited`],
  );
  // A further gain; anyone then charges the fee on both.
  await step(operating("Report deployed AUM (`OPERATOR`)"), {
    values: { DEPLOYED_AUM: String(DEPLOYED + 2n * GAIN) },
  });
  await step(operating("Charge the performance fee (any address)"));
  assert(BigInt(emitted(await result(), core, "PerformanceFeeCharged")[0].fee) > 0n);

  const payout = `0x${"0".repeat(61)}b0b`;
  const request = async (requestId, amount) =>
    emitted(
      await kept(
        anyone(
          "--split-coins",
          `@${held}`,
          `[${amount}]`,
          "--assign",
          "part",
          "--move-call",
          `${core}::coin_entry::request_withdrawal${routine.types}`,
          `@${routine.id}`,
          `@${registryId}`,
          "part",
          String(requestId),
          `@${payout}`,
          "none",
          CLOCK,
          "--assign",
          "request",
          "--move-call",
          `${core}::withdrawal::share<${routine.share}>`,
          "request",
        ),
      ),
      core,
      "WithdrawalRequested",
    )[0].request_id;
  const firstRequest = await request(1, REQUESTED);
  const secondRequest = await request(2, DEPOSIT / 10n);
  const early = await step(operating("Finalize a request (any address)"), {
    values: { REQUEST: firstRequest },
    fails: /^run_and_record/,
  });
  assert.match(early.failure.stderr, /ENotEligibleYet/);
  await step(operating("Bring a request forward (`OPERATOR`)"), {
    values: { REQUEST: firstRequest },
  });
  assert.equal(emitted(await result(), core, "WithdrawalExpedited").length, 1);
  const cancelled = await kept(
    anyone(
      "--move-call",
      `${core}::coin_entry::cancel_withdrawal${routine.types}`,
      `@${routine.id}`,
      `@${registryId}`,
      `@${secondRequest}`,
      "--assign",
      "returned",
      "--transfer-objects",
      "[returned]",
      `@${user}`,
    ),
  );
  // The subaccount sends the capital back to the Operator as a Coin; here it is minted.
  const capital = await mint(DEPLOYED + 2n * GAIN, operator);
  await step(operating("Return capital (`OPERATOR`)"), {
    values: { CAPITAL: capital, AMOUNT: String(DEPLOYED + 2n * GAIN) },
  });
  assert.equal(emitted(await result(), core, "OperatorDeposited")[0].deployed_aum, "0");
  console.log("  PASS  capital out and back, gains reported, performance fees charged");

  // The client's active address, which holds no role, finalizes; the payout is the shares' value
  // after the gains and fees.
  await step(operating("Finalize a request (any address)"), { values: { REQUEST: firstRequest } });
  const finalized = await result();
  const [{ assets: paid }] = emitted(finalized, core, "WithdrawalFinalized");
  assert(BigInt(paid) > REQUESTED, paid);
  assert.deepEqual(
    finalized.balanceChanges
      .filter((change) => change.coinType === assetType && change.owner.AddressOwner === payout)
      .map((change) => change.amount),
    [paid],
  );

  // Without a queue a holder redeems at once, and the fee joins the collectable fees.
  await succeeds(ownerCall("vault::detach_withdrawal_queue"));
  const redeemed = await kept(
    anyone(
      "--move-call",
      `${core}::coin_entry::redeem${routine.types}`,
      `@${routine.id}`,
      `@${registryId}`,
      `@${shareCoin(cancelled)}`,
      "--assign",
      "assets",
      "--transfer-objects",
      "[assets]",
      `@${user}`,
    ),
  );
  const [{ fee: redemptionFee }] = emitted(redeemed, core, "Redeemed");
  await step(operating("Charge and collect fees (any address)"));
  const fees = await result();
  const [{ fee: managementFee }] = emitted(fees, core, "ManagementFeeCharged");
  assert.deepEqual(
    emitted(fees, core, "FeesCollected").map(({ paid, remaining }) => [paid, remaining]),
    [[String(BigInt(managementFee) + BigInt(redemptionFee)), "0"]],
  );
  // Charged and collected again a moment later: what little accrued adds up in the ledger too.
  await step(operating("Charge and collect fees (any address)"));
  console.log(
    "  PASS  a request brought forward, then finalized by an address with no role; fees collected",
  );

  // The events add up to the vault's ledger, and the share balance changes to the shares held.
  const ledger = foldLedger(changes, core, routine.id);
  const state = await vault(routine.id);
  const supply = (await client("object", await sh.value("TREASURY_CAP"))).content.total_supply
    .value;
  assert.deepEqual(ledger, {
    idle: BigInt(state.idle),
    deployed: BigInt(state.deployed_aum),
    fees: BigInt(state.total_collectable_fees),
    supply: BigInt(supply),
    pending: BigInt(state.pending_shares),
  });
  const shares = changes
    .flatMap((transaction) => transaction.balanceChanges ?? [])
    .filter((change) => change.coinType === routine.share)
    .reduce((sum, change) => sum + BigInt(change.amount), 0n);
  assert.equal(shares, ledger.supply - ledger.pending);
  console.log("  PASS  the events add up to the vault's ledger");

  // === settings.md ===
  console.log("\nsettings.md");
  // The vault created in steps 4 and 5 first: a management-fee rate applies at once without a delay.
  await sh.block(configuring("Management fee rate (`OWNER`)", 0));
  await sh.block(configuring("Management fee rate (`OWNER`)", 1));
  assert.deepEqual(
    emitted(await result(), core, "ChangeExecuted").map(({ previous, value }) => [previous, value]),
    [["100", "150"]],
  );
  assert.equal((await vault(routine.id)).fee_state.management_fee_bps, "150");
  assert.equal((await printed("settings", "VAULT")).fees.pending_management_fee, null);

  // Then the first vault, whose Owner is OWNER.
  sh.values = { ...sh.values, OWNER: owner };
  await sh.block(configuring("Before you start"), symbol("UPV1"));
  // Deposited and deployed capital, for the fee recipients here and the incident runbook later.
  await client(
    "ptb",
    "--move-call",
    `${core}::coin_entry::deposit<${assetType},${first.type}>`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${await mint(DEPOSIT)}`,
    "--assign",
    "shares",
    "--transfer-objects",
    "[shares]",
    `@${user}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  );
  await sh.block(operating("Send capital to a subaccount (`OPERATOR`)"), {
    values: { SUBACCOUNT: subaccount, AMOUNT: String(DEPLOYED) },
  });
  assert.match(
    (await sh.block(configuring("Read the settings"))).stdout,
    /"timelock_delay_ms": "86400000"/,
  );
  await sh.block(configuring("Change settings (`OWNER`)"));
  const settings = JSON.parse((await succeeds('settings "${VAULT}"')).stdout);
  assert.equal(settings.min_deposit, "1000000");
  assert.equal(settings.cooldown_ms, "86400000");

  // The current recipient is paid what has accrued, then the new list replaces it.
  await sh.block(configuring("Fee recipients (`OWNER`)"), {
    values: { RECIPIENT_A: successor, RECIPIENT_B: user },
  });
  const replaced = await result();
  const [{ paid: collected }] = emitted(replaced, core, "FeesCollected");
  assert(BigInt(collected) > 0n, collected);
  assert.deepEqual(
    replaced.balanceChanges
      .filter((change) => change.coinType === assetType && change.owner.AddressOwner === owner)
      .map((change) => change.amount),
    [collected],
  );
  assert.deepEqual(
    (await vault()).fee_state.fee_collectors.map(({ addr, pct }) => [addr, pct]),
    [
      [successor, "700000"],
      [user, "300000"],
    ],
  );
  await sh.block(configuring("Performance fee rate (`OWNER`)"));
  assert.equal((await vault()).fee_state.performance_fee_rate, "100000");

  // A management-fee rate waits for the one-day timelock; applying it early fails in build_tx.
  await sh.block(configuring("Management fee rate (`OWNER`)", 0));
  const [{ value: scheduledRate, ready_at_ms: readyAt, expires_at_ms: expiresAt }] = emitted(
    await result(),
    core,
    "ChangeScheduled",
  );
  assert.equal(scheduledRate, "150");
  assert.equal(BigInt(expiresAt) - BigInt(readyAt), 1_209_600_000n);
  // settings shows the rate from the vault's field until it is cancelled.
  const isoSecond = (ms) =>
    new Date(Math.floor(Number(ms) / 1000) * 1000).toISOString().replace(".000Z", "Z");
  assert.deepEqual((await printed("settings", "VAULT")).fees.pending_management_fee, {
    bps: "150",
    from: isoSecond(readyAt),
    until: isoSecond(expiresAt),
  });
  const tooEarly = await sh.block(configuring("Management fee rate (`OWNER`)", 1), {
    fails: /^build_tx/,
  });
  assert.match(tooEarly.failure.stdout, /failure due to MoveAbort.*Identifier\("timelock"\)/);
  await succeeds(ownerCall("vault::cancel_management_fee_change"));
  assert.equal(emitted(await result(), core, "ChangeCancelled")[0].value, "150");
  assert.equal((await printed("settings", "VAULT")).fees.pending_management_fee, null);

  await sh.block(configuring("Share metadata (`OWNER`)"));
  assert.equal(
    (await client("object", await sh.value("SHARE_CURRENCY"))).content.name,
    "Upshift Vault Share",
  );
  console.log(
    "  PASS  settings, fee recipients, fee rates and metadata change; the timelock holds a rate back",
  );

  // A withdrawn nomination leaves the Owner, and the nominee can no longer accept.
  sh.values = { ...sh.values, NEW_OWNER: successor };
  await sh.block(configuring("Hand over the vault", 0));
  await succeeds(ownerCall("vault::cancel_owner_nomination"));
  assert.equal(emitted(await result(), core, "OwnerNominationCancelled")[0].nominee, successor);
  const late = await sh.block(configuring("Hand over the vault", 1), { fails: /^build_tx/ });
  assert.match(late.failure.stdout, /failure due to MoveAbort.*Identifier\("roles"\)/);
  assert.equal(await sh.value("OWNER"), owner);
  console.log("  PASS  a nomination withdrawn before acceptance");

  // VaultCreatorRole changes hands in one transaction; no vault is created after this.
  await sh.block(configuring("Protocol roles (`ADMIN`)"), {
    values: { ADMIN: admin, CREATOR: creator, NEW_CREATOR: successor },
  });
  assert.deepEqual(
    emitted(await result(), core, "RoleGranted").map((event) => event.addr),
    [successor],
  );
  assert.deepEqual((await printed("roles", "REGISTRY")).roles.VaultCreatorRole, [successor]);
  console.log("  PASS  VaultCreatorRole handed over in one transaction");

  // === upgrade.md ===
  console.log("\nupgrade.md");
  const upgrading = await runbook("upgrade.md");
  // The upgrade adds a dependency, a module and a dynamic field on a vault that already exists,
  // and raises the compatibility marker.
  const corePath = join(repo, "packages/upshift_vault");
  const dependencyPath = join(repo, "packages/dependency");
  await mkdir(join(dependencyPath, "sources"), { recursive: true });
  await writeFile(
    join(dependencyPath, "Move.toml"),
    `[package]\nname = "runbook_dependency"\nedition = "2024"\n\n[environments]\nlocalnet = "${chainId}"\n`,
  );
  await writeFile(
    join(dependencyPath, "sources/marker.move"),
    "module runbook_dependency::marker;\n\n" +
      "public struct Marker has store { value: u64 }\n\n" +
      "public fun new(value: u64): Marker { Marker { value } }\n",
  );
  await client("publish", dependencyPath, "--gas-budget", GAS_BUDGET);
  await replaceIn(
    join(corePath, "Move.toml"),
    "[dependencies]\n",
    '[dependencies]\nrunbook_dependency = { local = "../dependency" }\n',
  );
  await replaceIn(
    join(corePath, "sources/versioning.move"),
    "public macro fun breaking_version(): u64 {\n    1\n}",
    "public macro fun breaking_version(): u64 {\n    2\n}",
  );
  await replaceIn(
    join(corePath, "sources/vault.move"),
    "/// Share a new vault;",
    "public(package) fun uid_mut<Asset, Share>(vault: &mut Vault<Asset, Share>): &mut UID {\n" +
      "    &mut vault.id\n}\n\n/// Share a new vault;",
  );
  await writeFile(
    join(corePath, "sources/extension.move"),
    "module upshift_vault::extension;\n\n" +
      "use runbook_dependency::marker;\n" +
      "use upshift_vault::{auth::Auth, registry::Registry, roles::OwnerRole, vault::Vault};\n\n" +
      "public struct ExtensionKey() has copy, drop, store;\n\n" +
      "public fun attach<Asset, Share>(\n" +
      "    vault: &mut Vault<Asset, Share>,\n" +
      "    registry: &Registry,\n" +
      "    _auth: &Auth<Share, OwnerRole>,\n" +
      "    value: u64,\n" +
      ") {\n" +
      "    registry.assert_valid_version();\n" +
      "    sui::dynamic_field::add(vault.uid_mut(), ExtensionKey(), marker::new(value));\n" +
      "}\n",
  );
  const before = await sh.block(upgrading("Before you start"), {
    skip: moveTest,
    values: { ADMIN: admin },
  });
  assert.match(before.stdout, /"policy": "?0"?/);
  const upgraded = await sh.block(upgrading("1. Upgrade (`ADMIN`)"));
  const latest = publishedPackage(
    await json("deployments/localnet/core/upgrade-2.json"),
    "extension",
  );
  assert.equal(await sh.value("CORE"), latest);
  assert(upgraded.stdout.includes(`CORE=${latest}`), upgraded.stdout);
  // Run again before step 2, the block stops at upgrade_record and builds nothing.
  const rerun = await sh.block(upgrading("1. Upgrade (`ADMIN`)"), { fails: /^RECORD=/ });
  assert.match(rerun.failure.stderr, /UpgradeCap is at version 2, but Published.toml records 1/);
  assert.doesNotMatch(rerun.stdout, /Dry run|build_tx/);
  assert.match(
    (await sh.block(upgrading("2. Record the publication"))).stdout,
    /Source verification succeeded/,
  );
  assert.equal(
    (await succeeds("upgrade_record")).stdout.trim(),
    "deployments/localnet/core/upgrade-3.json",
  );
  const publication = await readFile(join(corePath, "Published.toml"), "utf8");
  assert(
    publication.includes(`published-at = "${latest}"\noriginal-id = "${core}"\nversion = 2\n`),
    publication,
  );
  assert(publication.includes(`upgrade-capability = "${upgradeCap.objectId}"`), publication);
  await tagging(upgrading("3. Tag the release"), "release/localnet/v2");
  console.log("  PASS  ADMIN upgrades; Published.toml records version 2; the release is tagged");

  // Until retirement both versions run. The earlier one keeps its own marker, so it retires nothing.
  const deposit = (pkg, payment) => [
    "ptb",
    "--move-call",
    `${pkg}::coin_entry::deposit<${assetType},${first.type}>`,
    `@${vaultId}`,
    `@${registryId}`,
    `@${payment}`,
    "--assign",
    "shares",
    "--transfer-objects",
    "[shares]",
    `@${user}`,
    "--gas-budget",
    GAS_BUDGET,
    "--json",
  ];
  await client(...deposit(core, await mint(DEPOSIT)));
  assert.deepEqual(
    emitted(
      await anyone("--move-call", `${core}::registry::retire_older_versions`, `@${registryId}`),
      core,
      "MinVersionRaised",
    ),
    [],
  );
  const retirement = upgrading(
    "5. Retire earlier versions (any address), only if the marker was raised",
  );
  const retired = await sh.block(retirement);
  assert.deepEqual(
    emitted(
      await json("deployments/localnet/core/upgrade-2-retire.json"),
      core,
      "MinVersionRaised",
    ),
    [{ registry_id: registryId, previous_min_version: "1", min_version: "2" }],
  );
  assert.match(retired.stdout, /failure due to MoveAbort.*Identifier\("versioning"\)/);
  // Run again, the step keeps the record of the raise instead of one without the event.
  const retireAgain = commands(retirement, {}).find((line) => line.startsWith("run_and_record"));
  assert.match((await sh.run(retireAgain)).stderr, /already holds a successful transaction/);
  console.log("  PASS  a rerun of the retirement keeps the record of the raise");
  const payment = await mint(DEPOSIT);
  await reject("versioning::EVersionRetired", ...deposit(core, payment));
  await client(...deposit(latest, payment));
  await sh.block(configuring("Before you start"), symbol("UPV1"));
  await succeeds(ownerCall("extension::attach", "7"));
  const fields = (await client("dynamic-field", vaultId)).dynamicFields;
  assert(
    fields.some((field) => field.name.name === `${latest}::extension::ExtensionKey`),
    JSON.stringify(fields.map((field) => field.name)),
  );
  console.log("  PASS  retirement stops the earlier package; the new module works on an old vault");

  // === incident-response.md ===
  console.log("\nincident-response.md");
  const responding = await runbook("incident-response.md");
  await sh.block(responding("Before you start"), symbol("UPV1"));
  // A compromised Operator under-reports deployed AUM; the Owner pauses and revokes it.
  await sh.block(operating("Report deployed AUM (`OPERATOR`)"), {
    values: { DEPLOYED_AUM: String((DEPLOYED * 96n) / 100n) },
  });
  await signedOutside(sh, responding("1. Pause (`OWNER`)"), "OWNER");
  assert.equal(emitted(await result(), core, "Paused").length, 1);
  await sh.block(responding("1. Pause (`OWNER`)", 1), { values: { COMPROMISED: operator } });
  assert.equal(emitted(await result(), core, "RoleRevoked").length, 1);
  const blocked = await mint(DEPOSIT);
  await reject("vault::EPaused", ...deposit(latest, blocked));
  const revoked = await sh.block(operating("Report deployed AUM (`OPERATOR`)"), {
    values: { DEPLOYED_AUM: String(DEPLOYED) },
    fails: /^build_tx/,
  });
  assert.match(
    revoked.failure.stdout,
    /failure due to MoveAbort.*Identifier\("auth"\).*Some\("new"\)/,
  );

  // While paused no report may raise AUM, so the Owner corrects it and reopens in one transaction.
  const corrected = await sh.block(responding("4. Correct deployed AUM (`OWNER`)"), {
    values: { CORRECT_AUM: String(DEPLOYED) },
  });
  assert.equal(emitted(await result(), core, "AumUpdated").length, 1);
  const recovered = await vault();
  assert.equal(recovered.deployed_aum, String(DEPLOYED));
  assert.equal(recovered.paused, false);
  assert.equal(recovered.aum_limits.increase_bps, "1000");
  assert.equal(recovered.aum_limits.cumulative_decrease_bps, "500");
  assert.match(corrected.stdout, /"paused": false/);
  // The correction reopened the vault, so reopening again changes nothing.
  await sh.block(responding("5. Reopen (`OWNER`)"));
  assert.deepEqual((await result()).events ?? [], []);
  // A correction above twice the current value takes a report for each doubling before the last.
  await sh.block(responding("4. Correct deployed AUM (`OWNER`)"), {
    values: { CORRECT_AUM: String(DEPLOYED * 5n) },
  });
  assert.deepEqual(
    emitted(await result(), core, "AumUpdated").map((event) => event.new_deployed_aum),
    [DEPLOYED * 2n, DEPLOYED * 4n, DEPLOYED * 5n].map(String),
  );
  // An Owner that is also an Operator keeps that role through a correction.
  await succeeds(ownerCall("vault::grant_operator", '"@${OWNER}"'));
  await sh.block(responding("4. Correct deployed AUM (`OWNER`)"), {
    values: { CORRECT_AUM: String(DEPLOYED) },
  });
  assert.deepEqual((await printed("roles", "VAULT")).roles.OperatorRole, [owner]);
  // When roles fails, the block builds nothing rather than take that role away.
  await sh.run("roles() { echo 'roles: unavailable' >&2; return 1; }");
  const unknown = await sh.block(responding("4. Correct deployed AUM (`OWNER`)"), {
    values: { CORRECT_AUM: String(DEPLOYED) },
    fails: /^build_tx/,
  });
  assert.match(unknown.failure.stderr, /"" lacks a value/);
  await succeeds("source docs/runbooks/functions.sh");
  assert.deepEqual((await printed("roles", "VAULT")).roles.OperatorRole, [owner]);
  await succeeds(ownerCall("vault::revoke_operator", '"@${OWNER}"'));
  await client(...deposit(latest, blocked));
  console.log("  PASS  pause and revoke, then correct AUM and reopen in one transaction");

  // An alerting system holds only PauserRole: it pauses, and only the Owner reopens.
  await succeeds(ownerCall("vault::grant_pauser", `"@${pauser}"`));
  await sh.block(responding("A Pauser pauses (`PAUSER`)"), { values: { PAUSER: pauser } });
  assert.equal(emitted(await result(), core, "Paused").length, 1);
  assert.equal((await vault()).paused, true);
  const reopening = await sh.run(`build_tx PAUSER ptb ${OWNER_AUTH}`);
  assert.notEqual(reopening.status, 0);
  assert.match(reopening.stdout, /failure due to MoveAbort.*Identifier\("auth"\).*Some\("new"\)/);
  await sh.block(responding("5. Reopen (`OWNER`)"));
  assert.equal(emitted(await result(), core, "Unpaused").length, 1);
  await succeeds(ownerCall("vault::revoke_pauser", `"@${pauser}"`));
  console.log("  PASS  a Pauser pauses; only the Owner unpauses");

  // The Owner hands the vault to a new address, which accepts within 24 hours.
  sh.values = { ...sh.values, NEW_OWNER: successor };
  await sh.block(configuring("Hand over the vault", 0));
  const nominated = await printed("roles", "VAULT");
  assert.equal(nominated.owner, owner);
  assert.equal(nominated.pending_owner.nominee, successor);
  assert.match(nominated.pending_owner.until, /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/);
  await sh.block(configuring("Hand over the vault", 1));
  assert.equal((await printed("roles", "VAULT")).owner, successor);
  assert.equal((await vault()).roles.owner, successor);
  // build_tx names the aborting module and function, and writes no bytes to sign; auth::new aborts
  // only for a missing role.
  const stale = await sh.run(`build_tx ${owner} ptb ${OWNER_AUTH}`);
  assert.notEqual(stale.status, 0);
  assert.match(stale.stdout, /failure due to MoveAbort.*Identifier\("auth"\).*Some\("new"\)/);
  await assert.rejects(readFile(join(repo, "tx.b64")));
  console.log("  PASS  the Owner hands the vault over; the old Owner's build_tx writes no bytes");
  sh.close();
}

console.log("test_runbooks: the runbooks as written, on a temporary local Sui network.");
await withLocalNetwork("upshift-runbooks-", verifyRunbooks);
