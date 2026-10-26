# upshift_vault

Core Sui Move package for Upshift single-asset vaults. Each vault's share currency comes from its own copy of the [share template](../upshift_share_template/README.md).

## Architecture: where assets and shares are held

Rounded shapes are balances held by an address; the others are shared objects. Each arrow is a call that moves assets or shares.

```mermaid
%%{init: {"htmlLabels": false, "flowchart": {"htmlLabels": false, "wrappingWidth": 400}}}%%
flowchart TB
    registry["Registry"]
    wallet(["Holder's wallet<br/>(asset Coin)"])
    shares(["Holder's wallet<br/>(share Coin)"])

    subgraph vault["Vault"]
        idle["idle assets"]
        caps["TreasuryCap<br/>MetadataCap"]
    end

    request["Withdrawal<br/>request"]
    subaccount(["Subaccount<br/>(deployed AUM)"])
    payout(["Payout address"])
    recipients(["Fee recipients"])

    registry -- "one vault per share type" --- vault
    wallet <-- "deposit, redeem" --> idle
    caps -- "mint, burn" --> shares
    shares <-- "request, cancel" --> request
    idle <-- "operator_withdraw,<br/>operator_deposit" --> subaccount
    idle -- "finalize" --> payout
    idle -- "fees" --> recipients
```

## Ledger: what each call changes

- **Idle capital**: assets held in the vault. Every payout comes from it.
- **Deployed AUM**: the value of the capital sent to subaccounts, as an Operator last reported it.
- **Collectable fees**: management and instant-redemption fees charged and awaiting collection.
- **Total assets**: idle capital + deployed AUM − collectable fees, never below zero.
- **Share price**: total assets divided by the shares outstanding, escrowed shares included. Par while none are outstanding.

| Call                      | Caller                                        | Idle capital | Deployed AUM     | Collectable fees | Share price           |
| ------------------------- | --------------------------------------------- | ------------ | ---------------- | ---------------- | --------------------- |
| Deposit                   | anyone                                        | + assets     |                  |                  | unchanged             |
| Instant redemption        | holder                                        | − net payout |                  | + fee            | unchanged             |
| Finalize                  | see [Queued withdrawals](#queued-withdrawals) | − payout     |                  |                  | unchanged             |
| `operator_withdraw`       | Operator                                      | − amount     | + amount         |                  | unchanged             |
| `operator_deposit`        | Operator                                      | + amount     | − amount         |                  | unchanged             |
| `operator_update_aum`     | Operator                                      |              | = reported value |                  | moves with the report |
| `charge_management_fee`   | anyone                                        |              |                  | + fee            | falls by the fee      |
| `charge_performance_fees` | anyone                                        | − fee        |                  |                  | falls by the fee      |
| `collect_fees`            | anyone                                        | − collected  |                  | − collected      | unchanged             |

- Conversions round in the vault's favor, so "unchanged" means never lower for the other holders.
- A request and a cancellation move shares only.
- Collectable fees are not set aside inside idle capital. Fee payouts, redemptions and finalizations draw on the same idle capital, in the order they are called.

## User flow: from deposit to withdrawal

The Owner decides whether a withdrawal queue is attached.

```mermaid
%%{init: {"htmlLabels": false, "flowchart": {"htmlLabels": false, "wrappingWidth": 400}}}%%
flowchart TD
    start(["Holds the asset"]) --> deposit["Deposit"]
    deposit --> hold(["Holds shares"])
    hold --> queue{"Queue<br/>attached?"}
    queue -- no --> redeem["Instant<br/>redemption"]
    redeem --> paid(["Asset Coin,<br/>net of the fee"])
    queue -- yes --> request["Withdrawal<br/>request"]
    request --> escrow(["Shares<br/>escrowed"])
    escrow -- "after the cooldown,<br/>before expiry" --> finalize["Finalize"]
    finalize --> payout(["Assets at the<br/>payout address,<br/>no fee"])
    escrow -- "any time" --> cancel["Cancel"]
    cancel --> hold
```

| Step               | Call                             | Takes                                                      | Returns                                                |
| ------------------ | -------------------------------- | ---------------------------------------------------------- | ------------------------------------------------------ |
| Deposit            | `coin_entry::deposit`            | asset Coin                                                 | share Coin                                             |
| Instant redemption | `coin_entry::redeem`             | share Coin                                                 | asset Coin, net of the fee                             |
| Withdrawal request | `coin_entry::request_withdrawal` | share Coin, request ID, payout address, optional finalizer | the request, to share in the same PTB                  |
| Finalize           | `vault::finalize_withdrawal`     | the request                                                | nothing: the assets go to the payout's address balance |
| Cancel             | `coin_entry::cancel_withdrawal`  | the request                                                | share Coin                                             |

## Withdrawal request lifecycle

A request can be finalized after its cooldown and until its window ends. It can be cancelled at any time.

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

### Creating a vault

1. Publish a copy of the [share template](../upshift_share_template/README.md) whose decimals match the asset.
2. Call its `create_share`.
3. In a later transaction, call `coin_entry::create_vault_and_share` with `Auth<Registry, VaultCreatorRole>` and `VaultParams`.

Creation aborts for shares already minted, a regulated share currency and more than 18 decimals. The share type must be registered through the CoinRegistry, as the template's is. The commands are in the [vault creation runbook](../../docs/runbooks/create-vault.md).

### Deposits and redemption

- Limits: `min_deposit`, `max_deposit_amount` and `deposit_cap` on deposits, `max_withdrawal_amount` on gross withdrawals. The two maximums bound one call, not a transaction.
- Shares are priced pro-rata, at par while none are outstanding. The `_checked` variants abort below the caller's minimum output.
- A deposit does not charge the performance fee, so a depositor above the high watermark shares the next charge.
- A deposit into a vault with no shares puts the watermark back at par. It aborts while collectable fees exceed the vault's assets.
- Redemptions and finalizations are paid from idle capital only.

### Queued withdrawals

- A request belongs to the sender of the transaction, who shares it in the same PTB with `withdrawal::share`. A `request_id` can be used once per owner. The payout must be an account address.
- A request pays at the share price of the moment it is finalized. Above `max_withdrawal_amount` or idle capital, finalization aborts and the request stays pending. `vault::finalize_withdrawal_checked` adds a minimum payout.
- The owner or the named finalizer may finalize; anyone may when none is named, and for any request one day after it became eligible.
- The Owner or an Operator expedites a request with `vault::expedite_withdrawal` or `vault::operator_expedite_withdrawal`.
- `vault::pause` (Owner or Pauser) blocks deposits, redemption, new requests and finalization, not cancellation. Paused time counts toward expiry and the finalizer's day.

### Capital and AUM reports

```mermaid
sequenceDiagram
    actor O as Owner
    actor Op as Operator
    participant V as Vault
    participant S as Subaccount

    O->>V: register_subaccount
    Op->>V: operator_withdraw
    V->>S: idle capital, to the address balance
    Op->>V: operator_update_aum
    S-->>Op: capital, sent back as a Coin
    Op->>V: operator_deposit
```

- Capital goes only to subaccounts the Owner registered. A return cannot exceed deployed AUM, so a gain is reported first.
- The vault cannot pull capital back. Whoever controls the subaccount sends it to an Operator, who returns it with `operator_deposit`. A return names no subaccount.
- A subaccount can be deregistered while capital is out. That capital stays in deployed AUM and can still be returned.
- No value can be reported while deployed AUM is zero.
- A report is bounded twice: per report, and per fixed 24-hour window (+10% / -5% by default of the deployed AUM at its start, adjusted for capital moved since).
- While paused, a report cannot raise deployed AUM. Capital movements stay available.

### Fees

Anyone may charge and collect, also while paused. Fees go to the recipients' address balances.

- **Management**: `vault::charge_management_fee` charges the annual rate on current total assets since the last charge. Call it before a deposit. A rate change is scheduled, waits for the timelock delay and expires 14 days later. Scheduling again replaces it. Applying it first charges the fee so far at the old rate.
- **Performance**: `vault::charge_performance_fees` charges the gain above the high watermark once per watermark window, from idle capital. A rate above zero needs a recipient. A rate change applies at once, also to gains not yet charged.
- **Instant redemption**: rounds up and joins the collectable fees.
- `vault::collect_fees` pays the collectable fees and aborts while too little is idle.
- Recipient lists split a fee in millionths totalling 1,000,000. A replacement list cannot be empty or name the vault or the Registry.

### Settings

The Owner sets these, also while paused. A call that changes nothing emits no event, except `set_aum_cumulative_limits`.

| Call                                                 | Sets                                                                                |
| ---------------------------------------------------- | ----------------------------------------------------------------------------------- |
| `update_limits`                                      | `deposit_cap` and the two per-call maximums (at least 1)                            |
| `set_min_deposit`                                    | Minimum deposit, not checked against the maximum                                    |
| `set_cooldown`, `set_fulfillment_window`             | Up to 30 and 90 days, for requests made afterwards. `0` means no wait and no expiry |
| `set_aum_limits`, `set_aum_cumulative_limits`        | Report bounds. Setting the cumulative bounds closes the 24-hour window              |
| `attach_withdrawal_queue`, `detach_withdrawal_queue` | Queued requests or instant redemption. Detaching keeps pending requests             |
| `update_metadata`                                    | Share name, description and icon                                                    |

A cooldown shorter than the interval between AUM reports lets a holder enter just before a report and leave just after it.

### PAS vaults

A PAS vault keeps its shares in Permissioned Asset Standard accounts. `coin_entry` rejects it; the entry points are in `pas_entry`. Only listed addresses may use it: the Owner lists an address with `set_allowed`, as basis points of `deposit_cap` (0 to 10,000, 0 delists).

```mermaid
%%{init: {"htmlLabels": false, "flowchart": {"htmlLabels": false}}}%%
flowchart LR
    wallet(["Holder's wallet<br/>(asset Coin)"]) -- "deposit" --> account(["PAS account<br/>(shares)"])
    account -- "unlock, then redeem" --> wallet
    account -- "unlock, then request_withdrawal" --> request["Withdrawal<br/>request"]
    request -- "cancel_withdrawal,<br/>cancel_withdrawal_as_object" --> account
    account <-- "PAS send,<br/>approve_transfer" --> other(["Listed holder's<br/>PAS account"])
    account -- "clawback, seize_request" --> owner(["Owner's<br/>PAS account"])
```

Shares leave an account only through a PAS request. The request resolves only with the approval that the vault's Policy requires for its kind, and only `pas_entry` makes those approvals. A deposit needs no request: its shares go straight into the receiver's account.

```mermaid
sequenceDiagram
    actor H as Holder, or the Owner
    participant A as Holder's PAS account
    participant P as pas_entry
    participant PAS as PAS Policy
    participant V as Vault

    alt transfer to a listed holder
        H->>A: send_balance
        A-->>H: send request
        H->>P: approve_transfer, added by the wallet from the vault's template
        P-->>H: approval, if the sender and the recipient are listed
        H->>PAS: resolve_balance
        PAS->>PAS: the shares reach the recipient's account
    else redeem or request a withdrawal
        H->>A: unlock_balance
        A-->>H: unlock request
        H->>P: redeem or request_withdrawal
        P->>PAS: approve and resolve
        PAS-->>P: the shares
        P->>V: burn them, or escrow them in a request
    else clawback by the Owner
        H->>A: clawback_balance
        A-->>H: clawback request
        H->>P: clawback, with the Owner's Auth
        P->>PAS: approve and resolve
        PAS-->>P: the shares
        P->>P: put them into the Owner's account
    end
    Note over H,V: each request is made, approved and resolved in one PTB
```

| Call                                               | Caller        | Effect                                                                                                                          |
| -------------------------------------------------- | ------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| `create_vault`, `create_vault_and_share`           | VaultCreator  | Create the vault and its PAS Policy, and register the transfer template. Needs the Registry's minimum version to be at least 2. |
| `set_allowed`, `set_deposited`                     | Owner         | Set an address's allocation, or overwrite the assets counted as deposited by it.                                                |
| `deposit`                                          | listed payer  | Pay into a listed receiver's account. The deposit counts against the receiver's allocation.                                     |
| `redeem`, `request_withdrawal`                     | listed holder | Take unlocked shares. Both the holder and the receiver of the assets must be listed.                                            |
| `cancel_withdrawal`, `cancel_withdrawal_as_object` | request owner | Return the shares to the owner's account. An object owner proves itself with its `&mut UID`. A delisted owner cannot cancel.    |
| `approve_transfer`                                 | PAS transfer  | Approve a transfer when sender and recipient are listed. Runs while paused.                                                     |
| `clawback`, `seize_request`                        | Owner         | Move shares from an account, or from a request of any owner, into the Owner's account. They are not burned.                     |

- The allocation limit is `ceil(deposit_cap × bps / 10,000)` of assets deposited. It is not checked at 10,000 bps. A `deposit_cap` of 0 closes deposits, so the limit never applies then. A withdrawal lowers the holder's deposited amount by the gross assets.
- Finalization pays only a listed owner to a listed payout.
- A delisted address keeps its deposited amount.
- The transfer template names this package through the Move Registry as `@upshiftfinance/vault`, so it follows upgrades. The name is registered once per network, before the first PAS vault ([create a vault](../../docs/runbooks/create-vault.md)).

## Roles and authorization

| Role              | Scope              | Responsibility                                                    |
| ----------------- | ------------------ | ----------------------------------------------------------------- |
| ProtocolAdminRole | Registry           | Manage protocol roles. Upgrades need the UpgradeCap.              |
| VaultCreatorRole  | Registry           | Create vaults.                                                    |
| OwnerRole         | Vault's Share type | Configure the vault and manage Operators and Pausers.             |
| OperatorRole      | Vault's Share type | Move capital, report AUM and expedite withdrawal requests.        |
| PauserRole        | Vault's Share type | Pause only; unpausing stays with the Owner. For alerting systems. |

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
        pauser[PauserRole]
        nominee([Nominee])
    end

    publisher -- publish --> admin
    admin -- grant / revoke --> admin
    admin -- grant / revoke --> creator
    creator -- create vault --> owner
    owner -- grant / revoke --> operator
    owner -- grant / revoke --> pauser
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
3. If the marker was raised, call `retire_older_versions` on the **new** package.

The commands are in the [upgrade runbook](../../docs/runbooks/upgrade.md).

| Point in time                            | Registry minimum | Earlier package (marker 1) | New package (marker 2) |
| ---------------------------------------- | ---------------- | -------------------------- | ---------------------- |
| After initial publication                | 1                | runs                       | —                      |
| After the upgrade with marker 2          | 1                | runs                       | runs                   |
| After retirement through the new package | 2                | aborts                     | runs                   |

- Anyone may call `retire_older_versions`. It raises the minimum to the marker of the package called and never lowers it.
- Earlier code runs until that call, so switch front ends to the new package ID at upgrade time.
- The newest version cannot be stopped on its own. Fix it with another upgrade; pause is the control for user operations.

## Modules

| Module                                    | Responsibility                                          |
| ----------------------------------------- | ------------------------------------------------------- |
| [registry](sources/registry.move)         | Shared Registry, protocol roles and version retirement. |
| [versioning](sources/versioning.move)     | Minimum compatibility marker.                           |
| [roles](sources/roles.move)               | Role membership and two-step Owner handover.            |
| [auth](sources/auth.move)                 | Transaction-scoped `Auth<Scope, Role>` values.          |
| [share_math](sources/share_math.move)     | NAV, share conversion and pricing.                      |
| [fees](sources/fees.move)                 | Fee parameters, calculations and accrual state.         |
| [aum_limits](sources/aum_limits.move)     | Bounds on AUM reports and their 24-hour window.         |
| [timelock](sources/timelock.move)         | Scheduled changes.                                      |
| [withdrawal](sources/withdrawal.move)     | Withdrawal requests with escrowed shares.               |
| [vault_params](sources/vault_params.move) | Vault creation inputs.                                  |
| [vault](sources/vault.move)               | Vault state, accounting and administration.             |
| [coin_entry](sources/coin_entry.move)     | Entry points for Coin shares.                           |
| [pas_entry](sources/pas_entry.move)       | Entry points for PAS shares.                            |
| [pas_state](sources/pas_state.move)       | Per-address allocations of a PAS vault.                 |
| [events](sources/events.move)             | Event types and emitters.                               |

## Build and test

Run from the repository root.

```sh
sui move --warnings-are-errors build --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_vault --build-env testnet
```

External-package checks and local-network tests are described in [scripts/README.md](../../scripts/README.md).
