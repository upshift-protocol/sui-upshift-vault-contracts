# Initial publish

Publish the core package once per network, then grant VaultCreatorRole. Afterwards `ADMIN` holds ProtocolAdminRole and the UpgradeCap, and the Registry is shared. Variables and signing: [Runbooks](README.md).

## Decide first

- **`ADMIN` publishes.** The publisher receives ProtocolAdminRole and the UpgradeCap, so publishing from the MPC address leaves nothing to hand over. If the MPC wallet cannot sign a publish transaction, follow [Fallback: publish from a deployer key](#fallback-publish-from-a-deployer-key).
- **`CREATOR`**, the address that creates vaults. It may be `ADMIN`.
- **Keep the UpgradeCap on the compatible policy.** The PAS release is an upgrade of this package. Do not restrict the cap or make the package immutable.
- **A second ProtocolAdmin.** If `ADMIN`'s key is lost, no one can grant or revoke protocol roles until an upgrade adds a way. A second ProtocolAdmin, held apart from `ADMIN`, is the only recovery inside the contracts (step 4).

## Before you start

- [ ] The release commit is checked out and `git status` is clean.
- [ ] `sui client switch --env "$NETWORK"`, and `sui client active-env` prints it.
- [ ] `packages/upshift_vault/Published.toml` has no `[published.<network>]` entry for this network, and `deployments/${NETWORK}` does not exist.
- [ ] The package builds and its tests pass:

  ```sh
  sui move --warnings-are-errors build --path packages/upshift_vault --build-env "$NETWORK"
  sui move --warnings-are-errors test --path packages/upshift_vault --build-env "$NETWORK"
  ```

- [ ] `ADMIN` holds SUI for gas. The dry run in step 1 shows the cost.

## 1. Publish — MPC `ADMIN`

```sh
sui client publish packages/upshift_vault --sender "${ADMIN}" --dry-run
sui client publish packages/upshift_vault --sender "${ADMIN}" --serialize-unsigned-transaction > tx.b64
```

Sign and execute with `RECORD="deployments/${NETWORK}/core/publish.json"`, then read the IDs:

```sh
CORE=$(published "${RECORD}")
ORIGINAL="${CORE}"
REGISTRY=$(created ::registry::Registry "${RECORD}")
UPGRADE_CAP=$(created ::package::UpgradeCap "${RECORD}")
```

Check one `RoleGranted` event: ProtocolAdminRole for `ADMIN`. The UpgradeCap's owner is `ADMIN`.

## 2. Record the publication

The client writes `Published.toml` only for a transaction it executes itself, so write it from the record. Then check the published bytecode against the source:

```sh
record_publication packages/upshift_vault "deployments/${NETWORK}/core/publish.json"
sui client verify-source packages/upshift_vault
```

Expect `Source verification succeeded!`. Upgrades read the file.

## 3. Grant VaultCreatorRole — MPC `ADMIN`

```sh
sui client ptb \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" \
  --assign admin_auth \
  --move-call "${CORE}::registry::grant_vault_creator" "@${REGISTRY}" admin_auth "@${CREATOR}" \
  --sender "@${ADMIN}" --serialize-unsigned-transaction > tx.b64
```

Sign and execute with `RECORD="deployments/${NETWORK}/core/grant-vault-creator.json"`. Check one `RoleGranted` event: VaultCreatorRole for `CREATOR`.

## 4. Grant a second ProtocolAdmin — MPC `ADMIN`, if decided

The same transaction as step 3 with `grant_protocol_admin` and the second address, recorded in `grant-protocol-admin.json`. Check `RoleGranted` with ProtocolAdminRole.

## 5. Check

```sh
sui client object "${REGISTRY}" --json
sui client object "${UPGRADE_CAP}" --json
```

- Registry: `protocol_admin_count` is the number of admins, `versioning.min_version` is `1`.
- UpgradeCap: owner `ADMIN`, `policy` `0` (compatible), `version` `1`.

Commit `packages/upshift_vault/Published.toml` and `deployments/${NETWORK}`.

## Fallback: publish from a deployer key

If the MPC wallet cannot sign a publish, a temporary deployer key `DEPLOYER` publishes. It is the client's active address for both commands below.

```sh
RECORD="deployments/${NETWORK}/core/publish.json"
mkdir -p "deployments/${NETWORK}/core"
sui client publish packages/upshift_vault --json \
  | tee "${RECORD}" | jq -e '.effects.status.status == "success"'
```

Read `CORE`, `ORIGINAL`, `REGISTRY` and `UPGRADE_CAP` from the record as in step 1. The next transaction hands everything to `ADMIN` at once:

```sh
sui client ptb \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" \
  --assign admin_auth \
  --move-call "${CORE}::registry::grant_protocol_admin" "@${REGISTRY}" admin_auth "@${ADMIN}" \
  --move-call "${CORE}::registry::revoke_protocol_admin" "@${REGISTRY}" admin_auth "@${DEPLOYER}" \
  --transfer-objects "[@${UPGRADE_CAP}]" "@${ADMIN}" \
  --json | tee "deployments/${NETWORK}/core/handover.json" | jq -e '.effects.status.status == "success"'
```

- The authorization taken at the start stays usable after the revocation in the same transaction, and the revocation passes because `ADMIN` was granted first.
- Check `RoleGranted` for `ADMIN`, `RoleRevoked` for `DEPLOYER` and the UpgradeCap's owner.
- The client executed this publish, so it wrote `Published.toml` itself; `record_publication` would leave it unchanged. Continue with `verify-source` in step 2, then step 3.
