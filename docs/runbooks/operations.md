# Routine operations

The Operator moves a vault's capital, reports its value and brings requests forward. Anyone finalizes requests and charges and collects fees. These transactions are not kept as records. Variables and signing: [Runbooks](README.md).

| Variable | Value |
|---|---|
| `SUBACCOUNT` | A subaccount the Owner registered with `register_subaccount`. |
| `AMOUNT` | Asset base units. |
| `DEPLOYED_AUM` | The value of all the vault's capital at its subaccounts, in asset base units. |
| `REQUEST` | A withdrawal request: `request_id` in its `WithdrawalRequested` event. |
| `CAPITAL` | An asset Coin that `OPERATOR` owns. |

## Before you start

- [ ] A [session](README.md#start-a-session) is started with the vault's IDs.

## Read the vault

```sh
sui client object "${VAULT}" --json \
  | jq '.content | {paused, idle, deployed_aum, total_collectable_fees, pending_requests, pending_shares, aum_limits}'
roles "${VAULT}"
```

- Total assets are `idle + deployed_aum - total_collectable_fees`. The share price is total assets over the share supply. Every event that moves assets or shares gives both after it, as `total_assets` and `total_supply`.
- Finalizing every pending request takes about `pending_shares` times the share price from idle capital. Return capital before the requests become eligible.
- `roles` lists the Owner, a pending nominee and each Operator. `roles "${REGISTRY}"` lists the protocol roles.

Every Operator call below takes the same authorization, written once per transaction:

```sh
--move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" "@${VAULT}" "@${REGISTRY}" \
--assign operator_auth
```

## Send capital to a subaccount (`OPERATOR`)

```sh
build_tx "${OPERATOR}" ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_withdraw<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "@${SUBACCOUNT}" "${AMOUNT}"
# Sign tx.b64 as OPERATOR and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- The capital goes to the subaccount's address balance, and deployed AUM rises by `AMOUNT`.
- Check `OperatorWithdrew`.

## Report deployed AUM (`OPERATOR`)

```sh
build_tx "${OPERATOR}" ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_update_aum<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "${DEPLOYED_AUM}" @0x6
# Sign tx.b64 as OPERATOR and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- A report may move deployed AUM by `aum_limits.increase_bps` up or `aum_limits.decrease_bps` down, and the reports of a 24-hour window by the cumulative bounds together. A larger change takes several windows, or the Owner's [correction](incident-response.md#deployed-aum-is-wrong).
- While the vault is paused, a report cannot raise deployed AUM.
- Check `AumUpdated`: its `total_assets` over `total_supply` is the new share price.
- Report a gain before returning it, and charge the performance fee after it.

## Bring a request forward (`OPERATOR`)

```sh
build_tx "${OPERATOR}" ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_expedite_withdrawal<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "@${REQUEST}" @0x6
# Sign tx.b64 as OPERATOR and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- The request can be finalized at once. Its expiry and payout stay.
- Check `WithdrawalExpedited`. A request that is already eligible emits nothing.

## Return capital (`OPERATOR`)

The vault cannot pull capital back. Whoever controls the subaccount sends it to `OPERATOR`. `operator_deposit` takes a Coin, and `sui client ptb` cannot spend an address balance. The command below returns capital that arrived as a Coin object. Capital that arrived in `OPERATOR`'s address balance, as `sui client send-funds` delivers it, needs a client that withdraws from address balances, such as the TypeScript SDK's `tx.coin()`.

```sh
build_tx "${OPERATOR}" ptb \
  --split-coins "@${CAPITAL}" "[${AMOUNT}]" \
  --assign payment \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::operator_deposit<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" payment operator_auth
# Sign tx.b64 as OPERATOR and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- `AMOUNT` cannot exceed deployed AUM. Report a gain first.
- Check `OperatorDeposited`.

## Calls anyone can make

These need no role. Any address with SUI for gas signs them from the client.

**Finalize a request.** The payout goes to the request's payout address balance, at the share price of this moment and without a fee:

```sh
sui client ptb \
  --move-call "${CORE}::vault::finalize_withdrawal<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" "@${REQUEST}" @0x6
```

- A request can be finalized from the end of its cooldown until its window ends. A request that names a finalizer can be finalized only by its owner or that finalizer for one day from then.
- It fails while the vault is paused, and while idle capital is short of the payout: return capital first.
- Check `WithdrawalFinalized`.

**Charge and collect fees:**

```sh
sui client ptb \
  --move-call "${CORE}::vault::charge_management_fee<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6 \
  --move-call "${CORE}::vault::collect_fees<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}"

sui client ptb \
  --move-call "${CORE}::vault::charge_performance_fees<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6
```

- The first pays the management and instant-redemption fees to the fee collectors' address balances. It fails while idle capital is short of them.
- The second pays the performance fee on the gain above the high watermark, from idle capital, to its recipients. It fails before the watermark window has passed and without such a gain, so it is a transaction of its own.
- A charge that accrues less than one unit, and a collection that pays no one, succeed and emit nothing.
- Check `ManagementFeeCharged`, `FeesCollected` and `PerformanceFeeCharged`.
