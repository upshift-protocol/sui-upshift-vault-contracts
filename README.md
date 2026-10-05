# sui-upshift-vault-contracts

Sui Move vault foundations and asset/function interfaces for Upshift.

## Packages

- `packages/upshift_vault`: core vault package.
- `packages/upshift_share_template`: share package template, published separately for each vault. Its package name is `upshift_share`.

The `versioning`, `roles`, `auth` and `registry` modules are implemented, along with Registry event emission and share currency creation in the share template. The core package can be published to create its shared Registry. Vault operations and the remaining core modules still contain interface stubs with bare `abort`.

Coin and PAS shares use the same vault, ledger, fee and withdrawal types. PAS is pinned to commit `3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be`.

PAS interfaces are included in this package. Whether PAS is included in the Phase 1 release remains undecided.

Comments in stubbed modules describe intended behavior. Unused-field and selected unused-type/function warnings are allowed while those bodies are stubs.

## Registry administration

Publishing creates one shared Registry and grants only `ProtocolAdminRole` to the publisher. The protocol has no vault Owner. Vault creation requires an explicit `VaultCreatorRole` grant; protocol administration does not imply it. Administrators can grant and revoke either protocol role, but cannot revoke the last protocol administrator. Repeated grants and revocations of absent members leave state unchanged and emit no event.

Obtain `Auth<Registry, ProtocolAdminRole>` through `registry::auth` and use it in the same PTB for role changes. Authorization records membership at issuance: revoking a role prevents new authorization but does not invalidate an already-issued value within that transaction. Both issuance and role mutations check the current compatibility version.

Before the **first package upgrade**, the package UpgradeCap holder must call `registry::bind_upgrade_cap` with the Registry and its UpgradeCap. Binding verifies that the cap's current package ID matches the original package defining Registry and records the cap's object ID permanently. The Registry stores the ID, not the capability itself, so custody remains with its holder. Binding can happen only once; a package upgraded before binding no longer satisfies the initial package-ID check.

Only the bound UpgradeCap can block or unblock compatibility versions. Its object ID stays stable across upgrades, even though its package ID changes. Version management and read APIs remain available while the current compatibility version is blocked, allowing the holder to recover through `unblock_version`. Role changes, new authorization and the internal vault-creation UID accessor are blocked. Compatibility markers advance only for upgrades that must allow retiring earlier code, rather than for every package upgrade.

## Share creation

Set the template metadata and match `DECIMALS` to the deposit asset before publishing a share package per vault. Publishing transfers a one-use `ShareCreatorCap` to the publisher. Its holder can call `share::create_share` with that capability and the shared CoinRegistry in a PTB. The call consumes the creator capability, registers and shares the Currency, and returns `TreasuryCap<SHARE>` and `MetadataCap<SHARE>` with zero initial supply. Pass the returned capabilities into vault creation or transfer them to their intended custodian. Publishing authority and production capability custody remain requirements to confirm.

## Build

```sh
sui move --warnings-are-errors build --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors build --path packages/upshift_share_template --build-env testnet
```

## Test

The JavaScript scripts require Node.js 22 or newer and the Sui CLI. They use only Node.js built-in modules; no npm install is needed.

```sh
sui move --warnings-are-errors test --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_share_template --build-env testnet
node scripts/check_auth_types.mjs
node scripts/test_share_publish.mjs
node scripts/test_registry_publish.mjs
```

The authorization script builds temporary external packages to check visibility, Scope/Role separation, Registry role-management boundaries and non-copyable/non-storable proofs. The publish scripts use temporary genesis accounts and explicit local client configs, then shut down their local networks. The share script verifies two independent share currencies, metadata and capability references, and mint/burn supply changes. The Registry script verifies publication, Admin-only bootstrap, role and version events, UpgradeCap binding, real package upgrades, rejection of blocked code and recovery. These scripts do not use the user's wallet or a public Sui network.
