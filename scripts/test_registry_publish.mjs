#!/usr/bin/env node
// Publish and upgrade temporary package copies on an isolated local Sui network.
import assert from "node:assert/strict";
import { readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { ROOT, copyPackage, created, withLocalNetwork } from "./lib/sui_localnet.mjs";

const GAS_BUDGET = "500000000";

function packageId(transaction) {
  const matches = transaction.objectChanges.filter(
    (change) => change.type === "published" && change.modules.includes("registry"),
  );
  assert.equal(matches.length, 1, JSON.stringify(matches));
  return matches[0].packageId;
}

function emitted(transaction, packageAddress, name) {
  return (transaction.events ?? [])
    .filter((event) => event.type === `${packageAddress}::events::${name}`)
    .map((event) => event.parsedJson);
}

async function upgradeCapId(client, transaction, packageAddress) {
  const caps = transaction.objectChanges.filter(
    (change) => change.type === "created" && change.objectType === "0x2::package::UpgradeCap",
  );
  const matching = [];
  for (const cap of caps) {
    if ((await client("object", cap.objectId)).content.package === packageAddress) {
      matching.push(cap.objectId);
    }
  }
  assert.equal(matching.length, 1, JSON.stringify(matching));
  return matching[0];
}

async function verifyRegistry({ client, reject, temporary }) {
  const packagePath = join(temporary, "core");
  await copyPackage(join(ROOT, "packages/upshift_vault"), packagePath);
  // The temporary genesis framework comes from the CLI, not Move.lock.
  const publishOptions = [
    "--build-env", "testnet", "--pubfile-path", join(temporary, "published.toml"),
    "--gas-budget", GAS_BUDGET, "--skip-dependency-verification",
  ];
  const published = await client("test-publish", packagePath, "--publish-unpublished-deps", ...publishOptions);
  const original = packageId(published);
  const sender = published.transaction.data.sender;
  const registry = created(published, `${original}::registry::Registry`);
  const registryId = registry.objectId;
  assert("Shared" in registry.owner);
  const capId = await upgradeCapId(client, published, original);
  const fields = (await client("object", registryId)).content;
  assert.equal(BigInt(fields.protocol_admin_count), 1n);
  assert.equal(fields.roles.owner, null);
  assert.equal(BigInt(fields.versioning.min_version), 1n);
  const initialEvents = emitted(published, original, "RoleGranted");
  assert.equal(initialEvents.length, 1, JSON.stringify(initialEvents));
  assert.equal(initialEvents[0].scope_id, registryId);
  assert.equal(initialEvents[0].addr, sender);
  assert.equal(initialEvents[0].role.replace(/^0x/, ""), `${original.replace(/^0x/, "")}::roles::ProtocolAdminRole`);
  const adminType = `${original}::roles::ProtocolAdminRole`;
  const creatorType = `${original}::roles::VaultCreatorRole`;

  const callArguments = (name, { target = original, typeArgs = [], from } = {}) => [
    "call", "--package", target, "--module", "registry", "--function", name,
    ...(typeArgs.length ? ["--type-args", ...typeArgs] : []),
    "--args", registryId, ...(from ? ["--sender", from] : []), "--gas-budget", GAS_BUDGET,
  ];
  const call = (name, options) => client(...callArguments(name, options));
  const rejectCall = (error, name, options) => reject(error, ...callArguments(name, options));
  const minVersion = async () => BigInt((await client("object", registryId)).content.versioning.min_version);
  const raised = (transaction) => emitted(transaction, original, "MinVersionRaised");
  const manageRoles = (name, address) => client(
    "ptb", "--move-call", `${original}::registry::auth<${adminType}>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${original}::registry::${name}`, `@${registryId}`, "authorization", `@${address}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );

  await rejectCall("auth::ENotAuthorized", "auth", { typeArgs: [creatorType] });
  console.log("PASS Registry publication: shared singleton, Admin-only bootstrap");

  const granted = await manageRoles("grant_vault_creator", sender);
  const grantedEvents = emitted(granted, original, "RoleGranted");
  assert.equal(grantedEvents.length, 1);
  assert(grantedEvents[0].role.endsWith("::VaultCreatorRole"));
  assert.deepEqual(emitted(await manageRoles("grant_vault_creator", sender), original, "RoleGranted"), []);
  await call("auth", { typeArgs: [creatorType] });
  const revoked = await manageRoles("revoke_vault_creator", sender);
  assert.equal(emitted(revoked, original, "RoleRevoked").length, 1);
  assert.deepEqual(emitted(await manageRoles("revoke_vault_creator", sender), original, "RoleRevoked"), []);
  await rejectCall("auth::ENotAuthorized", "auth", { typeArgs: [creatorType] });
  // A real PTB must obtain Admin authorization before attempting the mutation.
  await reject(
    "registry::ELastProtocolAdmin", "ptb", "--move-call", `${original}::registry::auth<${adminType}>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${original}::registry::revoke_protocol_admin`,
    `@${registryId}`, "authorization", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  console.log("PASS Registry role authorization, idempotent events, last-Admin protection");

  // The original package has nothing older to retire.
  assert.deepEqual(raised(await call("retire_older_versions")), []);
  assert.equal(await minVersion(), 1n);

  const marker = join(packagePath, "sources/versioning.move");
  const before = await readFile(marker, "utf8");
  const after = before.replace(
    "public macro fun breaking_version(): u64 {\n    1\n}",
    "public macro fun breaking_version(): u64 {\n    2\n}",
  );
  assert.notEqual(after, before);
  await writeFile(marker, after);
  const upgraded = await client("test-upgrade", packagePath, "--upgrade-capability", capId, ...publishOptions);
  const latest = packageId(upgraded);
  assert.notEqual(latest, original);
  assert(!upgraded.objectChanges.some(
    (change) => change.type === "created" && change.objectType === `${original}::registry::Registry`,
  ));
  // Publishing the upgrade retires nothing; both packages work until the older one is retired.
  assert.equal(await minVersion(), 1n);
  await call("assert_valid_version");
  await call("assert_valid_version", { target: latest });
  // The original package cannot retire the later one.
  assert.deepEqual(raised(await call("retire_older_versions")), []);
  assert.equal(await minVersion(), 1n);

  // An address holding no role and no UpgradeCap retires the original through the later package.
  const known = JSON.stringify(await client("addresses")).match(/0x[0-9a-f]{64}/g) ?? [];
  const outsider = known.find((address) => address !== sender);
  assert(outsider, "Genesis keystore has no second address");
  await rejectCall("auth::ENotAuthorized", "auth", { target: latest, typeArgs: [adminType], from: outsider });
  const retired = await call("retire_older_versions", { target: latest, from: outsider });
  assert.equal(retired.transaction.data.sender, outsider);
  assert.deepEqual(raised(retired), [
    { registry_id: registryId, previous_min_version: "1", min_version: "2" },
  ]);
  assert.equal(await minVersion(), 2n);
  assert.deepEqual(raised(await call("retire_older_versions", { target: latest })), []);

  // Retired code can neither authorize nor change state, and cannot retire anything itself.
  await rejectCall("versioning::EVersionRetired", "assert_valid_version");
  await rejectCall("versioning::EVersionRetired", "auth", { typeArgs: [adminType] });
  await rejectCall("versioning::EVersionRetired", "retire_older_versions");
  assert.equal(await minVersion(), 2n);
  await call("assert_valid_version", { target: latest });
  await call("auth", { target: latest, typeArgs: [adminType] });
  console.log("PASS Real package upgrade: both versions valid until retirement, anyone retires older code, retired code rejected");
}

await withLocalNetwork("upshift-registry-publish-", verifyRegistry);
