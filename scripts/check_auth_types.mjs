#!/usr/bin/env node
// Check authorization visibility and abilities using external Move packages.
import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ROOT, runCommand } from "./lib/sui_localnet.mjs";

const imports = `module auth_type_checks::checks;
use upshift_vault::{
    auth::{Self, Auth},
    registry::{Self, Registry},
    roles::{Roles, OwnerRole, OperatorRole, ProtocolAdminRole, VaultCreatorRole},
};
public struct ScopeA has drop {}
public struct ScopeB has drop {}
`;
const cases = [
  ["registry_public_issuer", `public fun issue(registry: &Registry, ctx: &TxContext): Auth<Registry, ProtocolAdminRole> {
    registry::auth(registry, ctx)
}
`, null],
  ["registry_uid_is_package_only", `public fun borrow_uid(registry: &mut Registry): &mut UID {
    registry::uid_mut(registry)
}
`, "EC04001"],
  ["registry_fields_are_private", `public fun borrow_uid(registry: &Registry): &UID { &registry.id }
`, "EC04001"],
  ["creator_cannot_manage_protocol_roles", `public fun grant(registry: &mut Registry, proof: &Auth<Registry, VaultCreatorRole>) {
    registry::grant_protocol_admin(registry, proof, @0xB)
}
`, "EC04007"],
  ["vault_scope_cannot_manage_protocol_roles", `public fun grant(registry: &mut Registry, proof: &Auth<ScopeA, ProtocolAdminRole>) {
    registry::grant_protocol_admin(registry, proof, @0xB)
}
`, "EC04007"],
  ["valid", `public fun read(proof: &Auth<ScopeA, OperatorRole>): address {
    auth::addr(proof)
}
`, null],
  ["package_only_constructor", `public fun issue(roles: &Roles, sender: address): Auth<ScopeA, OperatorRole> {
    auth::new(roles, sender)
}
`, "EC04001"],
  ["private_fields", `public fun forge(sender: address): Auth<ScopeA, OperatorRole> {
    Auth(sender)
}
`, "EC04001"],
  ["different_scope", `fun use_b(_proof: &Auth<ScopeB, OperatorRole>) {}
public fun use_a(proof: &Auth<ScopeA, OperatorRole>) { use_b(proof) }
`, "EC04007"],
  ["different_role", `fun use_operator(_proof: &Auth<ScopeA, OperatorRole>) {}
public fun use_owner(proof: &Auth<ScopeA, OwnerRole>) { use_operator(proof) }
`, "EC04007"],
  ["cannot_copy", `public fun duplicate(proof: &Auth<ScopeA, OperatorRole>): Auth<ScopeA, OperatorRole> {
    *proof
}
`, "EC05001"],
  ["cannot_store", `public struct StoredAuth has store { proof: Auth<ScopeA, OperatorRole> }
`, "EC05001"],
];

const temporary = await mkdtemp(join(tmpdir(), "upshift-auth-types-"));
try {
  for (const [name, body, expectedError] of cases) {
    const packagePath = join(temporary, name);
    await mkdir(join(packagePath, "sources"), { recursive: true });
    await writeFile(join(packagePath, "Move.toml"),
      '[package]\nname = "auth_type_checks"\nedition = "2024"\n'
      + '[dependencies]\nupshift_vault = { local = '
      + JSON.stringify(join(ROOT, "packages/upshift_vault")) + " }\n",
    );
    await writeFile(join(packagePath, "sources/checks.move"), "#[allow(unused_use)]\n" + imports + body);
    const result = await runCommand([
      "sui", "move", "--warnings-are-errors", "build", "--path", packagePath, "--build-env", "testnet",
    ], 120_000);
    const output = (result.stdout + result.stderr).replace(/\x1b\[[0-9;]*m/g, "");
    if (expectedError === null) assert.equal(result.status, 0, output);
    else {
      assert.notEqual(result.status, 0, output);
      assert(output.includes(`error[${expectedError}]`), output);
    }
    console.log(`PASS ${name}`);
  }
} finally {
  await rm(temporary, { recursive: true, force: true });
}
