# upshift_vault

Core Sui Move package for Upshift single-asset vaults. It owns the shared protocol Registry, scoped roles/authorization, vault accounting interfaces, fee calculations and withdrawal-request primitives. Each vault's unique share currency is created by the separate [share template](../upshift_share_template/README.md).

## Implementation status

The core package can be published to create its shared Registry. Lower-level modules are implemented; end-to-end Vault operations are still interface stubs.

| Module | Responsibility | Status |
|---|---|---|
| [registry](sources/registry.move) | Shared Registry, protocol-role grants/revocations, authorization issuance and version retirement. | Implemented |
| [versioning](sources/versioning.move) | Minimum compatibility marker and validity checks. | Implemented |
| [roles](sources/roles.move) | Typed role membership and two-step Owner handover with a 24-hour acceptance deadline. | Implemented |
| [auth](sources/auth.move) | Transaction-scoped `Auth<Scope, Role>` values issued after membership checks. | Implemented |
| [share_math](sources/share_math.move) | NAV, share conversions and pricing using u128 intermediate arithmetic. | Implemented |
| [fees](sources/fees.move) | FeeParams/FeeState, management/performance/instant fee calculations, accrual state and recipient splits. | Implemented |
| [timelock](sources/timelock.move) | Scheduled values under typed dynamic-field keys; schedule, execute and cancel helpers. | Implemented |
| [withdrawal](sources/withdrawal.move) | Derived withdrawal requests, share escrow, immutable timing and object lifecycle helpers. | Implemented |
| [vault_params](sources/vault_params.move) | Transaction-only VaultParams constructor and package-only reads. | Implemented |
| [vault](sources/vault.move) | Vault creation, governance, capital movements, user accounting, fee entries and reads. | Interface stubs |
| [coin_entry](sources/coin_entry.move) | Coin-share creation, deposits, redemption and withdrawal-request entry points. | Interface stubs |
| [pas_entry](sources/pas_entry.move) | PAS-share entry points and transfer/unlock approvals. | Interface stubs |
| [events](sources/events.move) | Governance/accounting event types and emitters. | Registry emitters implemented; remaining emitters are stubs |

Comments in stubbed modules describe intended behavior. Unused-field and selected unused-type/function warnings are allowed while those bodies are stubs. Implemented fee and withdrawal helpers do not imply that the Vault-level authorization, liquidity checks or payouts are operational.

## Coin and PAS shares

Coin and PAS share the same Vault, ledger, fee and withdrawal types. [Move.toml](Move.toml) pins PAS to commit `3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be`.

The 2026-10-06 Upshift meeting prioritized permissioned PAS vaults for initial delivery. PAS entry bodies remain stubs, and revised delivery dates still require stakeholder confirmation. Local requirements and pending policy decisions are maintained through the [documentation index](../../docs/README.md).

## Roles and authorization

| Role | Scope | Responsibility |
|---|---|---|
| ProtocolAdminRole | Registry | Manage protocol-role assignments. Package upgrades separately require possession of UpgradeCap. |
| VaultCreatorRole | Registry | Authorize vault creation; the creation implementation remains a stub. |
| OwnerRole | Vault's unique Share type | Intended vault configuration and Operator management. Vault entry bodies remain stubs. |
| OperatorRole | Vault's unique Share type | Intended capital movement and AUM reporting. Vault entry bodies remain stubs. |

### Registry administration

Publishing creates one shared Registry and grants only `ProtocolAdminRole` to the publisher. The protocol has no vault Owner. Vault creation requires an explicit `VaultCreatorRole` grant; protocol administration does not imply it. Administrators can grant and revoke either protocol role, but cannot revoke the last protocol administrator. Repeated grants and revocations of absent members leave state unchanged and emit no event.

Obtain `Auth<Registry, ProtocolAdminRole>` through `registry::auth` and use it in the same PTB for role changes. Authorization records membership at issuance: revoking a role prevents new authorization but does not invalidate an already-issued value within that transaction. Both issuance and role mutations check the compatibility version described below. Auth has `drop` only, so it cannot be copied or stored.

## Upgrade package

Each published version carries a compatibility marker, `versioning::breaking_version!()`. The Registry stores the minimum marker that may run. Authorization, role changes and the vault-creation UID accessor check it; reads do not.

Run the following commands from the repository root, using the intended client configuration:

1. If earlier code must stop running, increase the marker in [sources/versioning.move](sources/versioning.move). Otherwise leave it, and both packages keep working.
2. Upgrade the package with its UpgradeCap.

   ```sh
   sui client upgrade --upgrade-capability <UPGRADE_CAP_ID> packages/upshift_vault
   ```

3. If the marker was increased, call `retire_older_versions` on the **new** package right after the upgrade. Earlier code keeps running until this call and aborts with `EVersionRetired` after it.

   ```sh
   sui client call --package <NEW_PACKAGE_ID> --module registry \
     --function retire_older_versions --args <REGISTRY_ID>
   ```

For example, raising the marker from 1 to 2:

| Point in time | Registry minimum | Earlier package (marker 1) | New package (marker 2) |
|---|---|---|---|
| After initial publication | 1 | runs | — |
| After the upgrade with marker 2 | 1 | runs | runs |
| After retirement through the new package | 2 | aborts | runs |

Changing the source marker alone does not update Registry. The call in step 3 writes its new minimum.

`retire_older_versions` takes no version, capability or authorization, and anyone may call it: publishing a package with a higher marker is the authorization. It raises the minimum to the marker of the package being called, so that package always stays valid. The minimum never decreases, and a retired version cannot be enabled again.

- Anyone can retire earlier code once a higher marker is published. Switch front ends to the new package ID at upgrade time.
- The newest version cannot be stopped on its own. Fix it with another upgrade. Vault pause is the intended user-operation control, but its entry body is currently a stub.
- Registry neither stores nor checks UpgradeCap; custody stays with its holder.

## Build and test

Use the Sui CLI and run these commands from the repository root:

```sh
sui move --warnings-are-errors build --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_vault --build-env testnet
```

[tests/](tests/) contains Move unit tests for the implemented modules. Builds also check the stub interfaces' types and dependencies; they do not verify end-to-end Vault behavior.

External-package authorization/ability checks and real Registry publish/upgrade tests are described in [scripts/README.md](../../scripts/README.md).
