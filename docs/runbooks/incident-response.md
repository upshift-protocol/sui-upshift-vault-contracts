# Incident response

The contracts have no emergency withdrawal and no protocol-wide pause. Each vault is contained by its own Owner or Pauser, and code is fixed by an upgrade. Only a vault's Owner or a Pauser can pause it; no protocol role can. Only the Owner can unpause.

## Detection and alerting

- Blockaid monitors each vault. Each incident goes by webhook to our alert pipeline, which posts to Slack and pages the on-call through AllQuiet, with SMS as fallback.
- Critical monitors (UPS-C11, UPS-C13, contract exploited) trigger an automated pause from the Blockaid response wallet, which holds PauserRole ([a Pauser pauses](#a-pauser-pauses-pauser)). High monitors (UPS-C03, C06, C07, C12, C14) page the on-call.
- The automated pause goes live once Blockaid supports PTB responses, since `auth` and `pause` must run in one PTB. Until then, the on-call pauses manually within the SLA.
- Automation can only pause. Role grants, subaccount registration and parameter changes are executed by the vault's Owner. Upgrades are executed by `ADMIN`, the holder of the UpgradeCap. Both are MPC wallets with a 2-of-3 approval policy.

## On call and escalation

- A 24/7 rotation across Asia, EU and US. Each person on the rotation can execute a pause.
- P0 and P1 alerts are acknowledged within 5 minutes. Unacknowledged, they escalate from Tier 1 to Tier 2 after 5 minutes, then to Tier 3 after a further 5 minutes. A P0 also pages the cofounders.
- Each P0 gets a war room: a dedicated Slack channel and a Google Meet bridge.

## P0 sequence

| From the alert | Action                                                                                                                                              |
| -------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| T+0            | Alert and page; automated pause where live                                                                                                          |
| T+5 min        | Acknowledged                                                                                                                                        |
| T+10 min       | Triaged, incident lead assigned, war room open                                                                                                      |
| T+30 min       | Vault paused on-chain ([step 1](#1-pause-owner)); Mysten / Sui security team notified                                                               |
| In parallel    | Stop operator withdrawals, have the Curator unwind positions and return capital to the vault, revoke compromised roles ([step 3](#3-fix-the-cause)) |
| T+1 h          | Depositors notified                                                                                                                                 |
| T+2 h          | Assessment                                                                                                                                          |
| T+72 h         | Public disclosure                                                                                                                                   |
| T+14 days      | Post-mortem published                                                                                                                               |

## Communication

| Who                                                                                                        | When                                |
| ---------------------------------------------------------------------------------------------------------- | ----------------------------------- |
| Mysten / Sui security team, in the shared Slack channel with the Upshift team                              | P0 within 30 min, P1 within 2 h     |
| Depositors and partners                                                                                    | 1 h after the incident is confirmed |
| Public disclosure, for an incident that materially affects user funds, protocol solvency or access control | Within 72 h                         |
| [Post-mortem](../security/postmortem-template.md), published for the same incidents                        | Within 14 days                      |

## Before you start

- [ ] `OWNER` can sign: its key is in the client's keystore, or its wallet can sign ([signing](README.md#signing)). Keep each Owner's signing path ready before any incident.

At the repository root, set up the shell for the affected vault:

```sh
source docs/runbooks/functions.sh
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
SYMBOL=UPUSDC                     # the share symbol of the vault
load_ids "${SYMBOL}"              # sets and prints the IDs its records hold
OWNER=0x...                       # roles "${VAULT}" prints the current Owner
```

## 1. Pause (`OWNER`)

Do this first, for each affected vault.

```sh
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::pause<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

Anyone can congest the Registry or a vault with transactions of their own, and a pause at the reference gas price is then deferred and finally cancelled. If `result.json` shows the pause cancelled for congestion, build it again with `--gas-price` added to `build_tx`, well above the reference price that `dry-run.txt` shows, such as 20 times it.

When an Operator key is compromised, pause and revoke it in one transaction instead, so that it can do nothing in between:

```sh
COMPROMISED=0x...                 # the address of the Operator
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::pause<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth \
  --move-call "${CORE}::vault::revoke_operator<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${COMPROMISED}"
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

### A Pauser pauses (`PAUSER`)

A Pauser, such as an alerting system, pauses with its own role in `pause`'s third type argument. It cannot unpause or revoke, so the Owner continues from step 2.

```sh
PAUSER=0x...                      # the address with PauserRole
build_tx PAUSER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::PauserRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign pauser_auth \
  --move-call "${CORE}::vault::pause<${ASSET},${SHARE},${ORIGINAL}::roles::PauserRole>" \
    "@${VAULT}" "@${REGISTRY}" pauser_auth
SIGNATURE=$(sign_tx PAUSER)
execute_and_record result.json "${SIGNATURE}"
```

Check `Paused`, and `RoleRevoked` for a revocation. A pause blocks deposits, instant redemptions, new requests and finalization. Cancellation, share transfers, fees, the Owner's settings, capital movement and reports that do not raise AUM continue. When deployed AUM may be wrong, stop the keeper's performance-fee charge as well: it runs while paused, and a fee on a false gain is paid out to the recipients and raises the watermark.

## 2. Find what changed

Look for `RoleGranted`, `RoleRevoked`, `OwnerNominated`, `AumUpdated`, `OperatorWithdrew`, `SubaccountRegistered`, `ConfigUpdated`, `ChangeScheduled` and `MinVersionRaised` events, and any upgrade of the package. Public full nodes prune old events, so search them through an RPC provider with archival access. What is pending now is read from the vault instead: `settings "${VAULT}"` shows a scheduled management fee rate, and `roles "${VAULT}"` a nominated Owner.

## 3. Fix the cause

**An Operator key is compromised.** Step 1 revoked it; after a Pauser's pause, send [step 1](#1-pause-owner)'s pause-and-revoke transaction now. An Operator can send idle capital only to registered subaccounts, report AUM within the bounds, return capital and bring requests forward. It cannot send capital to its own address, but it can gain from its own reports: report deployed AUM down, deposit, report it back up and exit, all in one transaction and with its own request brought forward ([capital and AUM reports](../../packages/upshift_vault/README.md#capital-and-aum-reports)). Deployed AUM is then right again while the holders have lost value. Review its `AumUpdated` and `OperatorWithdrew` events since the compromise, and the `Deposited`, `Redeemed`, `WithdrawalExpedited` and `WithdrawalFinalized` events in and around the transactions of its reports; if deployed AUM is wrong, [correct it](#4-correct-deployed-aum-owner). Raising AUM back after a markdown also raises the value of the shares bought during it: a Coin vault cannot take them back, and a PAS vault's Owner can [seize them](#6-seize-shares-owner). Grant a new Operator with `grant_operator` ([settings](settings.md#change-settings-owner)).

**A Pauser key is compromised.** It can only pause. `revoke_pauser` the address ([settings](settings.md#change-settings-owner)), then [reopen](#5-reopen-owner).

**A subaccount is compromised or capital is lost.** `deregister_subaccount` the address ([settings](settings.md#change-settings-owner)); capital already there stays in deployed AUM. Then [correct deployed AUM](#4-correct-deployed-aum-owner) for the loss.

**A fee recipient is compromised.** Replace it as in [fee recipients](settings.md#fee-recipients-owner), without the collection that pays the current recipients. Fees already paid out are gone; fees still in the pool go to the new list.

**The Owner key is at risk.** [Hand the vault over](settings.md#hand-over-the-vault) while the key still signs. A management fee rate scheduled by someone else survives the handover: if `settings "${VAULT}"` shows such a rate in `fees.pending_management_fee`, add `--move-call "${CORE}::vault::cancel_management_fee_change<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" owner_auth` to the nomination. Until the new Owner accepts, the old key can schedule a rate again, so the new Owner then checks `settings` and [cancels](settings.md#management-fee-rate-owner) any rate it did not schedule. If the Owner key is lost, no call replaces the Owner; only an upgrade could add one.

**A bug in the package.** Publish the fix with a raised marker, switch callers and retire earlier versions ([upgrade](upgrade.md)). Retirement stops the earlier versions for every vault at once.

**A ProtocolAdmin key is compromised.** Another ProtocolAdmin revokes it with `revoke_protocol_admin`, and with `revoke_vault_creator` any VaultCreator it granted ([protocol roles](settings.md#protocol-roles-admin)). Without a second ProtocolAdmin there is no remedy inside the contracts.

**The UpgradeCap is compromised.** Its holder can publish any compatible code, and nothing in the contracts stops it. Keep the vaults paused and warn users.

## 4. Correct deployed AUM (`OWNER`)

Only when deployed AUM is wrong. While the vault is paused, no report may raise deployed AUM, and the bounds may be narrower than the error. The Owner therefore corrects AUM and reopens in one transaction. It holds OperatorRole only inside that transaction, unless it held the role before, so no second signer is needed and no one trades at the wrong price in between. The block reads the current bounds first and restores them.

```sh
CORRECT_AUM=...                   # the value of all the capital at the subaccounts
read -r INCREASE_BPS DECREASE_BPS CUMULATIVE_INCREASE_BPS CUMULATIVE_DECREASE_BPS < <(sui client object "${VAULT}" --json \
  | jq -r '.content.aum_limits | "\(.increase_bps) \(.decrease_bps) \(.cumulative_increase_bps) \(.cumulative_decrease_bps)"')
REVOKE=(--move-call "${CORE}::vault::revoke_operator<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" owner_auth "@${OWNER}")
HELD=$(roles "${VAULT}" | jq '.owner as $owner | any(.roles.OperatorRole[]?; . == $owner)')
case "${HELD}" in true) REVOKE=() ;; false) ;; *) REVOKE=("") ;; esac
AUM=$(sui client object "${VAULT}" --json | jq -er '.content.deployed_aum')
case "${AUM}" in "" | *[!0-9]*) RAISE=("") ;; *) RAISE=() ;; esac
while [ "${AUM:-0}" -gt 0 ] && [ "$((AUM * 2))" -lt "${CORRECT_AUM}" ]; do AUM=$((AUM * 2)); RAISE+=( \
  --move-call "${CORE}::vault::set_aum_cumulative_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 10000 10000 \
  --move-call "${CORE}::vault::operator_update_aum<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "${AUM}" @0x6); done
build_tx OWNER ptb \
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
  "${RAISE[@]}" \
  --move-call "${CORE}::vault::set_aum_cumulative_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth 10000 10000 \
  --move-call "${CORE}::vault::operator_update_aum<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" operator_auth "${CORRECT_AUM}" @0x6 \
  --move-call "${CORE}::vault::set_aum_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "${INCREASE_BPS}" "${DECREASE_BPS}" \
  --move-call "${CORE}::vault::set_aum_cumulative_limits<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "${CUMULATIVE_INCREASE_BPS}" "${CUMULATIVE_DECREASE_BPS}" \
  "${REVOKE[@]}"
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
settings "${VAULT}"
```

- `REVOKE` takes OperatorRole back from `OWNER` at the end, unless `roles` shows that the vault's Owner held the role before. If `roles` fails, `REVOKE` is an empty argument and `build_tx` refuses it.
- At 10,000 bps a report can at most double deployed AUM. For a larger correction, `RAISE` holds a report for each doubling before the last, each after setting the cumulative limits, which closes the window. If the vault's deployed AUM cannot be read, `RAISE` is an empty argument and `build_tx` refuses it.
- No report can start from zero: with deployed AUM at 0, the simulation aborts with `EReportFromZero`. A new Operator first [sends some idle capital to a subaccount](operations.md#send-capital-to-a-subaccount-operator), and the block then raises AUM from there; `CORRECT_AUM` includes what it sent.
- To lower AUM and stay paused, drop the `unpause` call.
- Check that the last `AumUpdated` has `new_deployed_aum` = `CORRECT_AUM`, then `paused` and `aum_limits` in the settings.

## 5. Reopen (`OWNER`)

When the cause is fixed and the share price is right. The AUM correction has reopened the vault already, unless its `unpause` was dropped.

```sh
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::vault::unpause<${ASSET},${SHARE}>" "@${VAULT}" "@${REGISTRY}" owner_auth
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

Check `Unpaused`.

## 6. Seize shares (`OWNER`)

For a PAS vault, when a holder must lose its shares, such as a sanctioned or compromised one. The shares go to the Owner's own PAS account and are never burned; the holder's allocation and used amount stay as they are.

**De-list first.** A holder with allocation 0 bps cannot transfer, redeem, request, finalize or cancel, so its shares stay where they are ([list](settings.md#list-an-address-and-its-deposit-allocation-owner)). Its shares in a pending request are held by the vault until seized.

Set the PAS package, the Policy and the Owner's account. If `OWNER` has no PAS account yet, the second block creates one. The Namespace names PAS's UpgradeCap, which holds the latest PAS package: calls through it keep working after PAS blocks an earlier version.

```sh
PAS_NAMESPACE=0x...               # the PAS Namespace of the network (README, Variables)
PAS_UPGRADE_CAP=$(sui client object "${PAS_NAMESPACE}" --json | jq -er '.content.upgrade_cap_id')
PAS=$(sui client object "${PAS_UPGRADE_CAP}" --json | jq -er '.content.package')
POLICY=$(emitted ::events::PasVaultCreated policy_id "deployments/${NETWORK}/vaults/${SYMBOL}/create-vault.json")
```

```sh
build_tx OWNER ptb --move-call "${PAS}::account::create_and_share" "@${PAS_NAMESPACE}" "@${OWNER}"
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
OWNER_ACCOUNT=$(created ::account::Account result.json)
```

With an account already, set `OWNER_ACCOUNT` to its object ID instead.

**From an account.** The clawback request is created from the holder's account and resolved by the vault in the same transaction:

```sh
HOLDER_ACCOUNT=0x...              # the PAS Account object of the holder, see below
SHARES=1000000                    # share base units to take
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${PAS}::account::clawback_balance<${SHARE}>" "@${HOLDER_ACCOUNT}" "${SHARES}" \
  --assign clawback \
  --move-call "${CORE}::pas_entry::clawback<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${POLICY}" clawback "@${OWNER_ACCOUNT}"
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

The holder's Account ID is derived from the holder's address: `${PAS}::namespace::account_address(@${PAS_NAMESPACE}, holder)` returns it. Or open the holder's deposit transaction in an explorer and take the shared `Account` among its input objects.

**From a pending request**, expired or not, whether its owner is listed or not:

```sh
REQUEST=0x...                     # the shared WithdrawalRequest object of the request to seize
build_tx OWNER ptb \
  --move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::OwnerRole>" \
    "@${VAULT}" "@${REGISTRY}" \
  --assign owner_auth \
  --move-call "${CORE}::pas_entry::seize_request<${ASSET},${SHARE}>" \
    "@${VAULT}" "@${REGISTRY}" owner_auth "@${REQUEST}" "@${OWNER_ACCOUNT}"
SIGNATURE=$(sign_tx OWNER)
execute_and_record result.json "${SIGNATURE}"
```

Check `SharesSeized`: `from`, `shares`, and `request_id`, which is empty for a clawback. To pay the seized shares out, `OWNER` must be listed too, like any holder.
