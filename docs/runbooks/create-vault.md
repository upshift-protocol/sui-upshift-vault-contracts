# Create a vault

Each vault has its own share currency, published from the [share template](../../packages/upshift_share_template/README.md). Three transactions from `CREATOR` create the vault, and one from `OWNER` accepts it and configures it. When `CREATOR` is also `OWNER`, steps 4 and 5 are [one transaction](#steps-4-and-5-in-one-transaction) for a Coin vault.

## Decide first

The last column of each table says what can change after creation. The Owner makes each change with the vault call named there ([settings and roles](settings.md)); only `accept_owner` comes from another address, the nominee.

**The kind.** It is fixed at creation.

| Kind | Holders                                                                                                                                                                                                       | Needs                                                                              |
| ---- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| Coin | Keep the shares as `Coin<SHARE>`. Anyone may deposit.                                                                                                                                                         | Nothing more.                                                                      |
| PAS  | Keep the shares in PAS accounts. Only addresses on the vault's list may deposit, receive, redeem and request, up to their allocations ([list](settings.md#list-an-address-and-its-deposit-allocation-owner)). | The PAS Namespace and Templates of the network ([variables](README.md#variables)). |

A PAS vault with an empty list blocks every user flow: `OWNER` lists addresses right after creation (step 5).

Before the first PAS vault on a network, register the package in the [Move Registry](https://docs.sui.io/sui-stack/mvr/move-registry) for that network under exactly `@upshiftfinance/vault`, the name the vault's transfer template uses. Until then, wallets cannot build share transfers. MVR follows later upgrades by itself.

**The currencies.**

| Item                              | Rule                                                                                                                                                                                     | After creation     |
| --------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ |
| Deposit asset `ASSET`             | Its `0x2::coin_registry::Currency<ASSET>` must exist. A currency made with the legacy coin API gets one through `0x2::coin_registry::migrate_legacy_metadata`, given its `CoinMetadata`. | Fixed.             |
| Share symbol `SYMBOL`             | Uppercase letters and digits, starting with a letter, such as `UPUSDC`. It also names the share's type on chain, `<package ID>::upusdc::UPUSDC`, and the vault's records.                | Fixed.             |
| Share decimals                    | The asset's decimals, at most 18.                                                                                                                                                        | Fixed.             |
| Share name, description, icon URL |                                                                                                                                                                                          | `update_metadata`. |

**The vault**, one variable per argument of `vault_params::new` and `fees::new_params`. Amounts are in asset base units.

| Variable                                           | Rule                                                                                                                                    | After creation                                                                                                                     |
| -------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| `OWNER`                                            | Not the vault's or the Registry's address. Nominated: `CREATOR` is the Owner until `OWNER` accepts within 24 hours (step 5).            | `nominate_owner`, then the nominee's `accept_owner` within 24 hours.                                                               |
| `OPERATOR`                                         | Granted OperatorRole.                                                                                                                   | `grant_operator`, `revoke_operator`.                                                                                               |
| `MIN_DEPOSIT`                                      |                                                                                                                                         | `set_min_deposit`.                                                                                                                 |
| `DEPOSIT_CAP`                                      | Across the vault.                                                                                                                       | `update_limits`.                                                                                                                   |
| `MAX_DEPOSIT_AMOUNT`                               | Per call. At least 1.                                                                                                                   | `update_limits`.                                                                                                                   |
| `MAX_WITHDRAWAL_AMOUNT`                            | Per call, gross. At least 1.                                                                                                            | `update_limits`. A pending request keeps the value of its creation if that is higher.                                              |
| `AUM_INCREASE_LIMIT_BPS`, `AUM_DECREASE_LIMIT_BPS` | Per report. At most 10,000.                                                                                                             | `set_aum_limits`.                                                                                                                  |
| `COOLDOWN_MS`                                      | At most 30 days. `0` means no wait.                                                                                                     | `set_cooldown`, for requests made afterwards.                                                                                      |
| `FULFILLMENT_WINDOW_MS`                            | At most 90 days. `0` means no expiry.                                                                                                   | `set_fulfillment_window`, for requests made afterwards.                                                                            |
| `TIMELOCK_DELAY_MS`                                | For management-fee changes. At most 30 days.                                                                                            | Fixed.                                                                                                                             |
| `MANAGEMENT_FEE_BPS`                               | Annual. At most 10,000.                                                                                                                 | `schedule_management_fee_change`, then `execute_management_fee_change` once `TIMELOCK_DELAY_MS` has passed, for 14 days from then. |
| `PERFORMANCE_FEE_RATE`                             | Millionths. At most 1,000,000.                                                                                                          | `update_performance_fee`, at once. Gains not yet charged use the new rate.                                                         |
| `INSTANT_REDEMPTION_FEE_BPS`                       | At most 10,000.                                                                                                                         | `update_instant_redemption_fee`, from the next redemption.                                                                         |
| `WATERMARK_WINDOW_MS`                              | At most 365 days. A little under the keeper's interval between charges: a charge sent sooner than the window after the last one aborts. | Fixed.                                                                                                                             |
| `FEE_RECIPIENT`                                    | Receives every fee to begin with.                                                                                                       | `update_fee_collectors`, `update_performance_fee_collectors`.                                                                      |
| `SUBACCOUNT`                                       | An address the Operators may send capital to.                                                                                           | `register_subaccount`, `deregister_subaccount`.                                                                                    |

The 24-hour cumulative AUM bounds start at +10% / −5%; `set_aum_cumulative_limits` changes them ([settings](settings.md#change-settings-owner)). Set the per-report and cumulative bounds near the largest real daily move of the vault's strategy: they cap what an Operator can take by trading against its own reports ([capital and AUM reports](../../packages/upshift_vault/README.md#capital-and-aum-reports)).

Creation accepts these values, but each one disables part of the vault or all of it. The setters accept the first four too:

- `MIN_DEPOSIT` above `MAX_DEPOSIT_AMOUNT` or `DEPOSIT_CAP`, or a `DEPOSIT_CAP` of 0: every deposit aborts.
- `INSTANT_REDEMPTION_FEE_BPS` at 10,000: every instant redemption pays nothing and aborts.
- `FULFILLMENT_WINDOW_MS` from 1 ms up to one day: a request that names a finalizer expires before anyone else may finalize it.
- `AUM_INCREASE_LIMIT_BPS` or `AUM_DECREASE_LIMIT_BPS` at 0: no report may move deployed AUM in that direction.
- No fee collector (creation only; a replacement list cannot be empty): `fees::new_params` takes an empty list, and `collect_fees` then aborts until the Owner sets one. Step 4 always names `FEE_RECIPIENT`.
- `ASSET` the same type as `SHARE` (creation only): the vault cannot be used, and the share type and its capabilities are spent.

## Before you start

- [ ] `CREATOR` and `OWNER` hold SUI for gas. Their keys are in the client's keystore, or their wallets can sign ([signing](README.md#signing)).
- [ ] The core package is [published](initial-publish.md) on this network.

At the repository root, set up the shell. Run this block again to resume in a later shell.

```sh
source docs/runbooks/functions.sh
check_sui                         # the Sui CLI is the version CI runs
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
SYMBOL=UPUSDC                     # the share symbol: uppercase letters and digits
SHARE_MODULE=$(printf '%s' "${SYMBOL}" | tr '[:upper:]' '[:lower:]')
VAULT_RECORDS="deployments/${NETWORK}/vaults/${SYMBOL}"
SHARE_DIR="packages/${SHARE_MODULE}"
load_ids "${SYMBOL}"              # sets and prints the IDs of the core and of the vault records
CREATOR=0x...
OWNER=0x...
OPERATOR=0x...
ASSET=0x...::usdc::USDC           # the coin type of the deposit asset
ASSET_CURRENCY=0x...              # its 0x2::coin_registry::Currency<ASSET>, from an explorer
PAS_NAMESPACE=0x...               # a PAS vault only: the network's PAS Namespace
PAS_TEMPLATES=0x...               # and its Templates (both in the README's variables)
```

Then the values decided above. These are examples:

```sh
MIN_DEPOSIT=1000
DEPOSIT_CAP=100000000000
MAX_DEPOSIT_AMOUNT=10000000000
MAX_WITHDRAWAL_AMOUNT=10000000000
AUM_INCREASE_LIMIT_BPS=1000
AUM_DECREASE_LIMIT_BPS=500
COOLDOWN_MS=0
FULFILLMENT_WINDOW_MS=604800000
TIMELOCK_DELAY_MS=86400000
MANAGEMENT_FEE_BPS=100
PERFORMANCE_FEE_RATE=0
INSTANT_REDEMPTION_FEE_BPS=50
WATERMARK_WINDOW_MS=86400000
FEE_RECIPIENT=0x...
SUBACCOUNT=0x...
```

## 1. Prepare the share package

The vault's records go in `VAULT_RECORDS`. If the symbol already has records on this network, `mkdir` fails.

```sh
mkdir -p "deployments/${NETWORK}/vaults"
mkdir "${VAULT_RECORDS}"
```

The share package is `SHARE_DIR`, one source for every network, like the core package. On the first network, the block copies the template's manifest and source and gives them the share's names: the template's package and module `upshift_share::share` and its type `SHARE` are placeholders. It also sets the [constants](../../packages/upshift_share_template/README.md#configure-a-template) that stay fixed once published: `SYMBOL`, and `DECIMALS` read from the asset's Currency once `asset_decimals` has checked that `ASSET_CURRENCY` is the Currency of `ASSET`. It makes the package in `${SHARE_DIR}.new` and moves it to `SHARE_DIR` only when every command succeeded, so that a rerun after a failure starts again. On a later network the package is there already: the block stops at its first command and changes nothing. Go on to the build.

```sh
[ ! -e "${SHARE_DIR}" ] \
  && DECIMALS=$(asset_decimals "${ASSET_CURRENCY}" "${ASSET}") \
  && rm -rf "${SHARE_DIR}.new" \
  && mkdir -p "${SHARE_DIR}.new/sources" \
  && cp packages/upshift_share_template/Move.toml packages/upshift_share_template/Move.lock "${SHARE_DIR}.new" \
  && cp packages/upshift_share_template/sources/share.move "${SHARE_DIR}.new/sources/${SHARE_MODULE}.move" \
  && perl -pi -e "s/\bupshift_share\b/${SHARE_MODULE}/" "${SHARE_DIR}.new/Move.toml" "${SHARE_DIR}.new/Move.lock" \
  && perl -pi -e "s/\bupshift_share::share\b/${SHARE_MODULE}::${SHARE_MODULE}/; s/\bSHARE\b/${SYMBOL}/g;" \
    -e "s/^const DECIMALS: u8 = \d+;/const DECIMALS: u8 = ${DECIMALS};/;" \
    -e "s/^const SYMBOL: vector<u8> = b\"\w+\";/const SYMBOL: vector<u8> = b\"${SYMBOL}\";/;" \
    "${SHARE_DIR}.new/sources/${SHARE_MODULE}.move" \
  && mv "${SHARE_DIR}.new" "${SHARE_DIR}"
```

Then set `NAME`, `DESCRIPTION` and `URL` at the top of `${SHARE_DIR}/sources/${SHARE_MODULE}.move`; the Owner can change these later. Check the constants and build:

```sh
grep '^const' "${SHARE_DIR}/sources/${SHARE_MODULE}.move"
grep -qx "const DECIMALS: u8 = $(asset_decimals "${ASSET_CURRENCY}" "${ASSET}");" "${SHARE_DIR}/sources/${SHARE_MODULE}.move" \
  && sui move --warnings-are-errors build --path "${SHARE_DIR}" --build-env "${NETWORK}"
```

The build runs only when `DECIMALS` is this network's asset's: a vault needs the same decimals for its share and asset, and a later network publishes the source the first one set. If they differ, the symbol cannot serve this network's asset; choose another.

## 2. Publish it immutable (`CREATOR`)

Destroying the UpgradeCap in the publishing transaction leaves no key that could change the share's module. The block checks `DECIMALS` as the build did, and stops there when it is not this network's asset's, so that it builds, signs and publishes nothing.

```sh
RECORD="${VAULT_RECORDS}/publish-share.json"
grep -qx "const DECIMALS: u8 = $(asset_decimals "${ASSET_CURRENCY}" "${ASSET}");" "${SHARE_DIR}/sources/${SHARE_MODULE}.move" \
  && build_tx CREATOR ptb \
    --publish "${SHARE_DIR}" --assign upgrade_cap \
    --move-call 0x2::package::make_immutable upgrade_cap \
  && SIGNATURE=$(sign_tx CREATOR) \
  && execute_and_record "${RECORD}" "${SIGNATURE}" \
  && record_publication "${SHARE_DIR}" "${RECORD}" \
  && sui client verify-source "${SHARE_DIR}"
load_ids "${SYMBOL}"
```

- `load_ids` prints `SHARE_PACKAGE` and `CREATOR_CAP`, which `CREATOR` owns. Expect `Source verification succeeded!`.
- No UpgradeCap is created, so `Published.toml` has no `upgrade-capability`.

This does not freeze the share's metadata. It lives in the `Currency<SHARE>` object, and a change needs the `MetadataCap`, which the vault holds from step 4 on:

| Field                       | After the publish                                                                                           |
| --------------------------- | ----------------------------------------------------------------------------------------------------------- |
| Name, description, icon URL | The Owner changes them with `vault::update_metadata`.                                                       |
| Symbol, decimals            | Fixed. The CoinRegistry has no call that changes them, whatever happens to the package.                     |
| Regulated (deny list)       | Never. A currency becomes regulated only while it is created, and vault creation rejects a regulated share. |

Of the CoinRegistry calls, only `new_currency` must come from the share's own module, and step 3 makes it once. An immutable package loses nothing else.

## 3. Create the currency (`CREATOR`)

A separate transaction from step 2: the package's `init` transfers the ShareCreatorCap to the publisher, so later commands of step 2 cannot use it.

```sh
RECORD="${VAULT_RECORDS}/create-share.json"
build_tx CREATOR ptb \
  --move-call "${SHARE_PACKAGE}::${SHARE_MODULE}::create_share" "@${CREATOR_CAP}" @0xc --assign caps \
  --transfer-objects "[caps.0, caps.1]" "@${CREATOR}"
SIGNATURE=$(sign_tx CREATOR)
execute_and_record "${RECORD}" "${SIGNATURE}"
load_ids "${SYMBOL}"
```

`load_ids` prints `TREASURY_CAP`, `METADATA_CAP`, `SHARE_CURRENCY` and `SHARE`, the share's type. Mint no share before step 4: creation aborts while any share is in circulation. For a Coin vault, also create no PAS policy for the share with `TREASURY_CAP`: creation does not check for one, a policy cannot be removed, and its PolicyCap's holder could block or claw back any of these shares later put into a PAS account.

## 4. Create the vault (`CREATOR`)

A separate transaction from step 3: the currency that step 3 shares cannot be used by later commands of the same transaction. If `CREATOR` is also `OWNER`, use [steps 4 and 5 in one transaction](#steps-4-and-5-in-one-transaction) instead, for a Coin vault.

**A Coin vault:**

```sh
RECORD="${VAULT_RECORDS}/create-vault.json"
build_tx CREATOR ptb \
  --move-call "${CORE}::fees::collector" "@${FEE_RECIPIENT}" 1000000 --assign collector \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign fee_collectors \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign performance_recipients \
  --move-call "${CORE}::fees::new_params" \
    "${MANAGEMENT_FEE_BPS}" "${PERFORMANCE_FEE_RATE}" "${INSTANT_REDEMPTION_FEE_BPS}" \
    "${WATERMARK_WINDOW_MS}" fee_collectors performance_recipients \
  --assign fee_params \
  --move-call "${CORE}::vault_params::new" \
    "@${OWNER}" "vector[@${OPERATOR}]" \
    "${MIN_DEPOSIT}" "${DEPOSIT_CAP}" "${MAX_DEPOSIT_AMOUNT}" "${MAX_WITHDRAWAL_AMOUNT}" \
    "${AUM_INCREASE_LIMIT_BPS}" "${AUM_DECREASE_LIMIT_BPS}" \
    "${COOLDOWN_MS}" "${FULFILLMENT_WINDOW_MS}" "${TIMELOCK_DELAY_MS}" fee_params \
  --assign params \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::VaultCreatorRole>" "@${REGISTRY}" \
  --assign creator_auth \
  --move-call "${CORE}::coin_entry::create_vault_and_share<${ASSET},${SHARE}>" \
    "@${REGISTRY}" "@${TREASURY_CAP}" "@${METADATA_CAP}" "@${ASSET_CURRENCY}" "@${SHARE_CURRENCY}" \
    creator_auth params @0x6
SIGNATURE=$(sign_tx CREATOR)
execute_and_record "${RECORD}" "${SIGNATURE}"
load_ids "${SYMBOL}"
```

Check `VaultCreated`, whose `owner` is `CREATOR`, `OwnerNominated` for `OWNER` with its `expires_at_ms`, and `RoleGranted` with OperatorRole for `OPERATOR`. `load_ids` prints `VAULT`.

`CREATOR` stays the Owner until `OWNER` accepts in step 5, so a mistyped `OWNER` never controls the vault. If `OWNER` does not accept within 24 hours, `CREATOR` nominates again with [`nominate_owner`](settings.md).

**A PAS vault** takes the same arguments, plus the PAS Namespace and Templates. It creates and shares the vault and its PAS Policy, and registers the template that routes share transfers to the vault. It takes steps 4 and 5 separately even when `CREATOR` is also `OWNER`.

```sh
RECORD="${VAULT_RECORDS}/create-vault.json"
build_tx CREATOR ptb \
  --move-call "${CORE}::fees::collector" "@${FEE_RECIPIENT}" 1000000 --assign collector \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign fee_collectors \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign performance_recipients \
  --move-call "${CORE}::fees::new_params" \
    "${MANAGEMENT_FEE_BPS}" "${PERFORMANCE_FEE_RATE}" "${INSTANT_REDEMPTION_FEE_BPS}" \
    "${WATERMARK_WINDOW_MS}" fee_collectors performance_recipients \
  --assign fee_params \
  --move-call "${CORE}::vault_params::new" \
    "@${OWNER}" "vector[@${OPERATOR}]" \
    "${MIN_DEPOSIT}" "${DEPOSIT_CAP}" "${MAX_DEPOSIT_AMOUNT}" "${MAX_WITHDRAWAL_AMOUNT}" \
    "${AUM_INCREASE_LIMIT_BPS}" "${AUM_DECREASE_LIMIT_BPS}" \
    "${COOLDOWN_MS}" "${FULFILLMENT_WINDOW_MS}" "${TIMELOCK_DELAY_MS}" fee_params \
  --assign params \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::VaultCreatorRole>" "@${REGISTRY}" \
  --assign creator_auth \
  --move-call "${CORE}::pas_entry::create_vault_and_share<${ASSET},${SHARE}>" \
    "@${REGISTRY}" "@${PAS_NAMESPACE}" "@${PAS_TEMPLATES}" \
    "@${TREASURY_CAP}" "@${METADATA_CAP}" "@${ASSET_CURRENCY}" "@${SHARE_CURRENCY}" \
    creator_auth params @0x6
SIGNATURE=$(sign_tx CREATOR)
execute_and_record "${RECORD}" "${SIGNATURE}"
load_ids "${SYMBOL}"
```

Check `PasVaultCreated`, which names the Policy, besides the events above. The Policy's ID is `policy_id`; `OWNER` needs it to [seize shares](incident-response.md#6-seize-shares-owner).

## 5. Accept and configure the vault (`OWNER`)

One transaction, within 24 hours of step 4: `accept_owner` first when `OWNER` is not `CREATOR`, then the calls this vault needs. When `CREATOR` is also `OWNER`, it holds the vault already and there is no nomination to accept. For example, a subaccount and the withdrawal queue, as [steps 4 and 5 in one transaction](#steps-4-and-5-in-one-transaction) set them up:

```sh
RECORD="${VAULT_RECORDS}/configure.json"
ACCEPT=()
[ "${OWNER}" = "${CREATOR}" ] || ACCEPT=(--move-call \
  "${CORE}::vault::accept_owner<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6)
build_tx OWNER ptb "${ACCEPT[@]}" \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::register_subaccount<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${SUBACCOUNT}" \
  --move-call "${CORE}::vault::attach_withdrawal_queue<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth
SIGNATURE=$(sign_tx OWNER)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

Check `OwnerAccepted` from `CREATOR` to `OWNER` when they differ, `SubaccountRegistered` and `QueueAttached`. Other calls that may belong here are in [settings and roles](settings.md#change-settings-owner).

For a PAS vault, `OWNER` also [lists the addresses](settings.md#list-an-address-and-its-deposit-allocation-owner) that may use it, in this transaction or right after it.

## Steps 4 and 5 in one transaction

When `CREATOR` is also `OWNER`, no acceptance is needed: an Owner that is the creator holds the vault at once. `coin_entry::create_vault` returns the vault without sharing it; the Owner's calls take it as `vault` in place of `"@${VAULT}"`, and `coin_entry::share_vault` shares it at the end. The vault's owner is `CREATOR`, or `vault::auth` aborts.

```sh
RECORD="${VAULT_RECORDS}/create-vault.json"
build_tx CREATOR ptb \
  --move-call "${CORE}::fees::collector" "@${FEE_RECIPIENT}" 1000000 --assign collector \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign fee_collectors \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign performance_recipients \
  --move-call "${CORE}::fees::new_params" \
    "${MANAGEMENT_FEE_BPS}" "${PERFORMANCE_FEE_RATE}" "${INSTANT_REDEMPTION_FEE_BPS}" \
    "${WATERMARK_WINDOW_MS}" fee_collectors performance_recipients \
  --assign fee_params \
  --move-call "${CORE}::vault_params::new" \
    "@${CREATOR}" "vector[@${OPERATOR}]" \
    "${MIN_DEPOSIT}" "${DEPOSIT_CAP}" "${MAX_DEPOSIT_AMOUNT}" "${MAX_WITHDRAWAL_AMOUNT}" \
    "${AUM_INCREASE_LIMIT_BPS}" "${AUM_DECREASE_LIMIT_BPS}" \
    "${COOLDOWN_MS}" "${FULFILLMENT_WINDOW_MS}" "${TIMELOCK_DELAY_MS}" fee_params \
  --assign params \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::VaultCreatorRole>" "@${REGISTRY}" \
  --assign creator_auth \
  --move-call "${CORE}::coin_entry::create_vault<${ASSET},${SHARE}>" \
    "@${REGISTRY}" "@${TREASURY_CAP}" "@${METADATA_CAP}" "@${ASSET_CURRENCY}" "@${SHARE_CURRENCY}" \
    creator_auth params @0x6 \
  --assign vault \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    vault "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::register_subaccount<${ASSET},${SHARE}>" \
    vault "@${REGISTRY}" owner_auth "@${SUBACCOUNT}" \
  --move-call "${CORE}::vault::attach_withdrawal_queue<${ASSET},${SHARE}>" \
    vault "@${REGISTRY}" owner_auth \
  --move-call "${CORE}::coin_entry::share_vault<${ASSET},${SHARE}>" vault "@${REGISTRY}"
SIGNATURE=$(sign_tx CREATOR)
execute_and_record "${RECORD}" "${SIGNATURE}"
load_ids "${SYMBOL}"
```

- Keep `share_vault` last. Without it `build_tx` reports `UnusedValueWithoutDrop`: a vault cannot be dropped, so it cannot be left unshared.
- Check the events of steps 4 and 5. `load_ids` prints `VAULT`.

Steps 2, 3 and 4 stay separate whoever signs them; the reasons are at steps 3 and 4.

## 6. Check

```sh
settings "${VAULT}"
roles "${VAULT}"
```

Compare them with what was decided: `paused` is `false`, and `roles` lists `OWNER` and `OPERATOR`.

For a PAS vault, check the list instead of the dry run below, which is for a Coin vault: a holder deposits with `pas_entry::deposit` into a PAS account, and only when listed.

A dry run of a deposit tries the holders' path without depositing:

```sh
HOLDER=0x...                      # any address with SUI for gas
CAPITAL=0x...                     # an asset Coin that HOLDER owns, of at least MIN_DEPOSIT
sui client ptb \
  --split-coins "@${CAPITAL}" "[${MIN_DEPOSIT}]" \
  --assign payment \
  --move-call "${CORE}::coin_entry::deposit<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" payment \
  --assign shares \
  --transfer-objects "[shares]" "@${HOLDER}" \
  --sender "@${HOLDER}" --dry-run
```

Expect `execution status: success`. Format `${SHARE_DIR}` as the [repository README](../../README.md#formatting) says, since CI checks it, then commit `${VAULT_RECORDS}` and `${SHARE_DIR}`.
