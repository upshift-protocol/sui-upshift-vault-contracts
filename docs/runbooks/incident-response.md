# Incident response

The contracts have no emergency withdrawal and no protocol-wide pause. Each vault is contained by its own Owner or Pauser, and code is fixed by an upgrade. Variables and signing: [Runbooks](README.md).

## What each role can do

| Who               | Call                                                         | Effect                                                                                                                                                                                 |
| ----------------- | ------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Owner, Pauser     | `pause`                                                      | Blocks deposits, instant redemptions, new requests and finalization. Cancellation, share transfers, fees, Owner settings, capital movement and reports that do not raise AUM continue. |
| Owner             | `unpause`                                                    | Reopens the vault. A Pauser cannot.                                                                                                                                                    |
| Owner             | `grant_pauser`, `revoke_pauser`                              | Give or take PauserRole, for an alerting system that should only pause.                                                                                                                |
| Owner             | `revoke_operator`                                            | Takes OperatorRole away from the next transaction on.                                                                                                                                  |
| Owner             | `deregister_subaccount`                                      | Stops further capital to that address. Capital already there stays in deployed AUM.                                                                                                    |
| Owner             | `set_aum_limits`, `set_aum_cumulative_limits`                | Narrow or widen the report bounds, at most 10,000 bps each.                                                                                                                            |
| Owner             | `update_fee_collectors`, `update_performance_fee_collectors` | Replace fee recipients.                                                                                                                                                                |
| Owner             | `cancel_management_fee_change`                               | Drop a scheduled rate.                                                                                                                                                                 |
| Owner             | `nominate_owner`                                             | Start a handover that the nominee accepts within 24 hours.                                                                                                                             |
| ProtocolAdmin     | `revoke_vault_creator`, `revoke_protocol_admin`              | Remove protocol roles. The last ProtocolAdmin cannot be revoked.                                                                                                                       |
| UpgradeCap holder | upgrade, then anyone retires                                 | Replace the code and stop earlier versions for every vault ([upgrade](upgrade.md)).                                                                                                    |

Only a vault's Owner or Pauser can pause it; no protocol role can. Only the Owner can unpause. Keep each Owner's signing path ready. Each vault has a directory under `deployments/<network>/vaults`, and its current Owner is `roles.owner` on the vault object.

## First steps

1. Find what changed: `RoleGranted`, `RoleRevoked`, `OwnerNominated`, `AumUpdated`, `OperatorWithdrew`, `SubaccountRegistered`, `ConfigUpdated`, `ChangeScheduled` and `MinVersionRaised` events, and any upgrade of the package.
2. Contain: pause each affected vault, in the same transaction as any revocation.
3. Fix, then reopen.

Every Owner call below takes the same authorization, written once per transaction:

```sh
--move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" "@${VAULT}" "@${REGISTRY}" \
--assign owner_auth
```

## A Pauser pauses

`pause` takes the caller's role as its third type argument: `OwnerRole` for the Owner, `PauserRole` for a Pauser — MPC or alerting key `PAUSER`:

```sh
sui client ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::PauserRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign pauser_auth \
  --move-call "${CORE}::vault::pause<${ASSET},${SHARE},${ORIGINAL}::roles::PauserRole>" \
    "@${VAULT}" "@${REGISTRY}" pauser_auth \
  --sender "@${PAUSER}" --serialize-unsigned-transaction > tx.b64
```

Check `Paused`. The Owner then follows the case below that fits and unpauses. If the Pauser key itself is compromised, the Owner unpauses and calls `revoke_pauser` in one transaction.

## An Operator key is compromised

An Operator can send idle capital only to registered subaccounts, report AUM within the bounds, return capital and bring requests forward. It cannot pay itself.

1. Pause and revoke — MPC `OWNER`:

   ```sh
   sui client ptb \
     --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" \
     --assign owner_auth \
     --move-call "${CORE}::vault::pause<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth \
     --move-call "${CORE}::vault::revoke_operator<${ASSET},${SHARE}>" \
       "@${VAULT}" "@${REGISTRY}" owner_auth "@${COMPROMISED}" \
     --sender "@${OWNER}" --serialize-unsigned-transaction > tx.b64
   ```

   Check `Paused` and `RoleRevoked`.

2. Review the `AumUpdated` and `OperatorWithdrew` events since the compromise. If deployed AUM is wrong, [correct it](#deployed-aum-is-wrong).
3. Grant a new Operator with `grant_operator`, then `unpause`.

## Deployed AUM is wrong

While the vault is paused, no report may raise deployed AUM, and the bounds may be narrower than the error. The Owner therefore corrects AUM and reopens in one transaction. It holds OperatorRole only inside that transaction, so no second signer is needed and no one trades at the wrong price in between — MPC `OWNER`:

```sh
sui client ptb \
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
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${OWNER}" \
  --sender "@${OWNER}" --serialize-unsigned-transaction > tx.b64
```

- Read the current bounds from `aum_limits` in `sui client object "${VAULT}" --json` first, and restore them in the same transaction.
- At 10,000 bps a report can at most double deployed AUM, and the 24-hour window bounds the total. A larger correction takes several windows.
- To lower AUM, the vault can stay paused: drop the `unpause` call.
- Check `AumUpdated`, then `deployed_aum`, `paused` and `aum_limits` on the vault.

## A subaccount is compromised or capital is lost

1. Pause and `deregister_subaccount` the address — MPC `OWNER`, one transaction as in the Operator case.
2. Report the loss with [the AUM correction](#deployed-aum-is-wrong), without `unpause`.
3. Unpause when the share price is right.

## A fee recipient is compromised

Replace it with `update_fee_collectors` or `update_performance_fee_collectors` — MPC `OWNER`. Fees already paid out are gone; fees still in the pool go to the new list.

## The Owner key is at risk

Hand the vault over while the key still signs:

1. MPC `OWNER`: `nominate_owner<${ASSET},${SHARE}>` with `owner_auth`, the new address and `@0x6`. Check `OwnerNominated`.
2. MPC `NEW_OWNER`, within 24 hours:

   ```sh
   sui client ptb \
     --move-call "${CORE}::vault::accept_owner<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" @0x6 \
     --sender "@${NEW_OWNER}" --serialize-unsigned-transaction > tx.b64
   ```

3. Check `OwnerAccepted` and `roles.owner` on the vault. Operators do not change.

If the Owner key is lost, no call replaces the Owner; only an upgrade could add one.

## A bug in the package

1. Pause every affected vault.
2. Publish the fix with a raised marker, switch callers and retire earlier versions ([upgrade](upgrade.md)). Retirement stops the earlier versions for every vault at once.
3. Unpause.

## A ProtocolAdmin key or the UpgradeCap is compromised

- **ProtocolAdmin:** another ProtocolAdmin revokes it with `revoke_protocol_admin`, and with `revoke_vault_creator` any VaultCreator it granted. Without a second ProtocolAdmin there is no remedy inside the contracts.
- **UpgradeCap:** its holder can publish any compatible code. Nothing in the contracts stops it. Pause the vaults and warn users.
