#!/usr/bin/env node
// Check what another package can do with upshift_vault: which functions it can call, which Auth a
// call accepts, and which values it cannot copy or store. The Move unit tests run inside the
// package, where package-only functions are callable, so they cannot show what an outside caller
// is refused.
//
// Each case builds one small package that depends on packages/upshift_vault as it is in the
// working tree, with `sui move --warnings-are-errors build`; nothing is published. An accepted
// case must build. A rejected case must fail with the compiler error that REJECTED gives for its
// reason. The cases:
//   Registry: registry::auth gives an Auth for a Registry role; the Registry's UID stays inside;
//     propose_protocol_admin takes only the Registry's ProtocolAdmin Auth.
//   Auth: another package reads its address, but cannot issue, copy or store one.
//   Pause: pause takes a vault-scoped Auth; unpause takes only the Owner's, not a Pauser's.
//   Vault creation: VaultParams and FeeParams can be built and returned but not stored; the share
//     type must have `key`.
//   Price and fees: a vault's share price is read with the Registry; the math behind it and the
//     fee math stay inside.
//   Withdrawal request: another package cannot take out its escrow or put it in an object.
//   PAS: another package cannot forge an approval witness or reach the PAS state, but can call
//     approve_transfer and read an allocation.
import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ROOT, runCommand } from "./lib/sui_localnet.mjs";

// The compiler error that must come with each reason for a rejection.
const REJECTED = {
  "package-only": "EC04001", // restricted visibility: a public(package) function
  "wrong role": "EC04007", // incompatible types: another Auth type
  "wrong scope": "EC04007",
  "no copy": "EC05001", // ability constraint not satisfied
  "no store": "EC05001",
  "no key": "EC05001",
  "private constructor": "EC04001", // a struct is packed only in its own module
};
// The same pas dependency as packages/upshift_vault/Move.toml, so a case can name PAS types.
const PAS_DEPENDENCY =
  (await readFile(join(ROOT, "packages/upshift_vault/Move.toml"), "utf8"))
    .split("\n")
    .find((line) => line.startsWith("pas = ")) + "\n";
const imports = `module auth_type_checks::checks;
use upshift_vault::{
    auth::{Self, Auth},
    coin_entry,
    fees::{Self, FeeParams},
    pas_entry,
    pas_state,
    registry::{Self, Registry},
    roles::{Roles, OperatorRole, OwnerRole, PauserRole, ProtocolAdminRole, VaultCreatorRole},
    share_math,
    vault::{Self, Vault},
    vault_params::{Self, VaultParams},
    withdrawal::{Self, WithdrawalRequest},
};
public struct ScopeA has drop {}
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
// Each case: what it tries, the module's body, and null when the compiler must accept it or the
// reason when it must reject it.
const groups = {
  Registry: [
    [
      "registry::auth",
      `public fun issue(registry: &Registry, ctx: &TxContext): Auth<Registry, ProtocolAdminRole> {
    registry::auth(registry, ctx)
}
`,
      null,
    ],
    [
      "registry::uid_mut",
      `public fun borrow_uid(registry: &mut Registry): &mut UID {
    registry::uid_mut(registry)
}
`,
      "package-only",
    ],
    [
      "propose_protocol_admin, VaultCreator Auth",
      `public fun propose(registry: &mut Registry, proof: &Auth<Registry, VaultCreatorRole>) {
    registry::propose_protocol_admin(registry, proof, @0xB)
}
`,
      "wrong role",
    ],
    [
      "propose_protocol_admin, other scope's Auth",
      `public fun propose(registry: &mut Registry, proof: &Auth<ScopeA, ProtocolAdminRole>) {
    registry::propose_protocol_admin(registry, proof, @0xB)
}
`,
      "wrong scope",
    ],
  ],
  Auth: [
    [
      "auth::addr",
      `public fun read(proof: &Auth<ScopeA, OperatorRole>): address {
    auth::addr(proof)
}
`,
      null,
    ],
    [
      "auth::new",
      `public fun issue(roles: &Roles, sender: address): Auth<ScopeA, OperatorRole> {
    auth::new(roles, sender)
}
`,
      "package-only",
    ],
    [
      "copy an Auth",
      `public fun duplicate(proof: &Auth<ScopeA, OperatorRole>): Auth<ScopeA, OperatorRole> {
    *proof
}
`,
      "no copy",
    ],
    [
      "Auth in a store struct",
      `public struct StoredAuth has store { proof: Auth<ScopeA, OperatorRole> }
`,
      "no store",
    ],
  ],
  Pause: [
    [
      "pause, Pauser Auth",
      `public fun stop<A, S>(vault: &mut Vault<A, S>, registry: &Registry, proof: &Auth<S, PauserRole>) {
    vault::pause(vault, registry, proof)
}
`,
      null,
    ],
    [
      "pause, Registry Auth",
      `public fun stop<A, S>(vault: &mut Vault<A, S>, registry: &Registry, proof: &Auth<Registry, OwnerRole>) {
    vault::pause(vault, registry, proof)
}
`,
      "wrong scope",
    ],
    [
      "unpause, Pauser Auth",
      `public fun reopen<A, S>(vault: &mut Vault<A, S>, registry: &Registry, proof: &Auth<S, PauserRole>) {
    vault::unpause(vault, registry, proof)
}
`,
      "wrong role",
    ],
  ],
  "Vault creation": [
    [
      "fees::new_params, vault_params::new",
      `public fun build(): VaultParams {
    let fee_params = fees::new_params(0, 0, 0, 0, vector[], vector[]);
    vault_params::new(@0xA, vector[], 0, 0, 0, 0, 0, 0, 0, 0, 0, fee_params)
}
`,
      null,
    ],
    [
      "VaultParams in a store struct",
      `#[allow(unused_field)]
public struct StoredParams has store { params: VaultParams }
`,
      "no store",
    ],
    [
      "FeeParams in a store struct",
      `#[allow(unused_field)]
public struct StoredParams has store { params: FeeParams }
`,
      "no store",
    ],
    [
      "create_vault, share type with key",
      createVault("public struct Fresh has key { id: UID }", "Fresh"),
      null,
    ],
    // A one-time-witness type comes from the legacy coin API, whose regulated state the
    // CoinRegistry cannot tell after migration.
    [
      "create_vault, one-time witness share",
      createVault("public struct Legacy has drop {}", "Legacy"),
      "no key",
    ],
  ],
  "Price and fees": [
    [
      "vault::share_price",
      `public fun price<A, S>(vault: &Vault<A, S>, registry: &Registry): u128 {
    vault::share_price(vault, registry)
}
`,
      null,
    ],
    [
      "share_math::share_price",
      `public fun price(): u128 { share_math::share_price(1, 1, 6) }
`,
      "package-only",
    ],
    [
      "fees::instant_redemption_fee",
      `public fun fee(): u64 { fees::instant_redemption_fee(1, 1) }
`,
      "package-only",
    ],
  ],
  "Withdrawal request": [
    [
      "withdrawal::destroy",
      `public fun take<S>(request: WithdrawalRequest<S>): sui::balance::Balance<S> {
    withdrawal::destroy(request)
}
`,
      "package-only",
    ],
    [
      "WithdrawalRequest in an object",
      `#[allow(unused_field)]
public struct Holder<phantom S> has key { id: UID, request: WithdrawalRequest<S> }
`,
      "no store",
    ],
  ],
  PAS: [
    [
      "pack ShareTransferApproval",
      `public fun forge<S>(): pas_entry::ShareTransferApproval<S> {
    pas_entry::ShareTransferApproval()
}
`,
      "private constructor",
    ],
    [
      "pack ShareUnlockApproval",
      `public fun forge<S>(): pas_entry::ShareUnlockApproval<S> {
    pas_entry::ShareUnlockApproval()
}
`,
      "private constructor",
    ],
    [
      "pack ShareClawbackApproval",
      `public fun forge<S>(): pas_entry::ShareClawbackApproval<S> {
    pas_entry::ShareClawbackApproval()
}
`,
      "private constructor",
    ],
    [
      "vault::attach_policy_cap",
      `public fun attach<A, S>(vault: &mut Vault<A, S>, cap: pas::policy::PolicyCap<sui::balance::Balance<S>>) {
    vault::attach_policy_cap(vault, cap)
}
`,
      "package-only",
    ],
    [
      "vault::set_allocation",
      `public fun set<A, S>(vault: &mut Vault<A, S>, allocation: pas_state::Allocation) {
    vault::set_allocation(vault, @0xA, allocation)
}
`,
      "package-only",
    ],
    [
      "vault::close_seized_request",
      `public fun close<A, S>(vault: &mut Vault<A, S>, registry: &Registry, request: WithdrawalRequest<S>): sui::balance::Balance<S> {
    vault::close_seized_request(vault, registry, request)
}
`,
      "package-only",
    ],
    [
      "pas_state::record_deposit",
      `public fun record(allocation: &mut pas_state::Allocation) {
    pas_state::record_deposit(allocation, 1, 1)
}
`,
      "package-only",
    ],
    [
      "pas_entry::approve_transfer",
      `public fun approve<A, S>(
    vault: &Vault<A, S>,
    registry: &Registry,
    request: &mut pas::request::Request<pas::send_funds::SendFunds<sui::balance::Balance<S>>>,
) {
    pas_entry::approve_transfer(vault, registry, request)
}
`,
      null,
    ],
    [
      "pas_entry::allocation",
      `public fun read<A, S>(vault: &Vault<A, S>): (u64, u64) {
    pas_entry::allocation(vault, @0xA)
}
`,
      null,
    ],
  ],
};
const width = Math.max(
  ...Object.values(groups)
    .flat()
    .map(([tried]) => tried.length),
);

console.log(
  "check_auth_types: one package per case, built against upshift_vault; PASS = expected verdict.",
);
const temporary = await mkdtemp(join(tmpdir(), "upshift-auth-types-"));
try {
  let index = 0;
  for (const [heading, cases] of Object.entries(groups)) {
    console.log(`\n${heading}`);
    for (const [tried, body, reason] of cases) {
      const packagePath = join(temporary, String(index++));
      await mkdir(join(packagePath, "sources"), { recursive: true });
      await writeFile(
        join(packagePath, "Move.toml"),
        '[package]\nname = "auth_type_checks"\nedition = "2024"\n' +
          "[dependencies]\nupshift_vault = { local = " +
          JSON.stringify(join(ROOT, "packages/upshift_vault")) +
          " }\n" +
          PAS_DEPENDENCY,
      );
      await writeFile(
        join(packagePath, "sources/checks.move"),
        "#[allow(unused_use)]\n" + imports + body,
      );
      const result = await runCommand(
        [
          "sui",
          "move",
          "--warnings-are-errors",
          "build",
          "--path",
          packagePath,
          "--build-env",
          "testnet",
        ],
        120_000,
      );
      const output = (result.stdout + result.stderr).replace(/\x1b\[[0-9;]*m/g, "");
      if (reason === null) {
        assert.equal(result.status, 0, output);
        console.log(`  PASS  accepted  ${tried}`);
      } else {
        assert.notEqual(result.status, 0, output);
        assert(output.includes(`error[${REJECTED[reason]}]`), output);
        console.log(`  PASS  rejected  ${tried.padEnd(width)}  ${reason}`);
      }
    }
  }
} finally {
  await rm(temporary, { recursive: true, force: true });
}
