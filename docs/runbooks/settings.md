# Settings and roles

After creation the Owner changes a vault's settings, fees and Owner, and a ProtocolAdmin changes who holds the protocol roles. These transactions are not kept as records. What each call does: [Settings](../../packages/upshift_vault/README.md#settings) and [Fees](../../packages/upshift_vault/README.md#fees) in the core README. Variables and signing: [Runbooks](README.md).

| Variable | Value |
|---|---|
| `NEW_OWNER` | Address that takes the vault over. |
| `RECIPIENT_A`, `RECIPIENT_B` | Fee recipients. |
| `NEW_CREATOR` | Address that takes VaultCreatorRole over from `CREATOR`. |
| `NEW_ADMIN` | Address that takes ProtocolAdminRole and the UpgradeCap over from `ADMIN`. |

## Before you start

- [ ] A [session](README.md#start-a-session) is started with the vault's IDs.

## Read the settings

```sh
settings "${VAULT}"
roles "${VAULT}"
```

Every Owner call below takes the same authorization, written once per transaction:

```sh
--move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" "@${VAULT}" "@${REGISTRY}" \
--assign owner_auth
```

## Change settings (`OWNER`)

One transaction may hold any number of these calls. For example, a minimum deposit and a cooldown:

```sh
build_tx "${OWNER}" ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::set_min_deposit<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 1000000 \
  --move-call "${CORE}::vault::set_cooldown<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 86400000
# Sign tx.b64 as OWNER and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

Each call takes `"@${VAULT}" "@${REGISTRY}" owner_auth`, then:

| Call | Then | Check |
|---|---|---|
| `update_limits` | Deposit cap, maximum deposit, maximum withdrawal | `ConfigUpdated` |
| `set_min_deposit` | Amount | `ConfigUpdated` |
| `set_cooldown`, `set_fulfillment_window` | Milliseconds | `ConfigUpdated` |
| `set_aum_limits`, `set_aum_cumulative_limits` | Increase bps, decrease bps | `ConfigUpdated` |
| `update_instant_redemption_fee` | bps | `ConfigUpdated` |
| `attach_withdrawal_queue`, `detach_withdrawal_queue` | | `QueueAttached`, `QueueDetached` |
| `register_subaccount`, `deregister_subaccount` | Address | `SubaccountRegistered`, `SubaccountDeregistered` |
| `grant_operator`, `revoke_operator` | Address | `RoleGranted`, `RoleRevoked` |
| `pause`, `unpause` | | `Paused`, `Unpaused` |
| `expedite_withdrawal` | `"@${REQUEST}"` `@0x6` | `WithdrawalExpedited` |

`ConfigUpdated` names the call in `action`.

## Fee recipients (`OWNER`)

```sh
build_tx "${OWNER}" ptb \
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
# Sign tx.b64 as OWNER and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- Parts are in millionths and total 1,000,000.
- `charge_management_fee` and `collect_fees` pay the current recipients what has accrued. Leave them out when a current recipient is compromised, when idle capital is short of the fees, and before the vault has recipients.
- `update_performance_fee_collectors` takes a list of the same form.
- Check `FeesCollected` and `ConfigUpdated`.

## Performance fee rate (`OWNER`)

The rate applies at once, also to gains not yet charged. To charge those at the current rate, keep `charge_performance_fees` first:

```sh
build_tx "${OWNER}" ptb \
  --move-call "${CORE}::vault::charge_performance_fees<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6 \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::update_performance_fee<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 100000
# Sign tx.b64 as OWNER and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- Leave the charge out when `build_tx` reports that it aborts, such as before the watermark window has passed.
- A rate above zero needs performance-fee recipients: set them [first](#fee-recipients-owner).
- Check `PerformanceFeeCharged` and `ConfigUpdated`.

## Management fee rate (`OWNER`)

1. Schedule the rate in bps:

   ```sh
   build_tx "${OWNER}" ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::schedule_management_fee_change<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth 150 @0x6
   # Sign tx.b64 as OWNER and set SIGNATURE, then:
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `ChangeScheduled`, and keep its `ready_at_ms` and `expires_at_ms`.

2. From `ready_at_ms` and before `expires_at_ms`, apply it:

   ```sh
   build_tx "${OWNER}" ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::execute_management_fee_change<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth @0x6
   # Sign tx.b64 as OWNER and set SIGNATURE, then:
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `ChangeExecuted`. Outside that time, `build_tx` reports an abort in `timelock`; schedule an expired rate again.

To drop the scheduled rate, call `cancel_management_fee_change` with `"@${VAULT}" "@${REGISTRY}" owner_auth`. Check `ChangeCancelled`.

## Share metadata (`OWNER`)

```sh
SHARE_CURRENCY=$(created ::coin_registry::Currency "${VAULT_RECORDS}/create-share.json")
build_tx "${OWNER}" ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::update_metadata<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" "@${SHARE_CURRENCY}" owner_auth \
    '"Upshift Vault Share"' '"Shares of an Upshift vault"' '"https://example.com/icon.png"'
# Sign tx.b64 as OWNER and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- Give all three: name, description and icon URL. The shell drops the outer quotes; the client reads the inner ones as a string.
- Check `ConfigUpdated`.

## Hand over the vault

1. `OWNER` nominates `NEW_OWNER`:

   ```sh
   build_tx "${OWNER}" ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::nominate_owner<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth "@${NEW_OWNER}" @0x6
   # Sign tx.b64 as OWNER and set SIGNATURE, then:
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `OwnerNominated` and its `expires_at_ms`.

2. `NEW_OWNER` accepts before then:

   ```sh
   build_tx "${NEW_OWNER}" ptb \
     --move-call "${CORE}::vault::accept_owner<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6
   # Sign tx.b64 as NEW_OWNER and set SIGNATURE, then:
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `OwnerAccepted` and `roles "${VAULT}"`.

To withdraw the nomination, `OWNER` calls `cancel_owner_nomination` with `"@${VAULT}" "@${REGISTRY}" owner_auth`. Check `OwnerNominationCancelled`.

## Protocol roles (`ADMIN`)

To replace an address, grant the new one and revoke the old in one transaction:

```sh
build_tx "${ADMIN}" ptb \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" \
  --assign admin_auth \
  --move-call "${CORE}::registry::grant_vault_creator" "@${REGISTRY}" admin_auth "@${NEW_CREATOR}" \
  --move-call "${CORE}::registry::revoke_vault_creator" "@${REGISTRY}" admin_auth "@${CREATOR}"
# Sign tx.b64 as ADMIN and set SIGNATURE, then:
execute_and_record result.json "${SIGNATURE}"
```

- `grant_protocol_admin` and `revoke_protocol_admin` take the same arguments.
- To replace `ADMIN`, grant `NEW_ADMIN`, add `--transfer-objects "[@${UPGRADE_CAP}]" "@${NEW_ADMIN}"` and revoke `ADMIN` last, as the [deployer's handover](initial-publish.md#fallback-publish-from-a-deployer-key) does.
- Check `RoleGranted`, `RoleRevoked` and `roles "${REGISTRY}"`.
