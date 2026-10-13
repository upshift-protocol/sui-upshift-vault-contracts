#!/usr/bin/env node
// Check authorization and creation-input visibility and abilities using external Move packages.
import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ROOT, runCommand } from "./lib/sui_localnet.mjs";

const imports = `module auth_type_checks::checks;
use upshift_vault::{
    auth::{Self, Auth},
    coin_entry,
    fees::{Self, FeeParams},
    registry::{Self, Registry},
    roles::{Roles, OwnerRole, OperatorRole, ProtocolAdminRole, VaultCreatorRole},
    share_math,
    vault::{Self, Vault},
    vault_params::{Self, VaultParams},
    withdrawal::{Self, WithdrawalRequest},
};
public struct ScopeA has drop {}
public struct ScopeB has drop {}
`;
const createVault = (declaration, share) => `${declaration}
public fun create<A>(
    registry: &mut Registry,
    treasury: sui::coin::TreasuryCap<${share}>,
    metadata: sui::coin_registry::MetadataCap<${share}>,
    asset: &sui::coin_registry::Currency<A>,
    currency: &sui::coin_registry::Currency<${share}>,
    proof: &Auth<Registry, VaultCreatorRole>,
    params: VaultParams,
    clock: &sui::clock::Clock,
    ctx: &mut TxContext,
): Vault<A, ${share}> {
    coin_entry::create_vault(registry, treasury, metadata, asset, currency, proof, params, clock, ctx)
}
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
  ["params_can_be_built_and_returned", `public fun build(): VaultParams {
    let fee_params = fees::new_params(0, 0, 0, 0, vector[], vector[]);
    vault_params::new(@0xA, vector[], 0, 0, 0, 0, 0, 0, false, vector[], 0, 0, 0, fee_params)
}
`, null],
  ["vault_params_cannot_be_stored", `#[allow(unused_field)]
public struct StoredParams has store { params: VaultParams }
`, "EC05001"],
  ["fee_params_cannot_be_stored", `#[allow(unused_field)]
public struct StoredParams has store { params: FeeParams }
`, "EC05001"],
  ["price_read_takes_the_registry", `public fun price<A, S>(vault: &Vault<A, S>, registry: &Registry): u128 {
    vault::share_price(vault, registry)
}
`, null],
  ["price_math_is_package_only", `public fun price(): u128 { share_math::share_price(1, 1, 6) }
`, "EC04001"],
  ["fee_math_is_package_only", `public fun fee(): u64 { fees::management_fee(1, 1, 1) }
`, "EC04001"],
  ["allow_list_setter_is_package_only", `public fun allow<A, S>(
    vault: &mut Vault<A, S>, registry: &Registry, proof: &Auth<S, OwnerRole>,
) {
    vault::set_allowed(vault, registry, proof, @0xB, true)
}
`, "EC04001"],
  ["request_escrow_is_package_only", `public fun take<S>(request: WithdrawalRequest<S>): sui::balance::Balance<S> {
    withdrawal::destroy(request)
}
`, "EC04001"],
  ["request_cannot_be_stored", `#[allow(unused_field)]
public struct Holder<phantom S> has key { id: UID, request: WithdrawalRequest<S> }
`, "EC05001"],
  ["registry_share_type_can_back_a_vault", createVault("public struct Fresh has key { id: UID }", "Fresh"), null],
  // A one-time-witness type comes from the legacy coin API, whose regulated state the
  // CoinRegistry cannot tell after migration.
  ["legacy_share_type_cannot_back_a_vault", createVault("public struct Legacy has drop {}", "Legacy"), "EC05001"],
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
