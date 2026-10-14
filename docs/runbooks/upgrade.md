# Upgrade the core package

An upgrade publishes a new version of the core package. Earlier versions keep running until they are retired. How the marker and retirement work: [Upgrade in the core README](../../packages/upshift_vault/README.md#upgrade). Variables and signing: [Runbooks](README.md).

## Decide first

- **Raise the marker or not.** Raise `versioning::breaking_version!()` when earlier versions must stop: a security fix, a change to accounting rules, or a release that earlier code cannot handle. The PAS release raises it to 2, and PAS vault creation aborts until the Registry's minimum is 2. Without a raised marker, earlier versions keep running.
- **Compatibility.** No module, public function or struct may be removed, and no public signature or struct layout may change. Modules, functions, types, dependencies and dynamic fields on existing objects may be added. The CLI rejects an incompatible upgrade before anything is signed.
- **Who switches to the new package ID.** Front ends, keepers, indexers and integrators such as Fluid. With a raised marker, anything still calling an earlier version stops at step 4.

## Before you start

- [ ] The release commit is checked out. `packages/upshift_vault/Published.toml` has this network's current entry: `published-at` is the current `CORE`, `version` is the UpgradeCap's `version`.
- [ ] The package builds and its tests pass, as in [initial publish](initial-publish.md#before-you-start).
- [ ] `node scripts/test_runbooks.mjs` passes. For a release that changes state handling, the same upgrade has run on Testnet over a vault with deposits and pending requests.
- [ ] `sui client object "${UPGRADE_CAP}" --json` shows owner `ADMIN` and `policy` `0`.

## 1. Upgrade — MPC `ADMIN`

```sh
sui client upgrade packages/upshift_vault --upgrade-capability "${UPGRADE_CAP}" \
  --sender "${ADMIN}" --dry-run
sui client upgrade packages/upshift_vault --upgrade-capability "${UPGRADE_CAP}" \
  --sender "${ADMIN}" --serialize-unsigned-transaction > tx.b64
```

Sign and execute. The `packageId` of the `published` change is the new `CORE`; keep the previous one as `OLD_CORE`. `ORIGINAL` does not change.

## 2. Record the publication

In this network's entry of `packages/upshift_vault/Published.toml`, set `published-at` to the new `CORE`, add 1 to `version` and update `toolchain-version` if the CLI changed. Keep `original-id`. Then:

```sh
sui client verify-source packages/upshift_vault
```

Expect `Source verification succeeded!`, and commit the file.

## 3. Switch callers to the new `CORE`

Both versions run now. Switch every caller before step 4.

- Call targets change to the new `CORE`. Types and the events of existing types keep `ORIGINAL`.
- Types and events added by this upgrade carry the new `CORE`'s ID.

## 4. Retire earlier versions — any address, only if the marker was raised

```sh
sui client ptb --move-call "${CORE}::registry::retire_older_versions" "@${REGISTRY}"
```

It needs no role, so any funded address may send it; the MPC flow is not needed. Through the new package it raises the Registry's minimum to the new marker.

- Check `MinVersionRaised` with the previous and the new minimum. A repeated call emits nothing.
- `sui client object "${REGISTRY}" --json` shows the new `versioning.min_version`.
- The earlier version now aborts in `versioning`:

  ```sh
  sui client ptb --move-call "${OLD_CORE}::registry::assert_valid_version" "@${REGISTRY}" --dry-run
  ```

## If the upgrade itself is wrong

A package cannot be rolled back. Pause the affected vaults ([incident response](incident-response.md)), then publish a fixed version with this runbook. Retirement cannot stop the newest version; only a later upgrade replaces it.
