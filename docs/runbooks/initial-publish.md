# Initial publish

Publish the core package once per network, then grant VaultCreatorRole. Afterwards `ADMIN` holds ProtocolAdminRole and the UpgradeCap, and the Registry is shared.

## Decide first

- **`ADMIN` publishes.** The publisher receives ProtocolAdminRole and the UpgradeCap, so publishing from `ADMIN` leaves nothing to hand over. If `ADMIN`'s wallet cannot sign a publish transaction, follow [Fallback: publish from a deployer key](#fallback-publish-from-a-deployer-key).
- **`CREATOR`**, the address that creates vaults. It may be `ADMIN`.
- **Keep the UpgradeCap on the compatible policy.** The PAS release is an upgrade of this package. Do not restrict the cap or make the package immutable.
- **A second ProtocolAdmin.** If `ADMIN`'s key is lost, no one can grant or revoke protocol roles until an upgrade adds a way. A second ProtocolAdmin, held apart from `ADMIN`, is the only recovery inside the contracts (step 4).

## Before you start

- [ ] The release commit is checked out and `git status` is clean.
- [ ] `packages/upshift_vault/Published.toml` has no `[published.<network>]` entry for this network, and `deployments/<network>` does not exist.
- [ ] `ADMIN` holds SUI for gas; `build_tx` in step 1 shows the cost. Its key is in the client's keystore, or its wallet can sign ([signing](README.md#signing)).

At the repository root, set up the shell, then build and test the package. Run this block again to resume in a later shell.

```sh
source docs/runbooks/functions.sh
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
load_ids                          # after step 1: sets and prints the IDs of the core
ADMIN=0x...                       # publishes, then holds ProtocolAdminRole and the UpgradeCap
CREATOR=0x...                     # creates vaults
sui move --warnings-are-errors build --path packages/upshift_vault --build-env "${NETWORK}"
sui move --warnings-are-errors test --path packages/upshift_vault --build-env "${NETWORK}"
```

## 1. Publish (`ADMIN`)

```sh
RECORD="deployments/${NETWORK}/core/publish.json"
build_tx ADMIN publish packages/upshift_vault
SIGNATURE=$(sign_tx ADMIN)
execute_and_record "${RECORD}" "${SIGNATURE}"
load_ids
```

Check one `RoleGranted` event: ProtocolAdminRole for `ADMIN`. `load_ids` prints `CORE`, `ORIGINAL`, `REGISTRY` and `UPGRADE_CAP`.

## 2. Record the publication

The client writes `Published.toml` only for a transaction it executes itself, so write it from the record. Then check the published bytecode against the source:

```sh
record_publication packages/upshift_vault "deployments/${NETWORK}/core/publish.json"
sui client verify-source packages/upshift_vault
```

Expect `Source verification succeeded!`. Upgrades read the file.

## 3. Grant VaultCreatorRole (`ADMIN`)

```sh
RECORD="deployments/${NETWORK}/core/grant-vault-creator.json"
build_tx ADMIN ptb \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" \
  --assign admin_auth \
  --move-call "${CORE}::registry::grant_vault_creator" "@${REGISTRY}" admin_auth "@${CREATOR}"
SIGNATURE=$(sign_tx ADMIN)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

Check one `RoleGranted` event: VaultCreatorRole for `CREATOR`.

## 4. Grant a second ProtocolAdmin (`ADMIN`), if decided

```sh
SECOND_ADMIN=0x...                # held apart from ADMIN
RECORD="deployments/${NETWORK}/core/grant-protocol-admin.json"
build_tx ADMIN ptb \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" \
  --assign admin_auth \
  --move-call "${CORE}::registry::grant_protocol_admin" "@${REGISTRY}" admin_auth "@${SECOND_ADMIN}"
SIGNATURE=$(sign_tx ADMIN)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

Check one `RoleGranted` event: ProtocolAdminRole for `SECOND_ADMIN`.

## 5. Check

```sh
roles "${REGISTRY}"
sui client object "${REGISTRY}" --json | jq '.content | {protocol_admin_count, min_version: .versioning.min_version}'
sui client object "${UPGRADE_CAP}" --json | jq '{owner, policy: .content.policy, version: .content.version}'
```

- `roles` lists each ProtocolAdmin and `CREATOR`'s VaultCreatorRole. `min_version` is the published code's `versioning::breaking_version!()`, `2` since the PAS release.
- The UpgradeCap's owner is `ADMIN`, its `policy` `0` (compatible) and its `version` `1`.

## 6. Tag the release

CI's `scripts/test_upgrade.mjs` checks that the code can upgrade from each network's latest release tag. Tag the commit that was published: it is still checked out, as the records are not committed yet.

```sh
git tag -m "$(release_tag)" "$(release_tag)"
git push origin "$(release_tag)"
```

`release_tag` prints `release/<network>/v1`. Then commit `packages/upshift_vault/Published.toml` and `deployments/<network>`.

## Fallback: publish from a deployer key

If `ADMIN`'s wallet cannot sign a publish, a temporary deployer key publishes: the client's active address. It then hands everything to `ADMIN` at once.

```sh
DEPLOYER=$(sui client active-address)
run_and_record "deployments/${NETWORK}/core/publish.json" sui client publish packages/upshift_vault --json
load_ids
run_and_record "deployments/${NETWORK}/core/handover.json" sui client ptb \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" \
  --assign admin_auth \
  --move-call "${CORE}::registry::grant_protocol_admin" "@${REGISTRY}" admin_auth "@${ADMIN}" \
  --move-call "${CORE}::registry::revoke_protocol_admin" "@${REGISTRY}" admin_auth "@${DEPLOYER}" \
  --transfer-objects "[@${UPGRADE_CAP}]" "@${ADMIN}" --json
```

- The authorization taken at the start stays usable after the revocation in the same transaction, and the revocation passes because `ADMIN` was granted first.
- Check `RoleGranted` for `ADMIN` and `RoleRevoked` for `DEPLOYER`, then the UpgradeCap's owner as in step 5.
- The client executed this publish, so it wrote `Published.toml` itself; `record_publication` leaves it unchanged. Continue with step 2, then step 3.
