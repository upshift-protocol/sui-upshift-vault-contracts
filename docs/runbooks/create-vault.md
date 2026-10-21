# Create a vault

Each vault has its own share currency, published from the [share template](../../packages/upshift_share_template/README.md). Three transactions from `CREATOR` create the vault, and one from `OWNER` configures it. When `CREATOR` is also `OWNER`, steps 4 and 5 are [one transaction](#steps-4-and-5-in-one-transaction). Variables and signing: [Runbooks](README.md).

## Decide first

The last column of each table says what can change after creation. The Owner makes each change with the vault call named there; only `accept_owner` comes from another address, the nominee.

**The currencies.**

| Item                              | Rule                                                                                                                                                                                     | After creation                                                      |
| --------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| Deposit asset `ASSET`             | Its `0x2::coin_registry::Currency<ASSET>` must exist. A currency made with the legacy coin API gets one through `0x2::coin_registry::migrate_legacy_metadata`, given its `CoinMetadata`. | Fixed.                                                              |
| Share decimals                    | The asset's decimals, at most 18.                                                                                                                                                        | Fixed.                                                              |
| Share symbol                      |                                                                                                                                                                                          | Fixed.                                                              |
| Share name, description, icon URL |                                                                                                                                                                                          | `update_metadata` ([step 2](#2-publish-it-immutable--mpc-creator)). |

**`vault_params::new`**, in argument order. Amounts are in asset base units.

| #   | Argument                 | Rule                                                | After creation                                                       |
| --- | ------------------------ | --------------------------------------------------- | -------------------------------------------------------------------- |
| 1   | `owner`                  | `OWNER`. Not the vault's or the Registry's address. | `nominate_owner`, then the nominee's `accept_owner` within 24 hours. |
| 2   | `operators`              | Addresses granted OperatorRole. May be empty.       | `grant_operator`, `revoke_operator`.                                 |
| 3   | `min_deposit`            |                                                     | `set_min_deposit`.                                                   |
| 4   | `deposit_cap`            | Across the vault.                                   | `update_limits`.                                                     |
| 5   | `max_deposit_amount`     | Per call. At least 1.                               | `update_limits`.                                                     |
| 6   | `max_withdrawal_amount`  | Per call, gross. At least 1.                        | `update_limits`. Pending requests use the new value.                 |
| 7   | `aum_increase_limit_bps` | Per report. At most 10,000.                         | `set_aum_limits`.                                                    |
| 8   | `aum_decrease_limit_bps` | Per report. At most 10,000.                         | `set_aum_limits`.                                                    |
| 9   | `cooldown_ms`            | At most 30 days. `0` means no wait.                 | `set_cooldown`, for requests made afterwards.                        |
| 10  | `fulfillment_window_ms`  | At most 90 days. `0` means no expiry.               | `set_fulfillment_window`, for requests made afterwards.              |
| 11  | `timelock_delay_ms`      | For management-fee changes. At most 30 days.        | Fixed.                                                               |
| 12  | `fees`                   | From `fees::new_params`, below.                     | By field, below.                                                     |

**`fees::new_params`**, in argument order.

| #   | Argument                     | Rule                                                                                                 | After creation                                                                                                                                                |
| --- | ---------------------------- | ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | `management_fee_bps`         | Annual. At most 10,000.                                                                              | `schedule_management_fee_change`, then `execute_management_fee_change` after `timelock_delay_ms` and within 14 days. `cancel_management_fee_change` drops it. |
| 2   | `performance_fee_rate`       | Millionths. At most 1,000,000. Above zero needs a recipient.                                         | `update_performance_fee`, at once. Gains not yet charged use the new rate.                                                                                    |
| 3   | `instant_redemption_fee_bps` | At most 10,000.                                                                                      | `update_instant_redemption_fee`, from the next redemption.                                                                                                    |
| 4   | `watermark_window_ms`        | At most 365 days.                                                                                    | Fixed.                                                                                                                                                        |
| 5   | `fee_collectors`             | `fees::collector(address, share)`, shares in millionths totalling 1,000,000. May be empty until set. | `update_fee_collectors`. The new list cannot be empty.                                                                                                        |
| 6   | `performance_fee_recipients` | The same form.                                                                                       | `update_performance_fee_collectors`. The new list cannot be empty.                                                                                            |

The 24-hour cumulative AUM bounds start at +10% / −5%. The Owner changes them in step 5.

## 1. Prepare the share package

The vault's [records](README.md#records) and share package go here. A new session that resumes this vault sets only these two lines.

```sh
VAULT_RECORDS="deployments/${NETWORK}/vaults/${SYMBOL}"
SHARE_DIR="${VAULT_RECORDS}/share"
```

Copy the template. If the symbol already has a directory on this network, `mkdir` fails and nothing is copied.

```sh
mkdir -p "deployments/${NETWORK}/vaults"
mkdir "${VAULT_RECORDS}" && cp -R packages/upshift_share_template "${SHARE_DIR}"
```

Set the constants in `${SHARE_DIR}/sources/share.move` (`DECIMALS`, `SYMBOL`, `NAME`, `DESCRIPTION`, `URL`). The template's tests check its own values, so do not run them on the copy. Build it:

```sh
sui move --warnings-are-errors build --path "${SHARE_DIR}" --build-env "$NETWORK"
```

## 2. Publish it immutable — MPC `CREATOR`

```sh
sui client ptb \
  --publish "${SHARE_DIR}" --assign upgrade_cap \
  --move-call 0x2::package::make_immutable upgrade_cap \
  --sender "@${CREATOR}" --serialize-unsigned-transaction > tx.b64
```

A share package never needs an upgrade. Destroying its UpgradeCap in the publishing transaction leaves no key that could change the share's module.

This does not freeze the share's metadata. It lives in the `Currency<SHARE>` object, and a change needs the `MetadataCap`, which the vault holds from step 4 on:

| Field                       | After the publish                                                                                           |
| --------------------------- | ----------------------------------------------------------------------------------------------------------- |
| Name, description, icon URL | The Owner changes them with `vault::update_metadata`.                                                       |
| Symbol, decimals            | Fixed. The CoinRegistry has no call that changes them, whatever happens to the package.                     |
| Regulated (deny list)       | Never. A currency becomes regulated only while it is created, and vault creation rejects a regulated share. |

Of the CoinRegistry calls, only `new_currency` must come from the share's own module, and step 3 makes it once. An immutable package loses nothing else.

Sign and execute with `RECORD="${VAULT_RECORDS}/publish-share.json"`, then read the IDs and record the publication as in [initial publish, step 2](initial-publish.md#2-record-the-publication):

```sh
SHARE_PACKAGE=$(published "${RECORD}")
SHARE="${SHARE_PACKAGE}::share::SHARE"
CREATOR_CAP=$(created ::share::ShareCreatorCap "${RECORD}")
record_publication "${SHARE_DIR}" "${RECORD}"
sui client verify-source "${SHARE_DIR}"
```

`CREATOR_CAP` is owned by `CREATOR`. No UpgradeCap is created, so `Published.toml` has no `upgrade-capability`. Expect `Source verification succeeded!`.

## 3. Create the currency — MPC `CREATOR`

A separate transaction from step 2: the package's `init` transfers the ShareCreatorCap to the publisher, so later commands of step 2 cannot use it.

```sh
sui client ptb \
  --move-call "${SHARE_PACKAGE}::share::create_share" "@${CREATOR_CAP}" @0xc --assign caps \
  --transfer-objects "[caps.0, caps.1]" "@${CREATOR}" \
  --sender "@${CREATOR}" --serialize-unsigned-transaction > tx.b64
```

Sign and execute with `RECORD="${VAULT_RECORDS}/create-share.json"`, then:

```sh
TREASURY_CAP=$(created ::coin::TreasuryCap "${RECORD}")
METADATA_CAP=$(created ::coin_registry::MetadataCap "${RECORD}")
SHARE_CURRENCY=$(created ::coin_registry::Currency "${RECORD}")
```

Look up `ASSET_CURRENCY`, the object ID of `0x2::coin_registry::Currency<ASSET>`, in an explorer.

Mint no share before step 4: creation aborts while any share is in circulation.

## 4. Create the vault — MPC `CREATOR`

A separate transaction from step 3: the currency that step 3 shares cannot be used by later commands of the same transaction. If `CREATOR` is also `OWNER`, use [steps 4 and 5 in one transaction](#steps-4-and-5-in-one-transaction) instead. Replace the example values with the ones decided above.

```sh
sui client ptb \
  --move-call "${CORE}::fees::collector" "@${FEE_RECIPIENT}" 1000000 --assign collector \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign fee_collectors \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[]" --assign performance_recipients \
  --move-call "${CORE}::fees::new_params" \
    100 0 50 86400000 fee_collectors performance_recipients \
  --assign fee_params \
  --move-call "${CORE}::vault_params::new" \
    "@${OWNER}" "vector[@${OPERATOR}]" \
    1000 "${DEPOSIT_CAP}" "${MAX_DEPOSIT}" "${MAX_WITHDRAWAL}" 1000 500 \
    0 604800000 86400000 fee_params \
  --assign params \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::VaultCreatorRole>" "@${REGISTRY}" \
  --assign creator_auth \
  --move-call "${CORE}::coin_entry::create_vault_and_share<${ASSET},${SHARE}>" \
    "@${REGISTRY}" "@${TREASURY_CAP}" "@${METADATA_CAP}" "@${ASSET_CURRENCY}" "@${SHARE_CURRENCY}" \
    creator_auth params @0x6 \
  --sender "@${CREATOR}" --serialize-unsigned-transaction > tx.b64
```

Sign and execute with `RECORD="${VAULT_RECORDS}/create-vault.json"`, then set `VAULT=$(emitted ::events::VaultCreated vault_id "${RECORD}")`. Check the events:

- `VaultCreated`: `owner` is `OWNER`.
- `RoleGranted`: OperatorRole for each operator.

## 5. Configure the vault — MPC `OWNER`

One transaction with the calls this vault needs. For example, a subaccount, the cumulative AUM bounds and the limits:

```sh
sui client ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::register_subaccount<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${SUBACCOUNT}" \
  --move-call "${CORE}::vault::set_aum_cumulative_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 1000 500 \
  --move-call "${CORE}::vault::update_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "${DEPOSIT_CAP}" "${MAX_DEPOSIT}" "${MAX_WITHDRAWAL}" \
  --sender "@${OWNER}" --serialize-unsigned-transaction > tx.b64
```

Sign and execute with `RECORD="${VAULT_RECORDS}/configure.json"`.

Other calls that often belong here take the same first three arguments: `attach_withdrawal_queue`, `update_fee_collectors`, `update_performance_fee_collectors`, then `update_performance_fee` once a recipient is set. The [settings](../../packages/upshift_vault/README.md#settings) list them all.

## Steps 4 and 5 in one transaction

When `CREATOR` is also `OWNER` — MPC `CREATOR`. `coin_entry::create_vault` returns the vault without sharing it; the Owner's calls take it as `vault` in place of `"@${VAULT}"`, and `coin_entry::share_vault` shares it at the end. The vault's `owner` input must be `CREATOR`, or `vault::auth` aborts.

```sh
sui client ptb \
  --move-call "${CORE}::fees::collector" "@${FEE_RECIPIENT}" 1000000 --assign collector \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign fee_collectors \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[]" --assign performance_recipients \
  --move-call "${CORE}::fees::new_params" \
    100 0 50 86400000 fee_collectors performance_recipients \
  --assign fee_params \
  --move-call "${CORE}::vault_params::new" \
    "@${CREATOR}" "vector[@${OPERATOR}]" \
    1000 "${DEPOSIT_CAP}" "${MAX_DEPOSIT}" "${MAX_WITHDRAWAL}" 1000 500 \
    0 604800000 86400000 fee_params \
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
  --move-call "${CORE}::coin_entry::share_vault<${ASSET},${SHARE}>" vault "@${REGISTRY}" \
  --sender "@${CREATOR}" --serialize-unsigned-transaction > tx.b64
```

- Put `share_vault` last. Without it the dry run fails with `UnusedValueWithoutDrop`: a vault cannot be dropped, so it cannot be left unshared.
- Sign and execute with `RECORD="${VAULT_RECORDS}/create-vault.json"`, set `VAULT` as in step 4 and check the events of both steps.

Steps 2, 3 and 4 stay separate whoever signs them; the reasons are at steps 3 and 4.

## 6. Check

```sh
sui client object "${VAULT}" --json
```

Check `roles.owner`, `paused` (`false`), the limits, `subaccount_count`, `queue_attached` and `fee_state` against what was decided. Commit `${VAULT_RECORDS}`.
