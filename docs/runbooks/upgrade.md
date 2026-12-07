# Upgrade the core package

An upgrade publishes a new version of the core package. Earlier versions keep running until they are retired. How the marker and retirement work: [Upgrade in the core README](../../packages/upshift_vault/README.md#upgrade).

No upgrade is planned. The first mainnet publish ([initial publish](initial-publish.md)) is the initial release, PAS vaults included. This runbook applies from the first change after it.

## Review and publish the plan

The new version is accepted as soon as step 1 runs: calls through it pass the version gate. Finish this before step 1.

- [ ] **Review.** A new audit, or a documented internal review, covers the diff from the published version, and is attached to the upgrade commit: the report in [`audits/`](../../audits), or a review file linked from the commit message.
- [ ] **AI review.** A current frontier-class AI model has reviewed the same diff for security issues. Its findings, each with a resolution or the reason for dismissing it, are archived next to the change, in `audits/internal/<date>/`. It adds to the review above; it does not replace it.
- [ ] **Upgrade plan.** The plan is published where holders and integrators can read it: the target commit, the scope, the risk assessment, and whether the marker is raised. Use the template below, committed as `docs/upgrades/v<version>.md`.

```markdown
# Upgrade to version <version>

- Target commit: <hash>
- Scope: <modules and functions changed, added or deprecated>
- Breaking marker raised: <yes or no, and why>
- Risk assessment: <what could go wrong, who is affected, how it was tested on Testnet>
- Review: <audit report or internal review, linked>
- AI review: <link to audits/internal/<date>/>
- Callers to switch: <front ends, keepers, indexers, integrators>
- Planned date: <date>
```

## Decide first

- **Raise the marker or not.** Raise `versioning::breaking_version!()` when earlier versions must stop: a security fix, a change to accounting rules, or a release that earlier code cannot handle. Without a raised marker, earlier versions keep running.
- **Compatibility.** No module, public function or struct may be removed, and no public signature or struct layout may change. Modules, functions, types, dependencies and dynamic fields on existing objects may be added. The CLI rejects an incompatible upgrade before anything is signed.
- **Who switches to the new package ID.** Front ends, keepers, indexers and integrators. With a raised marker, anything still calling an earlier version stops at step 5. Step 5 needs no role, so another address may run it as soon as step 1 has executed: have every caller ready to switch then, the Pauser's automation included.
- **MVR.** PAS vaults' transfer templates name the package as `@upshiftfinance/vault` in the Move Registry, which follows upgrades by itself. On a network that has PAS vaults, retire only once MVR returns the new `CORE` (step 5).

## Before you start

- [ ] The release commit is checked out. `packages/upshift_vault/Published.toml` has this network's current entry.
- [ ] `node scripts/test_runbooks.mjs` passes. For a release that changes state handling, the same upgrade has run on Testnet over a vault with deposits and pending requests.
- [ ] `ADMIN` holds SUI for gas. Its key is in the client's keystore, or its wallet can sign ([signing](README.md#signing)).

At the repository root, set up the shell, then build and test the package and check the UpgradeCap:

```sh
source docs/runbooks/functions.sh
check_sui                         # the Sui CLI is the version CI runs
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
load_ids                          # sets and prints the IDs of the core
ADMIN=0x...                       # holds the UpgradeCap
sui move --warnings-are-errors build --path packages/upshift_vault --build-env "${NETWORK}"
sui move --warnings-are-errors test --path packages/upshift_vault --build-env "${NETWORK}"
sui client object "${UPGRADE_CAP}" --json | jq '{owner, policy: .content.policy, version: .content.version}'
```

The UpgradeCap's owner is `ADMIN` and its `policy` `0`. `Published.toml`'s entry has `published-at` = `CORE` and the UpgradeCap's `version`.

## 1. Upgrade (`ADMIN`)

```sh
RECORD=$(upgrade_record) \
  && build_tx ADMIN upgrade packages/upshift_vault --upgrade-capability "${UPGRADE_CAP}" \
  && SIGNATURE=$(sign_tx ADMIN) \
  && execute_and_record "${RECORD}" "${SIGNATURE}"
load_ids
```

`upgrade_record` names the record after the next version. It refuses while `Published.toml` lacks the last upgrade, and the block stops there, so that a rerun of this block before step 2 builds and signs no second upgrade. `load_ids` prints the new `CORE`; `ORIGINAL` does not change.

## 2. Record the publication

```sh
VERSION=$(sui client object "${UPGRADE_CAP}" --json | jq -er '.content.version')
record_publication packages/upshift_vault "deployments/${NETWORK}/core/upgrade-${VERSION}.json"
sui client verify-source packages/upshift_vault
```

This network's entry gets the new `CORE` as `published-at` and `VERSION` as `version`; `original-id` and `upgrade-capability` stay. Expect `Source verification succeeded!`.

## 3. Tag the release

CI's `scripts/test_upgrade.mjs` checks that the code can upgrade from each network's latest release tag. Tag the commit that was published: it is still checked out, as the records are not committed yet.

```sh
git tag -m "$(release_tag)" "$(release_tag)"
git push origin "$(release_tag)"
```

`release_tag` prints `release/<network>/v<version>`. Then commit `packages/upshift_vault/Published.toml` and the record in `deployments/<network>/core`, so that the new `CORE` reaches every checkout before step 5.

On a network where the package is in the Move Registry, `ADMIN` then records the source of the new version there. The registry must name the commit that records the publication, not the release tag: the tag is the commit before it and lacks this network's entry in `Published.toml`, without which a package that depends on `@upshiftfinance/vault` by its registry name does not build. Run this block with that commit checked out, once it is on `main`. `PACKAGE_INFO` is the PackageInfo object that `deployments/<network>/core/package-info.json` created, and `MVR_METADATA` is the current ID of the registry's `@mvr/metadata` package on this network.

```sh
VERSION=$(sui client object "${UPGRADE_CAP}" --json | jq -er '.content.version')
SOURCE=$(git rev-parse HEAD)
build_tx ADMIN ptb \
  --move-call "${MVR_METADATA}::git::new" \
    '"https://github.com/upshift-protocol/sui-upshift-vault-contracts"' '"packages/upshift_vault"' "\"${SOURCE}\"" \
  --assign git \
  --move-call "${MVR_METADATA}::package_info::set_git_versioning" "@${PACKAGE_INFO}" "${VERSION}" git \
  && SIGNATURE=$(sign_tx ADMIN) \
  && execute_and_record "deployments/${NETWORK}/core/mvr-git-info-${VERSION}.json" "${SIGNATURE}"
```

Check that `git_info` in `curl -s "https://${NETWORK}.mvr.mystenlabs.com/v1/names/@upshiftfinance/vault"` names the commit. Commit the record. A version's source cannot be set twice: to correct one, put `--move-call "${MVR_METADATA}::package_info::unset_git_versioning" "@${PACKAGE_INFO}" "${VERSION}"` first.

## 4. Switch callers to the new `CORE`

Both versions run now. Switch every caller before step 5, and at once if the marker was raised.

- Call targets change to the new `CORE`. Types and the events of existing types keep `ORIGINAL`.
- Types and events added by this upgrade carry the new `CORE`'s ID.

## 5. Retire earlier versions (any address), only if the marker was raised

This block may run in a later shell than step 1, so it reads `VERSION` and `OLD_CORE` from the UpgradeCap and the records. It needs no role: the client's active address sends it, and any other address may send it first.

On a network that has PAS vaults, first check that MVR returns the new `CORE`, and wait until it does: `curl -s "https://${NETWORK}.mvr.mystenlabs.com/v1/resolution/@upshiftfinance/vault"`. Retiring earlier than that stops share transfers from wallets until MVR catches up, also when another address retires.

```sh
VERSION=$(sui client object "${UPGRADE_CAP}" --json | jq -e '.content.version | tonumber')
if [ "${VERSION}" = 2 ]; then PREVIOUS=publish; else PREVIOUS="upgrade-$((VERSION - 1))"; fi
OLD_CORE=$(published "deployments/${NETWORK}/core/${PREVIOUS}.json")
run_and_record "deployments/${NETWORK}/core/upgrade-${VERSION}-retire.json" \
  sui client ptb --move-call "${CORE}::registry::retire_older_versions" "@${REGISTRY}" --json
sui client ptb --move-call "${OLD_CORE}::registry::assert_valid_version" "@${REGISTRY}" --dry-run
```

- Through the new package it raises the Registry's minimum to the new marker. Check `MinVersionRaised` with the previous and the new minimum; a repeated call emits nothing. Commit the record.
- The last command shows that the earlier version now aborts in `versioning`.

## If the upgrade itself is wrong

A package cannot be rolled back. Pause the affected vaults ([incident response](incident-response.md)), then publish a fixed version with this runbook. Retirement cannot stop the newest version; only a later upgrade replaces it.
