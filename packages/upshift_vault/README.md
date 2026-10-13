# upshift_vault

Core Sui Move package for Upshift single-asset vaults: the shared protocol Registry, roles and authorization, vault accounting, fees and withdrawal requests. Each vault's share currency comes from its own copy of the [share template](../upshift_share_template/README.md).

## Modules

| Module | Responsibility |
|---|---|
| [registry](sources/registry.move) | Shared Registry, protocol roles and version retirement. |
| [versioning](sources/versioning.move) | Minimum compatibility marker. |
| [roles](sources/roles.move) | Role membership and two-step Owner handover. |
| [auth](sources/auth.move) | Transaction-scoped `Auth<Scope, Role>` values. |
| [share_math](sources/share_math.move) | NAV, share conversion and pricing. |
| [fees](sources/fees.move) | Fee parameters, calculations and accrual state. |
| [aum_limits](sources/aum_limits.move) | Bounds on AUM reports and their 24-hour window. |
| [timelock](sources/timelock.move) | Scheduled changes. |
| [withdrawal](sources/withdrawal.move) | Withdrawal requests with escrowed shares. |
| [vault_params](sources/vault_params.move) | Vault creation inputs. |
| [vault](sources/vault.move) | Vault state, accounting and administration. |
| [coin_entry](sources/coin_entry.move) | Entry points for Coin shares. |
| [pas_entry](sources/pas_entry.move) | Entry points for PAS shares. |
| [events](sources/events.move) | Event types and emitters. |

## Coin and PAS shares

Coin and PAS shares use the same Vault, ledger, fee and withdrawal types. [Move.toml](Move.toml) pins PAS to commit `3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be`.

### Creating a Coin vault

1. Publish a copy of the [share template](../upshift_share_template/README.md) whose decimals match the deposit asset.
2. Call `share::create_share`. It shares the Currency and returns TreasuryCap and MetadataCap with zero supply.
3. In a later transaction, get `Auth<Registry, VaultCreatorRole>` from `registry::auth`, build `VaultParams`, and call `coin_entry::create_vault_and_share`.

Step 3 needs its own transaction, because a Currency shared in one transaction is not available to that transaction's later commands. Creation aborts if any share was minted in between, for a regulated share currency, and for more than 18 decimals. The share type must be one registered through the CoinRegistry, as the template's is: a currency migrated from the legacy coin API is not accepted.

Each share type has one vault, at an ID derived from the Registry ID and the share type. Coin shares transfer freely, so a Coin vault is permissionless and creation rejects allow-list inputs.

### Deposits and instant redemption

`coin_entry::deposit` and `coin_entry::redeem` take and return Coin values for the sender. The `_checked` variants also abort when the output is below the caller's minimum.

- A deposit must be within `min_deposit` and `max_deposit_amount`, and keep total assets within `deposit_cap`. Shares are priced pro-rata, at par while none are outstanding. A deposit with no shares outstanding aborts while the collectable fees exceed the vault's assets.
- While the price is above the high watermark, a deposit first settles the performance fee on the gains so far and pays it from idle capital. The new shares are priced after it, so a depositor does not pay for gains made before entering. The deposit aborts if idle capital, the deposit included, cannot pay that fee. A fee too small to pay every recipient at least one unit is left for a later settlement.
- A redemption is capped on gross assets by `max_withdrawal_amount`, is paid from idle capital, and is unavailable while a withdrawal queue is attached.
- `max_deposit_amount` and `max_withdrawal_amount` bound one call. A transaction that calls twice moves twice the cap.
- The instant-redemption fee rounds up and stays in the vault as collectable fees.
- Both abort while the vault is paused, and when they would mint or pay nothing.

### Queued withdrawals

The Owner attaches a withdrawal queue with `vault::attach_withdrawal_queue`. While it is attached, instant redemption is off and holders withdraw through requests.

1. `coin_entry::request_withdrawal` escrows shares in a `WithdrawalRequest`. Share it in the same PTB with `withdrawal::share`. The request belongs to the sender of that transaction, and each `request_id` can be used once per owner. The payout must be an account address.
2. After the cooldown and before the request expires, `vault::finalize_withdrawal` burns the shares and sends assets at the current price, without a fee, to the payout's address balance. It aborts when the amount exceeds `max_withdrawal_amount` or idle capital at that moment, so a request sized at the cap can be refused after any price rise. The request stays pending. `vault::finalize_withdrawal_checked` also aborts below a minimum payout.
3. The request owner can take the shares back at any time with `coin_entry::cancel_withdrawal`. An expired request can only be cancelled. Time spent paused counts toward its expiry and toward the finalizer's day below.

The request owner or its named finalizer may finalize; anyone may when no finalizer is named. One day after a request became eligible, anyone may finalize it, so that it cannot be kept as a standing option to leave at a chosen moment.

The Owner or an Operator can bring a request's eligibility forward to now with `vault::expedite_withdrawal` or `vault::operator_expedite_withdrawal`. The request's expiry, payout and finalizer do not change. A request that names no finalizer can be finalized by anyone as soon as it is expedited; a named finalizer keeps the timing for one day.

`vault::pause` blocks deposits, instant redemption, new requests and finalization. Cancellation stays available. Owner calls take an `Auth<Share, OwnerRole>` from `vault::auth`.

### Capital movement and AUM reports

The Owner registers capital destinations with `vault::register_subaccount`. Operator calls take an `Auth<Share, OperatorRole>` from `vault::auth`.

- `vault::operator_withdraw` sends idle capital to a registered subaccount's address balance, and `vault::operator_deposit` returns it without naming a subaccount. Neither changes total assets, and both stay available while the vault is paused.
- `vault::operator_update_aum` reports the value of the deployed capital, which moves the share price. A return above deployed AUM aborts, so a gain is reported before it is returned. No value can be reported while deployed AUM is zero: capital is deployed first.
- A report may move deployed AUM by at most the per-report bound. The reports of one 24-hour window also share a cumulative bound that starts at +10% / -5% of the deployed AUM the window opened at, moved by the capital deployed and returned since. The window is fixed, not rolling: it opens with a report and the next one opens with the first report 24 hours later, so two reports on either side of that moment each use a full bound. The Owner sets the bounds with `vault::set_aum_limits` and `vault::set_aum_cumulative_limits`. While the vault is paused, a report cannot raise deployed AUM.
- The vault tracks total deployed AUM only. A subaccount can be deregistered while capital sent to it is still deployed, and that capital can still be returned.

### Fees

Charging and collecting fees need no authorization, and stay available while the vault is paused.

- `vault::charge_management_fee` charges the annual rate on current total assets for the whole time since the last charge, up to those total assets. The fee joins the collectable fees, which are deducted from total assets. The part of a fee below one unit is carried to the next charge. Deposits, redemptions and AUM reports charge nothing, so call it after a report and before a deposit.
- `vault::charge_performance_fees` charges the gain above the high watermark once the watermark window has passed, and pays the recipients from idle capital at once. A fee that rounds to zero still moves the watermark. It does not charge the management fee first. The window limits this call only: a deposit settles the fee whenever one is owed. A deposit into a vault with no shares outstanding puts the watermark back at par.
- A performance rate above zero needs at least one recipient, at creation and when the rate is set.
- `vault::collect_fees` pays the collectable fees to the fee collectors. Idle capital is not reserved for it: it aborts while too little is idle.
- The Owner changes the performance and instant-redemption rates and both recipient lists directly. A management-fee change is scheduled with `vault::schedule_management_fee_change` and applied with `vault::execute_management_fee_change` once the vault's timelock delay has passed; the time up to then is charged at the old rate. A change not applied within 14 days of that moment expires; the Owner cancels it or schedules a new one.

Fees are sent to the recipients' address balances.

### Vault settings

The Owner changes these with an `Auth<Share, OwnerRole>`. They stay available while the vault is paused, and a call that changes nothing emits no event.

- `vault::update_limits` sets `deposit_cap`, `max_deposit_amount` and `max_withdrawal_amount`. The two per-call caps must be at least 1, at creation too. A pending request is checked against the cap in force when it is finalized.
- `vault::set_min_deposit` sets the minimum deposit.
- `vault::set_cooldown` (up to 30 days, or 0) and `vault::set_fulfillment_window` (up to 90 days, or 0 for no expiry) apply to requests made afterwards. A cooldown shorter than the interval between AUM reports lets a holder enter just before a report and leave just after it.
- `vault::update_metadata` changes the share's name, description and icon URL through the MetadataCap the vault holds. The symbol and the decimals are fixed.

## Roles and authorization

| Role | Scope | Responsibility |
|---|---|---|
| ProtocolAdminRole | Registry | Manage protocol-role assignments. Package upgrades separately require possession of UpgradeCap. |
| VaultCreatorRole | Registry | Create vaults. |
| OwnerRole | Vault's unique Share type | Configure the vault and manage Operators. |
| OperatorRole | Vault's unique Share type | Move capital, report AUM and expedite withdrawal requests. |

Arrows show who assigns each role. Creating a vault sets its Owner and initial Operators.

```mermaid
flowchart TB
    publisher([Publisher])

    subgraph registry["Registry scope: Auth#lt;Registry, Role#gt; from registry::auth"]
        admin[ProtocolAdminRole]
        creator[VaultCreatorRole]
    end

    subgraph vault["Vault scope: Auth#lt;Share, Role#gt; from vault::auth"]
        owner[OwnerRole]
        operator[OperatorRole]
        nominee([Nominee])
    end

    publisher -- publish --> admin
    admin -- grant / revoke --> admin
    admin -- grant / revoke --> creator
    creator -- create vault --> owner
    owner -- grant / revoke --> operator
    owner -- nominate --> nominee
    nominee -- "accept within 24h" --> owner
```

### Registry administration

Publishing creates one shared Registry and grants `ProtocolAdminRole` to the publisher only. Vault creation needs a separate `VaultCreatorRole` grant. Administrators grant and revoke both protocol roles; the last administrator cannot be revoked.

### Operators and Owner handover

The Owner grants and revokes the Operator role with `vault::grant_operator` and `vault::revoke_operator`. The last Operator can be revoked, and the role granted again later.

The Owner hands the vault over in two steps. `vault::nominate_owner` names a successor, who calls `vault::accept_owner` within 24 hours. A new nomination replaces a pending one, and `vault::cancel_owner_nomination` removes it. The Operator role of either address does not change.

### Authorization flow

Get `Auth<Registry, Role>` from `registry::auth`, or `Auth<Share, Role>` from `vault::auth`, and use it in the same PTB.

```mermaid
sequenceDiagram
    participant S as Sender (PTB)
    participant I as registry::auth<br/>vault::auth
    participant R as Roles
    participant F as Restricted function

    S->>I: auth#lt;Role#gt;(ctx)
    I->>I: version check
    I->>R: has_role#lt;Role#gt;(sender)
    R-->>I: true, otherwise abort ENotAuthorized
    I-->>S: Auth#lt;Scope, Role#gt;
    S->>F: call(&Auth#lt;Scope, Role#gt;, ...)
    Note over S,F: Auth has only drop, so it cannot outlive the transaction
```

`Auth` records membership at issuance, so revoking a role does not invalidate a value already issued in that transaction.

`auth` checks only the sender of the transaction. Keep role addresses for that purpose alone, and do not pass the vault or the Registry to another package in a transaction a role holder signs.

## Upgrade package

Each published version carries a compatibility marker, `versioning::breaking_version!()`. The Registry stores the minimum marker that may run. Authorization, role changes, vault creation and every vault operation that changes state check it, including cancellation. So do the reads that apply the pricing rules: `vault::total_assets`, `vault::share_price` and the previews. Plain reads do not.

Run the following commands from the repository root, using the intended client configuration:

1. If earlier code must stop running, increase the marker in [sources/versioning.move](sources/versioning.move). Otherwise leave it, and both packages keep working.
2. Upgrade the package with its UpgradeCap.

   ```sh
   sui client upgrade --upgrade-capability <UPGRADE_CAP_ID> packages/upshift_vault
   ```

3. If the marker was increased, call `retire_older_versions` on the **new** package right after the upgrade. Earlier code keeps running until this call and aborts with `EVersionRetired` after it.

   ```sh
   sui client call --package <NEW_PACKAGE_ID> --module registry \
     --function retire_older_versions --args <REGISTRY_ID>
   ```

For example, raising the marker from 1 to 2:

| Point in time | Registry minimum | Earlier package (marker 1) | New package (marker 2) |
|---|---|---|---|
| After initial publication | 1 | runs | — |
| After the upgrade with marker 2 | 1 | runs | runs |
| After retirement through the new package | 2 | aborts | runs |

Changing the source marker alone does not update Registry. The call in step 3 writes its new minimum.

`retire_older_versions` takes no version, capability or authorization, and anyone may call it: publishing a package with a higher marker is the authorization. It raises the minimum to the marker of the package being called, so that package always stays valid. The minimum never decreases, and a retired version cannot be enabled again.

- Anyone can retire earlier code once a higher marker is published. Switch front ends to the new package ID at upgrade time.
- The newest version cannot be stopped on its own. Fix it with another upgrade; vault pause is the control for user operations.
- Registry neither stores nor checks UpgradeCap; custody stays with its holder.

## Build and test

Use the Sui CLI and run these commands from the repository root:

```sh
sui move --warnings-are-errors build --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_vault --build-env testnet
```

[tests/](tests/) contains the Move unit tests. External-package checks and local-network tests are described in [scripts/README.md](../../scripts/README.md).
