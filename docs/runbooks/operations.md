# Routine operations

The Operator moves a vault's capital, reports its value and brings requests forward. Any address finalizes requests and charges and collects fees. These transactions are not kept as records.

## Before you start

- [ ] `OPERATOR` holds SUI for gas. Its key is in the client's keystore, or its wallet can sign ([signing](README.md#signing)).

At the repository root, set up the shell:

```sh
source docs/runbooks/functions.sh
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
SYMBOL=UPUSDC                     # the share symbol of the vault
load_ids "${SYMBOL}"              # sets and prints the IDs its records hold
OPERATOR=0x...
```

## Read the vault

```sh
sui client object "${VAULT}" --json \
  | jq '.content | {paused, idle, deployed_aum, total_collectable_fees, pending_requests, pending_shares, aum_limits}'
roles "${VAULT}"
```

- Total assets are `idle + deployed_aum - total_collectable_fees`. The share price is total assets over the share supply. Every event that moves assets or shares gives both after it, as `total_assets` and `total_supply`.
- Finalizing every pending request takes about `pending_shares` times the share price from idle capital. Return capital before the requests become eligible.

## Send capital to a subaccount (`OPERATOR`)

```sh
SUBACCOUNT=0x...                  # registered with register_subaccount
AMOUNT=...                        # asset base units
build_tx OPERATOR ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_withdraw<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" @0x403 operator_auth "@${SUBACCOUNT}" "${AMOUNT}"
SIGNATURE=$(sign_tx OPERATOR)
execute_and_record result.json "${SIGNATURE}"
```

The capital goes to the subaccount's address balance, and deployed AUM rises by `AMOUNT`. Check `OperatorWithdrew`. `@0x403` is the system deny list: the call aborts with `ESubaccountDenied` when the asset's issuer has denied the subaccount, and with `EAssetPaused` while the issuer pauses the asset: the capital could not be sent back.

## Report deployed AUM (`OPERATOR`)

```sh
DEPLOYED_AUM=...                  # the value of all the capital at the subaccounts
build_tx OPERATOR ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_update_aum<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "${DEPLOYED_AUM}" @0x6
SIGNATURE=$(sign_tx OPERATOR)
execute_and_record result.json "${SIGNATURE}"
```

- A report may move deployed AUM by `aum_limits.increase_bps` up or `aum_limits.decrease_bps` down, and the reports of a 24-hour window by the cumulative bounds together. A larger change takes several windows, or the Owner's [correction](incident-response.md#4-correct-deployed-aum-owner).
- While the vault is paused, a report cannot raise deployed AUM.
- Check `AumUpdated`: its `total_assets` over `total_supply` is the new share price.
- Report a gain before returning it, and charge the performance fee after it.
- Work out a report after the last capital movement has executed, or put the report and the movement in one transaction, report first. A report worked out before a return and executed after it counts the returned capital twice; one worked out before an `operator_withdraw` and executed after it leaves the sent capital out.
- If that happens, stop the keeper's performance-fee charge, then [pause](incident-response.md#1-pause-owner) and [correct deployed AUM](incident-response.md#4-correct-deployed-aum-owner). A pause does not stop the charge, and anyone may send it. A second report often cannot correct it: the return shrank the window's base, so the correcting decrease can exceed the cumulative bound. Meanwhile holders exit at the wrong price, and a performance fee on the false gain is paid out and raises the watermark.
- When returns have brought the window's base to zero while capital is still deployed, every report that changes the value aborts with `ECumulativeChangeAboveLimit`. Wait until 24 hours have passed since the window opened, or ask the Owner to close it with `set_aum_cumulative_limits` at the current bounds ([settings](settings.md#change-settings-owner)).

## Bring a request forward (`OPERATOR`)

```sh
REQUEST=0x...                     # request_id in the WithdrawalRequested event of the request
build_tx OPERATOR ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_expedite_withdrawal<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "@${REQUEST}" @0x6
SIGNATURE=$(sign_tx OPERATOR)
execute_and_record result.json "${SIGNATURE}"
```

The request can be finalized at once; its expiry and payout stay. Check `WithdrawalExpedited`. A request that is already eligible emits nothing.

## Return capital (`OPERATOR`)

The vault cannot pull capital back. Whoever controls the subaccount sends it to `OPERATOR`. `operator_deposit` takes a Coin, and `sui client ptb` cannot spend an address balance. The block below returns capital that arrived as a Coin object. Capital that arrived in `OPERATOR`'s address balance, as `sui client send-funds` delivers it, needs a client that withdraws from address balances, such as the TypeScript SDK's `tx.coin()`.

```sh
CAPITAL=0x...                     # an asset Coin that OPERATOR owns
AMOUNT=...                        # at most deployed AUM; report a gain first
build_tx OPERATOR ptb \
  --split-coins "@${CAPITAL}" "[${AMOUNT}]" \
  --assign payment \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_deposit<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" payment operator_auth
SIGNATURE=$(sign_tx OPERATOR)
execute_and_record result.json "${SIGNATURE}"
```

Check `OperatorDeposited`.

## Finalize a request (any address)

These calls need no role: the client's active address sends them. The payout goes to the request's payout address balance, at the share price of this moment and without a fee.

```sh
REQUEST=0x...
run_and_record result.json sui client ptb \
  --move-call "${CORE}::vault::finalize_withdrawal<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" "@${REQUEST}" @0x6 --json
```

- A request can be finalized from the end of its cooldown until its window ends. A request that names a finalizer can be finalized only by its owner or that finalizer for one day from then.
- It fails while the vault is paused, and while idle capital is short of the payout: return capital first.
- The gas payer receives the request's storage rebate, so other addresses may finalize a request first. A transaction that finalizes several requests fails as a whole when one of them fails, so read the requests just before signing and keep such batches small.
- Check `WithdrawalFinalized`.

## Charge and collect fees (any address)

```sh
run_and_record result.json sui client ptb \
  --move-call "${CORE}::vault::charge_management_fee<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6 \
  --move-call "${CORE}::vault::collect_fees<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" --json
```

- This pays the management and instant-redemption fees to the fee collectors' address balances. It fails while idle capital is short of them.
- A charge that accrues less than one unit, and a collection that pays no one, succeed and emit nothing.
- Each collector's payout rounds down. Collect once the pool pays every collector at least one unit, or a collector with a small share can go unpaid on every collection. Anyone may collect, so this cannot be enforced: avoid tiny shares in the collector list.
- Check `ManagementFeeCharged` and `FeesCollected`.

## Charge the performance fee (any address)

```sh
run_and_record result.json sui client ptb \
  --move-call "${CORE}::vault::charge_performance_fees<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6 --json
```

It pays the fee on the gain above the high watermark, from idle capital, to the performance-fee recipients. It fails before the watermark window has passed and without such a gain. Check `PerformanceFeeCharged`.

## Wind down a vault (`OWNER`, `OPERATOR`)

Return the capital, then let the holders leave. Keep the fees paid as you go: collected fees cannot turn into a deficit.

1. The Operator returns all deployed capital and reports any loss before the last return. Each report and each 24-hour window lowers deployed AUM by at most 5% by default, and never to zero, so a large loss, or one of all the capital, needs the Owner to [correct deployed AUM](incident-response.md#4-correct-deployed-aum-owner).
2. Anyone [charges and collects the fees](#charge-and-collect-fees-any-address) once the capital is idle, and again before the last holders leave.
3. Holders redeem or finalize their requests.
4. Anyone collects once more after the last holder leaves: the last instant redemption adds its own fee.

If fees are left unpaid and a loss follows, the collectable fees can reach the vault's assets. The vault then has no path out short of a real gain or an upgrade:

- With shares outstanding, the share price is undefined: deposits, redemptions and finalizations abort with `ESharePriceUndefined`.
- With no shares left and fees above the assets, a deposit aborts with `EFeePoolExceedsAssets`. When they are exactly equal, a deposit still goes through at par.
- `collect_fees` aborts while the fees exceed idle capital. Paying part of them would not help anyway: it lowers the assets and the fees by the same amount.
- No call writes off unpayable fees or books new capital. A real increase in deployed AUM, reported within the bounds, restores the price; otherwise only an upgrade can. After step 1 deployed AUM is zero, and a report from zero aborts with `EReportFromZero`: the Operator must first send capital out with `operator_withdraw`.
