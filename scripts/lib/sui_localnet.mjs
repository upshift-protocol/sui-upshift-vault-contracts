import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { cp, mkdir, mkdtemp, open, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join, relative } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

export const ROOT = fileURLToPath(new URL("../../", import.meta.url));

// Every sui command reads this empty client config, never the user's. Without a config
// the CLI asks whether to create one, so it would not run on a fresh machine.
const suiConfig = mkdtempSync(join(tmpdir(), "upshift-sui-config-"));
writeFileSync(join(suiConfig, "sui.keystore"), "[]");
writeFileSync(
  join(suiConfig, "client.yaml"),
  `keystore:\n  File: ${JSON.stringify(join(suiConfig, "sui.keystore"))}\n` +
    "envs: []\nactive_env: ~\nactive_address: ~\n",
);
process.env.SUI_CONFIG_DIR = suiConfig;
process.on("exit", () => rmSync(suiConfig, { recursive: true, force: true }));

// The CLI renders an executed abort as its module, function and named error constant.
const ABORT =
  /aborted within function '0x[0-9a-f]+::(\w+)::\w+' at line \d+\. Aborted with error code \d+ --'(\w+)'/;

// Commands still running, so an interrupt can stop them before removing their files.
const running = new Set();

// Argument arrays go directly to the executable; no shell expansion is involved.
export function runCommand(args, timeout = 180_000) {
  return new Promise((resolve, reject) => {
    const child = execFile(
      args[0],
      args.slice(1),
      {
        encoding: "utf8",
        timeout,
        maxBuffer: 16 * 1024 * 1024,
      },
      (error, stdout, stderr) => {
        running.delete(child);
        if (error && typeof error.code !== "number") {
          reject(
            new Error(`Command could not complete: ${args.join(" ")}\n${stdout}${stderr}`, {
              cause: error,
            }),
          );
        } else {
          resolve({ status: error?.code ?? 0, stdout, stderr });
        }
      },
    );
    // A command that asks a question then reads the end of input instead of waiting for it.
    child.stdin.end();
    running.add(child);
  });
}

function stopCommands() {
  return Promise.all(
    [...running].map((child) => {
      const closed = new Promise((resolve) => child.once("close", resolve));
      child.kill("SIGKILL");
      return exitedWithin(closed, 5_000);
    }),
  );
}

export async function command(args) {
  const result = await runCommand(args);
  assert.equal(
    result.status,
    0,
    `Command failed: ${args.join(" ")}\n${result.stdout}${result.stderr}`,
  );
  return result.stdout;
}

export function created(transaction, objectType) {
  const matches = transaction.objectChanges.filter(
    (change) => change.type === "created" && change.objectType === objectType,
  );
  assert.equal(matches.length, 1, JSON.stringify(matches));
  return matches[0];
}

// The ID of the one package a publish or upgrade produced that contains `module`.
export function publishedPackage(transaction, module) {
  const matches = transaction.objectChanges.filter(
    (change) => change.type === "published" && change.modules.includes(module),
  );
  assert.equal(matches.length, 1, JSON.stringify(matches));
  return matches[0].packageId;
}

// Events of exactly this type from the package's events module, with or without type arguments.
export function emitted(transaction, packageAddress, name) {
  const type = `${packageAddress}::events::${name}`;
  return (transaction.events ?? [])
    .filter((event) => event.type === type || event.type.startsWith(`${type}<`))
    .map((event) => event.parsedJson);
}

// A genesis address other than `sender`: it holds gas but no role.
export async function otherAddress(client, sender) {
  const known = JSON.stringify(await client("addresses")).match(/0x[0-9a-f]{64}/g) ?? [];
  const other = known.find((address) => address !== sender);
  assert(other, "Genesis keystore has no second address");
  return other;
}

// The shell functions a runbook session sources.
export const RUNBOOK_FUNCTIONS = join(ROOT, "docs/runbooks/functions.sh");

// A word for `sh -c`: the value in single quotes.
export const quote = (value) => `'${value.replaceAll("'", "'\\''")}'`;

export function copyPackage(source, destination) {
  return cp(source, destination, {
    recursive: true,
    filter: (path) => !["build", "Published.toml"].includes(basename(path)),
  });
}

// PAS and its PTB library at the revision the core package depends on, fetched into `destination`.
export async function fetchPas(destination) {
  const manifest = await readFile(join(ROOT, "packages/upshift_vault/Move.toml"), "utf8");
  const revisions = new Set(
    [...manifest.matchAll(/^(?:pas|ptb) = \{.*\brev = "([0-9a-f]{40})"/gm)].map(
      (match) => match[1],
    ),
  );
  assert.equal(revisions.size, 1, "Move.toml must pin pas and ptb to one revision");
  const [rev] = revisions;
  await mkdir(destination, { recursive: true });
  const git = (...args) => command(["git", "-C", destination, ...args]);
  await git("init", "--quiet");
  await git("fetch", "--quiet", "--depth", "1", "https://github.com/MystenLabs/pas.git", rev);
  await git("checkout", "--quiet", "FETCH_HEAD");
  return { pas: join(destination, "packages/pas"), ptb: join(destination, "packages/ptb") };
}

// Point the manifest's pas and ptb dependencies at local copies.
export async function usePasCopies(manifestPath, { pas, ptb }) {
  const directory = dirname(manifestPath);
  const local = (path) => JSON.stringify(relative(directory, path));
  const source = await readFile(manifestPath, "utf8");
  const rewritten = source
    .replace(/^pas = \{.*\}$/m, () => `pas = { local = ${local(pas)} }`)
    .replace(/^ptb = \{.*\}$/m, () => `ptb = { local = ${local(ptb)} }`);
  assert.notEqual(rewritten, source, `${manifestPath} has no pas or ptb dependency`);
  await writeFile(manifestPath, rewritten);
}

// Publish ptb, then pas, with the caller's `publish(path)`, then set up PAS's Namespace and
// Templates in one PTB as its deployer does.
export async function publishPas(client, { pas, ptb }, publish) {
  await publish(ptb);
  const published = await publish(pas);
  const pasPackage = publishedPackage(published, "namespace");
  const namespace = created(published, `${pasPackage}::namespace::Namespace`).objectId;
  const upgradeCap = created(published, "0x2::package::UpgradeCap").objectId;
  const setup = await client(
    "ptb",
    "--move-call",
    `${pasPackage}::namespace::setup`,
    `@${namespace}`,
    `@${upgradeCap}`,
    "--move-call",
    `${pasPackage}::templates::setup`,
    `@${namespace}`,
    "--gas-budget",
    "500000000",
    "--json",
  );
  const templates = created(setup, `${pasPackage}::templates::Templates`).objectId;
  return { pasPackage, namespace, templates };
}

async function availablePort() {
  const server = createServer();
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const { port } = server.address();
  await new Promise((resolve, reject) =>
    server.close((error) => (error ? reject(error) : resolve())),
  );
  return port;
}

async function waitForNode(url, node, clientBase) {
  const deadline = Date.now() + 60_000;
  while (Date.now() < deadline) {
    assert(
      node.exitCode === null && node.signalCode === null,
      "Local Sui node exited before readiness",
    );
    try {
      const response = await fetch(url, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          method: "sui_getLatestCheckpointSequenceNumber",
          params: [],
        }),
        signal: AbortSignal.timeout(2_000),
      });
      // From Sui 1.82 a local node answers JSON-RPC with 404 and serves the CLI over gRPC only.
      if (response.status === 404 || (response.ok && "result" in (await response.json()))) {
        // The CLI's gRPC index can lag JSON-RPC during startup.
        const ready = await runCommand([...clientBase, "gas"], 2_000);
        if (ready.status === 0) return;
      }
    } catch {
      // Retry while the isolated node and its indexes start up.
    }
    await delay(500);
  }
  throw new Error("Local Sui node did not become ready within 60 seconds");
}

async function exitedWithin(closed, timeout) {
  let timer;
  try {
    return await Promise.race([
      closed.then(() => true),
      new Promise((resolve) => {
        timer = setTimeout(() => resolve(false), timeout);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function stopNode(node, closed) {
  if (!node?.pid || node.exitCode !== null || node.signalCode !== null) return;
  const signal = (name) => {
    try {
      if (process.platform === "win32") node.kill(name);
      else process.kill(-node.pid, name);
    } catch (error) {
      if (error.code !== "ESRCH") throw error;
    }
  };
  signal("SIGTERM");
  if (!(await exitedWithin(closed, 15_000))) {
    signal("SIGKILL");
    assert(await exitedWithin(closed, 5_000), "Local Sui node did not stop");
  }
}

// All client calls use the temporary genesis wallet and explicit local environment.
export async function withLocalNetwork(prefix, verify) {
  const temporary = await mkdtemp(join(tmpdir(), prefix));
  let node;
  let closed;
  let log;
  let cleanupPromise;
  const cleanup = () =>
    (cleanupPromise ??= (async () => {
      try {
        await stopNode(node, closed);
      } finally {
        await log?.close();
        await rm(temporary, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
      }
    })());
  // Exit with the signal's status even if stopping or removing something fails.
  const exitAfterCleanup = (status) => () => {
    void stopCommands()
      .then(cleanup)
      .catch(console.error)
      .finally(() => process.exit(status));
  };
  const onInterrupt = exitAfterCleanup(130);
  const onTerminate = exitAfterCleanup(143);
  process.once("SIGINT", onInterrupt);
  process.once("SIGTERM", onTerminate);

  try {
    const network = join(temporary, "network");
    await mkdir(network);
    await command(["sui", "genesis", "--working-dir", network, "--committee-size", "1"]);
    const port = await availablePort();
    const url = `http://127.0.0.1:${port}`;
    const config = join(network, "client.yaml");
    const generated = await readFile(config, "utf8");
    const address = generated.match(/^active_address: "?(0x[0-9a-f]+)"?$/m)?.[1];
    assert(address, "Generated client config has no active address");
    await writeFile(
      config,
      `keystore:\n  File: ${JSON.stringify(join(network, "sui.keystore"))}\n` +
        `envs:\n  - alias: localnet\n    rpc: ${JSON.stringify(url)}\n` +
        `active_env: localnet\nactive_address: ${JSON.stringify(address)}\n`,
    );
    const base = ["sui", "client", "--client.config", config, "--client.env", "localnet", "--json"];
    // PTB has its own --json flag; setting both flags emits two JSON values.
    const argumentsFor = (args) => [...(args[0] === "ptb" ? base.slice(0, -1) : base), ...args];
    const client = async (...args) => {
      const value = JSON.parse(await command(argumentsFor(args)));
      if (value.effects)
        assert.equal(value.effects.status.status, "success", JSON.stringify(value.effects.status));
      return value;
    };
    // The transaction must execute and abort with exactly `module::EConstant`.
    const reject = async (expectedError, ...args) => {
      const result = await runCommand(argumentsFor(args));
      const output = result.stdout + result.stderr;
      const abort = output.match(ABORT);
      assert(abort, output);
      assert.equal(`${abort[1]}::${abort[2]}`, expectedError, output);
    };

    log = await open(join(temporary, "node.log"), "w");
    // Pass the directory: given a file, the CLI keeps node state in ~/.sui/sui_config instead.
    node = spawn(
      "sui",
      ["start", "--network.config", network, "--fullnode-rpc-port", String(port)],
      { stdio: ["ignore", log.fd, log.fd], detached: process.platform !== "win32" },
    );
    closed = new Promise((resolve) => node.once("close", resolve));
    await new Promise((resolve, rejectSpawn) => {
      node.once("spawn", resolve);
      node.once("error", rejectSpawn);
    });
    await waitForNode(url, node, base);
    // Without --json, for commands whose output is not JSON, such as serialized transactions.
    await verify({ client, reject, temporary, clientArgs: base.slice(0, -1) });
  } finally {
    process.removeListener("SIGINT", onInterrupt);
    process.removeListener("SIGTERM", onTerminate);
    await cleanup();
  }
}
