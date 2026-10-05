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
  assert.equal(fields.upgrade_cap_id, null);
  assert.deepEqual(fields.versioning.blocked_versions.contents, []);
  const initialEvents = emitted(published, original, "RoleGranted");
  assert.equal(initialEvents.length, 1, JSON.stringify(initialEvents));
  assert.equal(initialEvents[0].scope_id, registryId);
  assert.equal(initialEvents[0].addr, sender);
  assert.equal(initialEvents[0].role.replace(/^0x/, ""), `${original.replace(/^0x/, "")}::roles::ProtocolAdminRole`);
  const adminType = `${original}::roles::ProtocolAdminRole`;
  const creatorType = `${original}::roles::VaultCreatorRole`;

  const call = (name, args = [], target = original) => client(
    "call", "--package", target, "--module", "registry", "--function", name,
    "--args", registryId, ...args, "--gas-budget", GAS_BUDGET,
  );
  const rejectCall = (error, name, args = [], { target = original, typeArgs = [] } = {}) => reject(
    error, "call", "--package", target, "--module", "registry", "--function", name,
    ...(typeArgs.length ? ["--type-args", ...typeArgs] : []),
    "--args", registryId, ...args, "--gas-budget", GAS_BUDGET,
  );
  const manageRoles = (name, address) => client(
    "ptb", "--move-call", `${original}::registry::auth<${adminType}>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${original}::registry::${name}`, `@${registryId}`, "authorization", `@${address}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );

  await rejectCall("auth::ENotAuthorized", "auth", [], { typeArgs: [creatorType] });
  await rejectCall("registry::EUpgradeCapNotBound", "block_version", [capId, "1"]);
  const bound = await call("bind_upgrade_cap", [capId]);
  assert.deepEqual(emitted(bound, original, "UpgradeCapBound"), [{ registry_id: registryId, upgrade_cap_id: capId }]);
  assert.equal((await client("object", registryId)).content.upgrade_cap_id, capId);
  await rejectCall("registry::EUpgradeCapAlreadyBound", "bind_upgrade_cap", [capId]);
  console.log("PASS Registry publication: shared singleton, Admin-only bootstrap, Cap binding");

  const granted = await manageRoles("grant_vault_creator", sender);
  const grantedEvents = emitted(granted, original, "RoleGranted");
  assert.equal(grantedEvents.length, 1);
  assert(grantedEvents[0].role.endsWith("::VaultCreatorRole"));
  assert.deepEqual(emitted(await manageRoles("grant_vault_creator", sender), original, "RoleGranted"), []);
  await client(
    "call", "--package", original, "--module", "registry", "--function", "auth",
    "--type-args", creatorType, "--args", registryId, "--gas-budget", GAS_BUDGET,
  );
  const revoked = await manageRoles("revoke_vault_creator", sender);
  assert.equal(emitted(revoked, original, "RoleRevoked").length, 1);
  assert.deepEqual(emitted(await manageRoles("revoke_vault_creator", sender), original, "RoleRevoked"), []);
  await rejectCall("auth::ENotAuthorized", "auth", [], { typeArgs: [creatorType] });
  // A real PTB must obtain Admin authorization before attempting the mutation.
  await reject(
    "registry::ELastProtocolAdmin", "ptb", "--move-call", `${original}::registry::auth<${adminType}>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${original}::registry::revoke_protocol_admin`,
    `@${registryId}`, "authorization", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  console.log("PASS Registry role authorization, idempotent events, last-Admin protection");

  const blocked = await call("block_version", [capId, "1"]);
  assert.deepEqual(emitted(blocked, original, "VersionBlocked"), [{ registry_id: registryId, version: "1" }]);
  assert.deepEqual(emitted(await call("block_version", [capId, "1"]), original, "VersionBlocked"), []);
  await rejectCall("versioning::EVersionBlocked", "auth", [], { typeArgs: [adminType] });
  const recovered = await call("unblock_version", [capId, "1"]);
  assert.deepEqual(emitted(recovered, original, "VersionUnblocked"), [{ registry_id: registryId, version: "1" }]);
  await call("assert_valid_version");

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
  assert.equal((await client("object", capId)).content.package, latest);
  assert.equal((await client("object", registryId)).content.upgrade_cap_id, capId);
  assert(!upgraded.objectChanges.some(
    (change) => change.type === "created" && change.objectType === `${original}::registry::Registry`,
  ));
  await call("block_version", [capId, "1"], latest);
  await rejectCall("versioning::EVersionBlocked", "assert_valid_version");
  await call("assert_valid_version", [], latest);
  await call("block_version", [capId, "2"], latest);
  await rejectCall("versioning::EVersionBlocked", "assert_valid_version", [], { target: latest });
  // Even the blocked original code can recover using the same bound Cap.
  await call("unblock_version", [capId, "2"]);
  await call("assert_valid_version", [], latest);
  console.log("PASS Real package upgrade: stable Cap ID, old/new version checks, blocked-code recovery");

  // Binding after the first upgrade must fail rather than accept an unrelated Cap.
  await writeFile(marker, before);
  const secondOptions = [
    "--build-env", "testnet", "--pubfile-path", join(temporary, "second.toml"),
    "--gas-budget", GAS_BUDGET, "--skip-dependency-verification",
  ];
  const second = await client("test-publish", packagePath, "--publish-unpublished-deps", ...secondOptions);
  const secondOriginal = packageId(second);
  const secondRegistry = created(second, `${secondOriginal}::registry::Registry`).objectId;
  const secondCap = await upgradeCapId(client, second, secondOriginal);
  await writeFile(marker, after);
  const secondUpgrade = await client("test-upgrade", packagePath, "--upgrade-capability", secondCap, ...secondOptions);
  const secondLatest = packageId(secondUpgrade);
  await reject(
    "registry::EWrongUpgradeCap", "call", "--package", secondLatest, "--module", "registry",
    "--function", "bind_upgrade_cap", "--args", secondRegistry, secondCap,
    "--gas-budget", GAS_BUDGET,
  );
  console.log("PASS UpgradeCap binding must happen before the first upgrade");
}

await withLocalNetwork("upshift-registry-publish-", verifyRegistry);
