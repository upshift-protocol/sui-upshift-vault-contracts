# sui-upshift-vault-contracts

Sui Move vault foundations and asset/function interfaces for Upshift.

## Packages

- `packages/upshift_vault`: core vault package.
- `packages/upshift_share_template`: share package template, published separately for each vault. Its package name is `upshift_share`.

The `versioning`, `roles`, `auth`, `registry`, `share_math`, `fees`, `timelock`, `withdrawal` and `vault_params` modules are implemented, along with Registry event emission and share currency creation in the share template. The core package can be published to create its shared Registry. Vault operations, the Coin and PAS entry modules and the remaining event emitters still contain interface stubs with bare `abort`.

Coin and PAS shares use the same vault, ledger, fee and withdrawal types. PAS is pinned to commit `3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be`.

PAS interfaces are included in this package. Whether PAS is included in the Phase 1 release remains undecided.

Comments in stubbed modules describe intended behavior. Unused-field and selected unused-type/function warnings are allowed while those bodies are stubs.

## Registry administration

Publishing creates one shared Registry and grants only `ProtocolAdminRole` to the publisher. The protocol has no vault Owner. Vault creation requires an explicit `VaultCreatorRole` grant; protocol administration does not imply it. Administrators can grant and revoke either protocol role, but cannot revoke the last protocol administrator. Repeated grants and revocations of absent members leave state unchanged and emit no event.

Obtain `Auth<Registry, ProtocolAdminRole>` through `registry::auth` and use it in the same PTB for role changes. Authorization records membership at issuance: revoking a role prevents new authorization but does not invalidate an already-issued value within that transaction. Both issuance and role mutations check the compatibility version described under [Upgrade package](#upgrade-package).

## Upgrade package

Each published version of the core package carries a compatibility marker, `versioning::breaking_version!()`. The Registry stores the minimum marker that may run. Authorization, role changes and the vault-creation UID accessor check it; reads do not.

1. If earlier code must stop running, increase the marker in `packages/upshift_vault/sources/versioning.move`. Otherwise leave it, and both packages keep working.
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
| After publication | 1 | runs | — |
| After the upgrade with the marker set to 2 | 1 | runs | runs |
| After `retire_older_versions` on the new package | 2 | aborts | runs |

Changing the marker is the only source change. The call in step 3 is what writes the new minimum.

`retire_older_versions` takes no version, capability or authorization, and anyone may call it: publishing a package with a higher marker is the authorization. It raises the minimum to the marker of the package being called, so that package always stays valid. The minimum never decreases, and a retired version cannot be enabled again.

- Anyone can retire earlier code once a higher marker is published. Switch front ends to the new package ID at upgrade time.
- The newest version cannot be stopped on its own. Fix it with another upgrade, and use the vault pause to stop user operations in the meantime.
- The Registry neither stores nor checks the UpgradeCap; custody stays with its holder.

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

The authorization script builds temporary external packages to check visibility, Scope/Role separation, Registry role-management boundaries and non-copyable/non-storable proofs. It also checks that vault creation params can be built by another package and cannot be stored. The publish scripts use temporary genesis accounts and explicit local client configs, then shut down their local networks. The share script verifies two independent share currencies, metadata and capability references, and mint/burn supply changes. The Registry script verifies publication, Admin-only bootstrap, role and version events, a real package upgrade, retirement of the earlier package by an address holding no role, and rejection of retired code. These scripts do not use the user's wallet or a public Sui network.
