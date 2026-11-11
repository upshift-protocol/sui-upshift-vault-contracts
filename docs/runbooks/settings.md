# Settings and roles

After creation the Owner changes a vault's settings, fees and Owner, and a ProtocolAdmin changes who holds the protocol roles. These transactions are not kept as records. What each call does: [Settings](../../packages/upshift_vault/README.md#settings) and [Fees](../../packages/upshift_vault/README.md#fees) in the core README.

## Before you start

- [ ] The signing address holds SUI for gas. Its key is in the client's keystore, or its wallet can sign ([signing](README.md#signing)).

At the repository root, set up the shell:

```sh
source docs/runbooks/functions.sh
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
SYMBOL=UPUSDC                     # the share symbol of the vault
load_ids "${SYMBOL}"              # sets and prints the IDs its records hold
OWNER=0x...
```

## Read the settings

```sh
settings "${VAULT}"
roles "${VAULT}"
```

## Change settings (`OWNER`)

One transaction may hold any number of the calls below. For example, a minimum deposit and a cooldown:

```sh
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::set_min_deposit<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 1000000 \
  --move-call "${CORE}::vault::set_cooldown<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 86400000
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

Each call takes `"@${VAULT}" "@${REGISTRY}" owner_auth`, then:

| Call                                                 | Then                                             | Check                                            |
| ---------------------------------------------------- | ------------------------------------------------ | ------------------------------------------------ |
| `update_limits`                                      | Deposit cap, maximum deposit, maximum withdrawal | `ConfigUpdated`                                  |
| `set_min_deposit`                                    | Amount                                           | `ConfigUpdated`                                  |
| `set_cooldown`, `set_fulfillment_window`             | Milliseconds                                     | `ConfigUpdated`                                  |
| `set_aum_limits`, `set_aum_cumulative_limits`        | Increase bps, decrease bps                       | `ConfigUpdated`                                  |
| `update_instant_redemption_fee`                      | bps                                              | `ConfigUpdated`                                  |
| `attach_withdrawal_queue`, `detach_withdrawal_queue` |                                                  | `QueueAttached`, `QueueDetached`                 |
| `register_subaccount`, `deregister_subaccount`       | Address                                          | `SubaccountRegistered`, `SubaccountDeregistered` |
| `grant_operator`, `revoke_operator`                  | Address                                          | `RoleGranted`, `RoleRevoked`                     |
| `grant_pauser`, `revoke_pauser`                      | Address                                          | `RoleGranted`, `RoleRevoked`                     |
| `pause`, `unpause`                                   |                                                  | `Paused`, `Unpaused`                             |
| `expedite_withdrawal`                                | `"@${REQUEST}"` `@0x6`                           | `WithdrawalExpedited`                            |

`ConfigUpdated` names the call in `action`. `pause` also takes the caller's role as a third type argument: `pause<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>`.

## List an address and its deposit allocation (`OWNER`)

For a PAS vault. Only listed addresses use the vault. An address is listed while its allocation is above 0 bps.

```sh
HOLDER=0x...                      # the address to list
ALLOCATION_BPS=2500               # share of the deposit cap; 10000 for no limit, 0 to remove
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::pas_entry::set_allowed<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${HOLDER}" "${ALLOCATION_BPS}"
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

- The assets that the address may deposit in all are at most `ceil(deposit_cap × bps / 10,000)`. At 10,000 bps there is no per-address limit. A deposit cap of 0 closes deposits.
- A deposit counts against its receiver, not its payer. A redemption lowers the holder's count by the gross assets.
- Bps 0 removes the address from the list but keeps the amount it has used; listing it again restores that amount.
- A new vault's list is empty, which blocks every user flow. List the first addresses right after creation, one `set_allowed` call each in the same transaction.
- Removing a holder freezes it: [incident response](incident-response.md#6-seize-shares-owner).
- Check `AllocationUpdated`. An unchanged bps emits nothing.

To overwrite the assets that an address with an entry counts as deposited, for example after a correction off chain, call `set_deposited` with the same arguments, the amount in asset base units in place of the bps. Check `DepositedSet`. An unchanged amount emits nothing.

```sh
DEPOSITED=0
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::pas_entry::set_deposited<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${HOLDER}" "${DEPOSITED}"
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

Read an address's allocation, as bps and assets deposited. An address with no entry reads zeros:

```sh
allocation "${VAULT}" "${HOLDER}"
```

It reads the entry that `pas_entry::allocation` returns, from the vault's fields: the client prints no return values of a dev-inspect.

## Fee recipients (`OWNER`)

```sh
RECIPIENT_A=0x...
RECIPIENT_B=0x...
build_tx OWNER ptb \
  --move-call "${CORE}::fees::collector" "@${RECIPIENT_A}" 700000 --assign first \
  --move-call "${CORE}::fees::collector" "@${RECIPIENT_B}" 300000 --assign second \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[first, second]" --assign collectors \
  --move-call "${CORE}::vault::charge_management_fee<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6 \
  --move-call "${CORE}::vault::collect_fees<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::update_fee_collectors<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth collectors
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

- Parts are in millionths and total 1,000,000.
- `charge_management_fee` and `collect_fees` pay the current recipients what has accrued. Leave them out when a current recipient is compromised, and when `build_tx` reports that they abort: idle capital is short of the fees.
- `update_performance_fee_collectors` takes a list of the same form.
- Check `FeesCollected` and `ConfigUpdated`.

## Performance fee rate (`OWNER`)

The rate is in millionths. It applies at once, also to gains not yet charged.

```sh
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::update_performance_fee<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 100000
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

- To charge the gains so far at the current rate, put `--move-call "${CORE}::vault::charge_performance_fees<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6` first. `build_tx` reports an abort when no charge is due, such as before the watermark window has passed.
- A rate above zero needs performance-fee recipients.
- Check `ConfigUpdated`.

## Management fee rate (`OWNER`)

1. Schedule the rate in bps:

   ```sh
   build_tx OWNER ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::schedule_management_fee_change<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth 150 @0x6
   SIGNATURE=$(sign_tx OWNER)
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `ChangeScheduled`. From then on `settings "${VAULT}"` shows it in `fees.pending_management_fee`: the rate in `bps`, the time it can be applied from in `from`, and the time it expires in `until`.

2. Between `from` and `until`, apply it:

   ```sh
   build_tx OWNER ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::execute_management_fee_change<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth @0x6
   SIGNATURE=$(sign_tx OWNER)
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `ChangeExecuted`. Outside that time, `build_tx` reports an abort in `timelock`; schedule an expired rate again.

To drop the scheduled rate, call `cancel_management_fee_change` with `"@${VAULT}" "@${REGISTRY}" owner_auth`. Check `ChangeCancelled`, and that `settings` shows `pending_management_fee` as `null`.

## Share metadata (`OWNER`)

```sh
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::update_metadata<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" "@${SHARE_CURRENCY}" owner_auth \
    '"Upshift Vault Share"' '"Shares of an Upshift vault"' '"https://example.com/icon.png"'
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

- Give all three: name, description and icon URL. The shell drops the outer quotes; the client reads the inner ones as a string.
- Check `ConfigUpdated`.

## Hand over the vault

1. `OWNER` nominates `NEW_OWNER`:

   ```sh
   NEW_OWNER=0x...
   build_tx OWNER ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::nominate_owner<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth "@${NEW_OWNER}" @0x6
   SIGNATURE=$(sign_tx OWNER)
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `OwnerNominated` and its `expires_at_ms`.

2. `NEW_OWNER` accepts before then. From here on, `OWNER` is the new address:

   ```sh
   build_tx NEW_OWNER ptb \
     --move-call "${CORE}::vault::accept_owner<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6
   SIGNATURE=$(sign_tx NEW_OWNER)
   execute_and_record result.json "${SIGNATURE}" && OWNER="${NEW_OWNER}"
   roles "${VAULT}"
   ```

   Check `OwnerAccepted`.

To withdraw the nomination, `OWNER` calls `cancel_owner_nomination` with `"@${VAULT}" "@${REGISTRY}" owner_auth`. Check `OwnerNominationCancelled`.

## Protocol roles (`ADMIN`)

To replace an address, grant the new one and revoke the old in one transaction:

```sh
ADMIN=0x...
CREATOR=0x...                     # the address to replace
NEW_CREATOR=0x...
build_tx ADMIN ptb \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" \
  --assign admin_auth \
  --move-call "${CORE}::registry::grant_vault_creator" "@${REGISTRY}" admin_auth "@${NEW_CREATOR}" \
  --move-call "${CORE}::registry::revoke_vault_creator" "@${REGISTRY}" admin_auth "@${CREATOR}"
SIGNATURE=$(sign_tx ADMIN)
execute_and_record result.json "${SIGNATURE}"
roles "${REGISTRY}"
```

- `revoke_protocol_admin` takes the same arguments.
- A ProtocolAdmin is added in two transactions: `ADMIN` calls `propose_protocol_admin` with the same arguments, then the new address calls `accept_protocol_admin` with `"@${REGISTRY}"` alone, as in [step 4 of the initial publish](initial-publish.md#4-add-a-second-protocoladmin-admin-then-second_admin-if-decided). It holds the role, and counts toward the last-admin guard, only once it accepts. `cancel_protocol_admin_proposal` withdraws a proposal.
- To replace `ADMIN`, have the new address accept first, then revoke `ADMIN` and add `--transfer-objects "[@${UPGRADE_CAP}]"` with the new address, as the [deployer's handover](initial-publish.md#fallback-publish-from-a-deployer-key) does.
- Check `ProtocolAdminProposed`, `RoleGranted` and `RoleRevoked`.
