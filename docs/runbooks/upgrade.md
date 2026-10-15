# Upgrade the core package

An upgrade publishes a new version of the core package. Earlier versions keep running until they are retired. How the marker and retirement work: [Upgrade in the core README](../../packages/upshift_vault/README.md#upgrade). Variables and signing: [Runbooks](README.md).

## Decide first

- **Raise the marker or not.** Raise `versioning::breaking_version!()` when earlier versions must stop: a security fix, a change to accounting rules, or a release that earlier code cannot handle. The PAS release raises it to 2, and PAS vault creation aborts until the Registry's minimum is 2. Without a raised marker, earlier versions keep running.
- **Compatibility.** No module, public function or struct may be removed, and no public signature or struct layout may change. Modules, functions, types, dependencies and dynamic fields on existing objects may be added. The CLI rejects an incompatible upgrade before anything is signed.
- **Who switches to the new package ID.** Front ends, keepers, indexers and integrators such as Fluid. With a raised marker, anything still calling an earlier version stops at step 4.

## Before you start

- [ ] The release commit is checked out. `packages/upshift_vault/Published.toml` has this network's current entry: `published-at` is the current `CORE`, `version` is the UpgradeCap's `version`.
- [ ] `CORE`, `ORIGINAL`, `REGISTRY` and `UPGRADE_CAP` are set from the [records](README.md#records).
- [ ] The package builds and its tests pass, as in [initial publish](initial-publish.md#before-you-start).
- [ ] `node scripts/test_runbooks.mjs` passes. For a release that changes state handling, the same upgrade has run on Testnet over a vault with deposits and pending requests.
- [ ] `sui client object "${UPGRADE_CAP}" --json` shows owner `ADMIN` and `policy` `0`.

## 1. Upgrade — MPC `ADMIN`

```sh
VERSION=$(sui client object "${UPGRADE_CAP}" --json | jq -e '.content.version | tonumber + 1')
sui client upgrade packages/upshift_vault --upgrade-capability "${UPGRADE_CAP}" \
  --sender "${ADMIN}" --dry-run
sui client upgrade packages/upshift_vault --upgrade-capability "${UPGRADE_CAP}" \
  --sender "${ADMIN}" --serialize-unsigned-transaction > tx.b64
```

Sign and execute with `RECORD="deployments/${NETWORK}/core/upgrade-${VERSION}.json"`, then:

```sh
OLD_CORE="${CORE}"
CORE=$(published "${RECORD}")
```

`ORIGINAL` does not change.

## 2. Record the publication

```sh
record_publication packages/upshift_vault "deployments/${NETWORK}/core/upgrade-${VERSION}.json"
sui client verify-source packages/upshift_vault
```

This network's entry gets the new `CORE` as `published-at` and `VERSION` as `version`; `original-id` and `upgrade-capability` stay. Expect `Source verification succeeded!`, and commit the file with the record.

## 3. Switch callers to the new `CORE`

Both versions run now. Switch every caller before step 4.

- Call targets change to the new `CORE`. Types and the events of existing types keep `ORIGINAL`.
- Types and events added by this upgrade carry the new `CORE`'s ID.

## 4. Retire earlier versions — any address, only if the marker was raised

Step 3 can take days, so this step sets `VERSION` and `OLD_CORE` again, from the UpgradeCap and the records. Set the other IDs from the [records](README.md#records) first.

```sh
VERSION=$(sui client object "${UPGRADE_CAP}" --json | jq -e '.content.version | tonumber')
if [ "${VERSION}" = 2 ]; then PREVIOUS=publish; else PREVIOUS="upgrade-$((VERSION - 1))"; fi
OLD_CORE=$(published "deployments/${NETWORK}/core/${PREVIOUS}.json")
sui client ptb --move-call "${CORE}::registry::retire_older_versions" "@${REGISTRY}" --json \
  | tee "deployments/${NETWORK}/core/upgrade-${VERSION}-retire.json" | jq -e '.effects.status.status == "success"'
```

It needs no role, so any funded address may send it; the MPC flow is not needed. Through the new package it raises the Registry's minimum to the new marker. Commit the record.

- Check `MinVersionRaised` with the previous and the new minimum. A repeated call emits nothing.
- `sui client object "${REGISTRY}" --json` shows the new `versioning.min_version`.
- The earlier version now aborts in `versioning`:

  ```sh
  sui client ptb --move-call "${OLD_CORE}::registry::assert_valid_version" "@${REGISTRY}" --dry-run
  ```

## If the upgrade itself is wrong

A package cannot be rolled back. Pause the affected vaults ([incident response](incident-response.md)), then publish a fixed version with this runbook. Retirement cannot stop the newest version; only a later upgrade replaces it.
