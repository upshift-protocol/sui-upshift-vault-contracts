# Incident response

The contracts have no emergency withdrawal and no protocol-wide pause. Each vault is contained by its own Owner, and code is fixed by an upgrade.

## Before you start

- [ ] `OWNER` can sign: its key is in the client's keystore, or its wallet can sign ([signing](README.md#signing)). Keep each Owner's signing path ready before any incident.

At the repository root, set up the shell for the affected vault:

```sh
source docs/runbooks/functions.sh
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
SYMBOL=UPUSDC                     # the vault's share symbol
load_ids "${SYMBOL}"              # sets and prints the IDs its records hold
OWNER=0x...                       # roles "${VAULT}" prints the current Owner
```

## What each role can do

| Who | Call | Effect |
|---|---|---|
| Owner | `pause` | Blocks deposits, instant redemptions, new requests and finalization. Cancellation, share transfers, fees, Owner settings, capital movement and reports that do not raise AUM continue. |
| Owner | `revoke_operator` | Takes OperatorRole away from the next transaction on. |
| Owner | `deregister_subaccount` | Stops further capital to that address. Capital already there stays in deployed AUM. |
| Owner | `set_aum_limits`, `set_aum_cumulative_limits` | Narrow or widen the report bounds, at most 10,000 bps each. |
| Owner | `update_fee_collectors`, `update_performance_fee_collectors` | Replace fee recipients. |
| Owner | `cancel_management_fee_change` | Drop a scheduled rate. |
| Owner | `nominate_owner` | Start a handover that the nominee accepts within 24 hours. |
| ProtocolAdmin | `revoke_vault_creator`, `revoke_protocol_admin` | Remove protocol roles. The last ProtocolAdmin cannot be revoked. |
| UpgradeCap holder | upgrade, then anyone retires | Replace the code and stop earlier versions for every vault ([upgrade](upgrade.md)). |

The commands are in [settings and roles](settings.md). Only a vault's Owner can pause it; no protocol role can.

## First steps

1. Find what changed: `RoleGranted`, `RoleRevoked`, `OwnerNominated`, `AumUpdated`, `OperatorWithdrew`, `SubaccountRegistered`, `ConfigUpdated`, `ChangeScheduled` and `MinVersionRaised` events, and any upgrade of the package.
2. Contain: pause each affected vault, in the same transaction as any revocation.
3. Fix, then reopen.

## An Operator key is compromised (`OWNER`)

An Operator can send idle capital only to registered subaccounts, report AUM within the bounds, return capital and bring requests forward. It cannot pay itself.

1. Pause and revoke:

   ```sh
   COMPROMISED=0x...                 # the Operator's address
   build_tx "${OWNER}" ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::pause<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" owner_auth \
     --move-call "${CORE}::vault::revoke_operator<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth "@${COMPROMISED}"
   SIGNATURE=$(sign_tx "${OWNER}")
   execute_and_record result.json "${SIGNATURE}"
   ```

   Check `Paused` and `RoleRevoked`.

2. Review the `AumUpdated` and `OperatorWithdrew` events since the compromise. If deployed AUM is wrong, [correct it](#deployed-aum-is-wrong-owner).
3. Grant a new Operator with `grant_operator`, then `unpause`.

## Deployed AUM is wrong (`OWNER`)

While the vault is paused, no report may raise deployed AUM, and the bounds may be narrower than the error. The Owner therefore corrects AUM and reopens in one transaction. It holds OperatorRole only inside that transaction, so no second signer is needed and no one trades at the wrong price in between. The block reads the current bounds first and restores them.

```sh
CORRECT_AUM=...                   # the value of all the capital at the subaccounts
read -r INCREASE_BPS DECREASE_BPS CUMULATIVE_INCREASE_BPS CUMULATIVE_DECREASE_BPS < <(settings "${VAULT}" \
  | jq -r '.aum_limits | "\(.increase_bps) \(.decrease_bps) \(.cumulative_increase_bps) \(.cumulative_decrease_bps)"')
build_tx "${OWNER}" ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::grant_operator<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${OWNER}" \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OperatorRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign operator_auth \
  --move-call "${CORE}::vault::unpause<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" owner_auth \
  --move-call "${CORE}::vault::set_aum_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 10000 10000 \
  --move-call "${CORE}::vault::set_aum_cumulative_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 10000 10000 \
  --move-call "${CORE}::vault::operator_update_aum<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "${CORRECT_AUM}" @0x6 \
  --move-call "${CORE}::vault::set_aum_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "${INCREASE_BPS}" "${DECREASE_BPS}" \
  --move-call "${CORE}::vault::set_aum_cumulative_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "${CUMULATIVE_INCREASE_BPS}" "${CUMULATIVE_DECREASE_BPS}" \
  --move-call "${CORE}::vault::revoke_operator<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${OWNER}"
SIGNATURE=$(sign_tx "${OWNER}")
execute_and_record result.json "${SIGNATURE}"
settings "${VAULT}"
```

- At 10,000 bps a report can at most double deployed AUM, and the 24-hour window bounds the total. A larger correction takes several windows.
- To lower AUM, the vault can stay paused: drop the `unpause` call.
- Check `AumUpdated`, then `paused` and `aum_limits` in the settings.

## A subaccount is compromised or capital is lost (`OWNER`)

1. Pause and `deregister_subaccount` the address in one transaction, as in the Operator case.
2. Report the loss with [the AUM correction](#deployed-aum-is-wrong-owner), without `unpause`.
3. Unpause when the share price is right.

## A fee recipient is compromised (`OWNER`)

Replace it as in [fee recipients](settings.md#fee-recipients-owner), without the collection that pays the current recipients. Fees already paid out are gone; fees still in the pool go to the new list.

## The Owner key is at risk

[Hand the vault over](settings.md#hand-over-the-vault) while the key still signs. If the Owner key is lost, no call replaces the Owner; only an upgrade could add one.

## A bug in the package

1. Pause every affected vault.
2. Publish the fix with a raised marker, switch callers and retire earlier versions ([upgrade](upgrade.md)). Retirement stops the earlier versions for every vault at once.
3. Unpause.

## A ProtocolAdmin key or the UpgradeCap is compromised

- **ProtocolAdmin:** another ProtocolAdmin revokes it with `revoke_protocol_admin`, and with `revoke_vault_creator` any VaultCreator it granted ([protocol roles](settings.md#protocol-roles-admin)). Without a second ProtocolAdmin there is no remedy inside the contracts.
- **UpgradeCap:** its holder can publish any compatible code. Nothing in the contracts stops it. Pause the vaults and warn users.
