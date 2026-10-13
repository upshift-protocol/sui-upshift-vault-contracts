# upshift_vault

Core Sui Move package for Upshift single-asset vaults. Each vault's share currency comes from its own copy of the [share template](../upshift_share_template/README.md).

## Overview

### Where assets and shares sit

```mermaid
%%{init: {"htmlLabels": false, "flowchart": {"htmlLabels": false}}}%%
flowchart TB
    registry["Registry (shared object)<br/>protocol roles,<br/>minimum version"]
    wallet(["Holder's wallet<br/>asset Coin"])

    subgraph shares["Shares"]
        coin(["Coin vault<br/>share Coin in a wallet"])
        account(["PAS vault<br/>share balance in the<br/>holder's PAS Account"])
    end

    subgraph vault["Vault (shared object)"]
        idle["idle assets"]
        caps["TreasuryCap, MetadataCap<br/>PAS vault: PolicyCap, allow-list"]
    end

    request["WithdrawalRequest<br/>(shared object)<br/>escrowed shares"]
    seized(["Owner's PAS Account"])
    subaccount(["Subaccount<br/>address balance,<br/>counted as deployed AUM"])
    payout(["Payout address balance"])
    recipients(["Fee recipients'<br/>address balances"])

    registry -. "one vault per share type" .-> vault
    wallet <-- "deposit, redeem" --> idle
    caps -- "mint, burn" --> shares
    shares <-- "request, cancel" --> request
    account -. "seizure by the Owner" .-> seized
    request -. "seizure (PAS vault)" .-> seized
    idle <-- "operator_withdraw,<br/>operator_deposit" --> subaccount
    idle -- "finalize" --> payout
    idle -- "fees" --> recipients
```

### From deposit to withdrawal

```mermaid
%%{init: {"htmlLabels": false, "flowchart": {"htmlLabels": false}}}%%
flowchart TD
    start(["Holder with the asset"]) --> deposit["Deposit<br/>deposit in coin_entry<br/>or pas_entry"]
    deposit --> hold(["Holds shares<br/>Coin vault: in the wallet<br/>PAS vault: in a PAS Account"])
    hold -- "PAS vault" --> transfer["Transfer to another holder<br/>pas_entry::<br/>approve_transfer"]
    transfer --> hold
    hold --> queue{"Queue<br/>attached?"}
    queue -- no --> redeem["Instant redemption<br/>redeem in coin_entry<br/>or pas_entry"]
    redeem --> paid(["Asset Coin,<br/>net of the instant fee"])
    queue -- yes --> request["Withdrawal request<br/>request_withdrawal in<br/>coin_entry or pas_entry"]
    request --> escrow(["Shares escrowed<br/>in the request"])
    escrow -- "after the cooldown,<br/>before expiry" --> finalize["Finalize<br/>vault::finalize_withdrawal"]
    finalize --> payout(["Assets sent to the<br/>payout address, no fee"])
    escrow -- "any time" --> cancel["Cancel<br/>cancel_withdrawal in<br/>coin_entry or pas_entry"]
    cancel --> hold
```

In a PAS vault every address involved must be on the vault's allow-list.

### Life of a withdrawal request

```mermaid
%%{init: {"htmlLabels": false, "flowchart": {"htmlLabels": false}}}%%
stateDiagram-v2
    direction LR
    state "In cooldown" as Cooling
    state "Can be finalized" as Eligible
    state "Expired" as Expired

    [*] --> Cooling: request
    Cooling --> Eligible: cooldown ends
    Cooling --> Eligible: expedited
    Eligible --> Expired: window ends
    Eligible --> [*]: finalize
    Cooling --> [*]: cancel
    Eligible --> [*]: cancel
    Expired --> [*]: cancel
```

## Rules

### Creating a Coin vault

1. Publish a copy of the [share template](../upshift_share_template/README.md) whose decimals match the asset.
2. Call `share::create_share`.
3. In a later transaction, call `coin_entry::create_vault_and_share` with `Auth<Registry, VaultCreatorRole>` and `VaultParams`.

Creation aborts for shares already minted, a regulated share currency, more than 18 decimals, and allow-list inputs. The share type must be registered through the CoinRegistry, as the template's is.

### Deposits and redemption

- Limits: `min_deposit`, `max_deposit_amount` and `deposit_cap` on deposits, `max_withdrawal_amount` on gross withdrawals. The two maximums bound one call, not a transaction.
- Shares are priced pro-rata, at par while none are outstanding. The `_checked` variants abort below the caller's minimum output.
- While the price is above the high watermark, a deposit first settles the performance fee from idle capital. It aborts if idle capital, the deposit included, cannot pay it.
- A deposit into a vault with no shares puts the watermark back at par. It aborts while collectable fees exceed the vault's assets.
- Redemptions and finalizations are paid from idle capital only.

### Queued withdrawals

- A request belongs to the sender of the transaction, who shares it in the same PTB with `withdrawal::share`. A `request_id` can be used once per owner. The payout must be an account address.
- A request pays at the share price of the moment it is finalized. Above `max_withdrawal_amount` or idle capital, finalization aborts and the request stays pending. `vault::finalize_withdrawal_checked` adds a minimum payout.
- The owner or the named finalizer may finalize; anyone may when none is named, and for any request one day after it became eligible.
- The Owner or an Operator expedites a request with `vault::expedite_withdrawal` or `vault::operator_expedite_withdrawal`.
- `vault::pause` blocks deposits, redemption, new requests and finalization, not cancellation. Paused time counts toward expiry and the finalizer's day.

### Capital and AUM reports

- Capital goes only to subaccounts the Owner registered. A return cannot exceed deployed AUM, so a gain is reported first.
- No value can be reported while deployed AUM is zero.
- A report is bounded twice: per report, and per fixed 24-hour window (+10% / -5% by default of the deployed AUM at its start, adjusted for capital moved since).
- While paused, a report cannot raise deployed AUM. Capital movements stay available.

### Fees

Anyone may charge and collect, also while paused. Fees go to the recipients' address balances.

- **Management**: `vault::charge_management_fee` charges the annual rate on current total assets since the last charge. Call it before a deposit. A rate change is scheduled, waits for the timelock delay and expires 14 days later.
- **Performance**: `vault::charge_performance_fees` charges the gain above the high watermark once per watermark window, from idle capital. A rate above zero needs a recipient.
- **Instant redemption**: rounds up and joins the collectable fees.
- `vault::collect_fees` pays the collectable fees and aborts while too little is idle.

### Settings

The Owner sets these, also while paused. A call that changes nothing emits no event.

| Call | Sets |
|---|---|
| `update_limits` | `deposit_cap` and the two per-call maximums (at least 1) |
| `set_min_deposit` | Minimum deposit |
| `set_cooldown`, `set_fulfillment_window` | Up to 30 and 90 days, for requests made afterwards. `0` means no wait and no expiry |
| `set_aum_limits`, `set_aum_cumulative_limits` | Report bounds |
| `update_metadata` | Share name, description and icon |

A cooldown shorter than the interval between AUM reports lets a holder enter just before a report and leave just after it.

## Roles and authorization

| Role | Scope | Responsibility |
|---|---|---|
| ProtocolAdminRole | Registry | Manage protocol roles. Upgrades need the UpgradeCap. |
| VaultCreatorRole | Registry | Create vaults. |
| OwnerRole | Vault's Share type | Configure the vault and manage Operators. |
| OperatorRole | Vault's Share type | Move capital, report AUM and expedite withdrawal requests. |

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

- The last ProtocolAdmin cannot be revoked. The last Operator can.
- A new nomination replaces a pending one. A handover changes no Operator.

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

- `Auth` records membership at issuance: a role revoked later in the same transaction still passes.
- `auth` checks only the sender. Do not pass the vault or the Registry to another package in a transaction a role holder signs.

## Upgrade

Each version carries a marker, `versioning::breaking_version!()`, and the Registry stores the minimum that may run. Every call that changes state checks it, and so do the price reads (`vault::total_assets`, `vault::share_price` and the previews).

1. To stop earlier code, raise the marker in [sources/versioning.move](sources/versioning.move).
2. Upgrade with the UpgradeCap.

   ```sh
   sui client upgrade --upgrade-capability <UPGRADE_CAP_ID> packages/upshift_vault
   ```

3. If the marker was raised, call `retire_older_versions` on the **new** package.

   ```sh
   sui client call --package <NEW_PACKAGE_ID> --module registry \
     --function retire_older_versions --args <REGISTRY_ID>
   ```

| Point in time | Registry minimum | Earlier package (marker 1) | New package (marker 2) |
|---|---|---|---|
| After initial publication | 1 | runs | — |
| After the upgrade with marker 2 | 1 | runs | runs |
| After retirement through the new package | 2 | aborts | runs |

- Anyone may call `retire_older_versions`. It raises the minimum to the marker of the package called and never lowers it.
- Earlier code runs until that call, so switch front ends to the new package ID at upgrade time.
- The newest version cannot be stopped on its own. Fix it with another upgrade; pause is the control for user operations.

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

## Build and test

Run from the repository root. [Move.toml](Move.toml) pins PAS to commit `3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be`.

```sh
sui move --warnings-are-errors build --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_vault --build-env testnet
```

External-package checks and local-network tests are described in [scripts/README.md](../../scripts/README.md).
