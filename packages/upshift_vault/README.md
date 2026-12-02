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
    escrow -- "after the cooldown or expedition,<br/>before expiry" --> finalize["Finalize"]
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

## Rules

### Creating a vault

1. Publish a copy of the [share template](../upshift_share_template/README.md) whose decimals match the asset.
2. Call its `create_share`.
3. In a later transaction, call `coin_entry::create_vault_and_share` with `Auth<Registry, VaultCreatorRole>` and `VaultParams`.

The creator is the vault's Owner until the Owner named in `VaultParams` accepts with `vault::accept_owner`, within 24 hours, as in a [handover](#roles-and-authorization). A mistyped Owner never controls the vault, and the creator can still pause it or nominate again. An Owner that is the creator holds the vault at once.

Creation aborts for shares already minted, a regulated share currency, more than 18 decimals and an Owner that is the vault's or the Registry's own address. The share type must be registered through the CoinRegistry, as the template's is. Creation does not check for a PAS policy over a Coin vault's share: one made with the TreasuryCap before creation would govern any of its shares later put into a PAS account, so the runbook forbids it. The commands are in the [vault creation runbook](../../docs/runbooks/create-vault.md).

### Deposits and redemption

- Limits: `min_deposit`, `max_deposit_amount` and `deposit_cap` on deposits, `max_withdrawal_amount` on gross withdrawals. The two maximums bound one call, not a transaction.
- Shares are priced pro-rata, at par while none are outstanding. The `_checked` variants abort below the caller's minimum output.
- A deposit does not charge the performance fee, so a depositor above the high watermark shares the next charge. See [Fees: what holders should know](#fees-what-holders-should-know).
- A deposit into a vault with no shares puts the watermark back at par. It aborts while collectable fees exceed the vault's assets.
- Redemptions and finalizations are paid from idle capital only.
- Shares are priced without a virtual offset or dead shares. See [Share price with few shares outstanding](#share-price-with-few-shares-outstanding).

### Queued withdrawals

- In a Coin vault a request belongs to the sender of the transaction, who shares it in the same PTB with `withdrawal::share`. A `request_id` can be used once per owner. The payout must be an account address.
- A request pays at the share price of the moment it is finalized. `vault::finalize_withdrawal_checked` adds a minimum payout.
- A request keeps the terms of its creation: its cooldown, its fulfillment window and its `max_withdrawal_amount`. An Owner who later lowers the cap does not block it; one who raises it lets it through. Above the higher of the two caps, or above idle capital, finalization aborts and the request stays pending.
- The owner or the named finalizer may finalize; anyone may when none is named, and for any request one day after it became eligible. A fulfillment window of one day or less ends first, so only the owner or the named finalizer can finalize such a request. The request's storage rebate goes to the gas payer of the finalization: it is the reward for finalizing.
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
- `operator_withdraw` takes the system deny list (`0x403`) and aborts for a subaccount the asset's issuer has denied, or while the issuer pauses the asset, from the moment of the deny or the pause: the capital could not be sent back.
- The vault cannot pull capital back. Whoever controls the subaccount sends it to an Operator, who returns it with `operator_deposit`. A return names no subaccount.
- A subaccount can be deregistered while capital is out. That capital stays in deployed AUM and can still be returned.
- No value can be reported while deployed AUM is zero.
- A report is bounded twice: per report, and per fixed 24-hour window (+10% / -5% by default of the deployed AUM at its start, adjusted for capital moved since). The window is fixed, not rolling: reports on either side of its end draw on two windows, so deployed AUM can move about twice the cumulative bound within 24 hours.
- An Operator can trade against its own reports. It reports deployed AUM down, deposits at the lower price, reports it back up and exits, all in one transaction: it may expedite its own request, and an instant-redemption vault or a cooldown of 0 needs no expedition. Deployed AUM ends where it started, and the other holders lose what the Operator gains. Per 24-hour window that is at most the cumulative decrease bound of deployed AUM (5% by default), or the cumulative increase bound (10%) if the Operator leaves AUM overstated, and about twice that across a window's end. Set both cumulative bounds near the largest real daily move ([create a vault](../../docs/runbooks/create-vault.md)).
- While paused, a report cannot raise deployed AUM. Capital movements stay available.
- A report replaces deployed AUM, while capital movements add to it or subtract from it. A report worked out before a return but executed after it counts the returned capital twice; one worked out before an `operator_withdraw` leaves the sent capital out. Put the report and the movement in one transaction, report first, or work out the report after the movement has executed.
- A second report often cannot fix an overstatement: the return shrank the window's base, so the correcting decrease can exceed the cumulative bound. Until the Owner corrects deployed AUM, holders exit at the wrong price, and `charge_performance_fees` pays a fee on the false gain and raises the watermark.
- Returns can bring the window's base to zero while capital is still deployed. Every report that changes the value then aborts with `ECumulativeChangeAboveLimit`, markdowns included, until 24 hours have passed since the window opened or the Owner closes it with `set_aum_cumulative_limits`.
- The window views (`window_open`, `window_start_ms`, `window_base` and the two sums) keep their values after the 24 hours, until the next report that changes the value opens a new window. An unchanged report moves nothing. `set_aum_cumulative_limits` closes the window and resets the views, except `window_start_ms`, which keeps its old value.

### Fees

Anyone may charge and collect, also while paused. Fees go to the recipients' address balances. The keeper charges daily, right after each NAV update: the management fee first, then the performance fee.

- **Management**: `vault::charge_management_fee` charges the annual rate on current total assets since the last charge. The fee accrues only when this is called; no other call charges it, `charge_performance_fees` included. Call it before a deposit, so that the depositor does not share the fee for the time before, and before `charge_performance_fees`, so that the gain is measured after it. A rate change is scheduled, waits for the timelock delay and expires 14 days later. Scheduling again replaces it. Applying it first charges the fee so far at the old rate. An expired change still shows in `pending_management_fee` until it is cancelled or replaced: compare `management_fee_expires_at_ms` with the time.
- **Performance**: `vault::charge_performance_fees` charges the gain above the high watermark once per watermark window, from idle capital. The watermark is stored rounded up, so a later charge never takes again a gain already charged. A rate above zero needs a recipient. A charge aborts when a recipient's part of the fee rounds to zero, so a small share in the list defers the charge until the fee is larger. A rate change applies at once, also to gains not yet charged.
- **Instant redemption**: rounds up and joins the collectable fees.
- `vault::collect_fees` pays the collectable fees and aborts while too little is idle. Each recipient's payout rounds down, and the remainder stays in the pool. When the pool is small, a recipient with a small share gets nothing, and frequent collections can keep it at nothing: collect once the pool pays every recipient at least one unit. Anyone may collect, so this cannot be enforced: avoid tiny shares in the recipient list.
- Recipient lists split a fee in millionths totalling 1,000,000. A replacement list cannot be empty or name the vault or the Registry. A list has no maximum length, and one call pays every recipient on it: keep the lists short.

#### Fees: what holders should know

The performance fee is charged on the whole vault at one share price, not per holder. The keeper charges it daily, right after each NAV update, so the windows below last at most a day.

- **Entering.** A holder who deposits after a gain and before the next charge pays the fee on that gain, in proportion to the deposit: `rate × (price − watermark) / price` of it. Example: 20% rate after a 5% gain is 0.95% of the deposit. A holder who deposits after the charge enters at the price net of the fee.
- **Leaving.** A holder who redeems or finalizes after a gain and before the next charge is paid that gain in full, with no fee on it. The holders who stay are charged only on their own gain.

### Regulated assets

A Coin vault over an asset with a deny list, such as USDC, issues shares without one. A denied holder can still transfer shares or request a payout to another address. Payouts go to address balances, which a denied recipient cannot receive from the epoch after the deny:

| Denied address | Effect                                              | Remedy                                                       |
| -------------- | --------------------------------------------------- | ------------------------------------------------------------ |
| Payout address | The request cannot be finalized.                    | The request owner cancels and requests again to another one. |
| Fee recipient  | `collect_fees` or `charge_performance_fees` aborts. | The Owner replaces the recipient list.                       |
| Subaccount     | `operator_withdraw` aborts before sending.          | The Owner registers another subaccount.                      |

### Share price with few shares outstanding

Shares are priced plainly, `floor(a·S/A)` to mint and `floor(s·A/S)` to redeem, with no virtual offset and no dead shares. The rounding remainder stays with the holders. When one address holds every share at a price `p` above one base unit, it can deposit and redeem one share at a time to keep the remainders and raise `p`. This needs:

- a vault priced above par with a tiny supply held by one address, for example after every other holder left; or
- a vault whose supply reached zero with assets left in it: the next deposit mints at par and receives them.

Once `p` is high, deposits below `p` abort with `EZeroShares`, deposits between `p` and `2p` lose up to `p/2` to that holder, and an exit above `max_withdrawal_amount` aborts until the Owner raises it. `min_deposit` slows it. A vault launched with a seed deposit that stays in it is not affected.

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

A cooldown shorter than the interval between AUM reports lets a holder enter just before a report and leave just after it. A longer cooldown does not stop a holder who already has an eligible request: the holder deposits before a report and finalizes that request after it.

Changes to the exit terms take effect at once, with no timelock and no advance notice; only a management-fee change waits for the timelock. `attach_withdrawal_queue` closes instant redemption, and so does `update_instant_redemption_fee` at 10,000. `update_limits` changes the per-call maximums. A new cooldown or fulfillment window applies from the next request, and the window can be as short as 1 ms. Pending requests keep their cooldown and expiry, and at least their own withdrawal cap: a raised cap applies to them too. They are priced at finalization, and a pause blocks it.

### PAS vaults

A PAS vault keeps its shares in Permissioned Asset Standard accounts. `coin_entry` rejects it; the entry points are in `pas_entry`. Only listed addresses may deposit, receive shares, redeem and request; a finalizer need not be listed. The Owner lists an address with `set_allowed`, as basis points of `deposit_cap` (0 to 10,000; 0 delists it and keeps its deposited amount).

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

Shares leave an account only through a PAS request, which resolves only with an approval from `pas_entry`.

| Call                                               | Caller        | Effect                                                                                                                       |
| -------------------------------------------------- | ------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `create_vault`, `create_vault_and_share`           | VaultCreator  | Create the vault and its PAS Policy, and register the transfer template.                                                     |
| `set_allowed`, `set_deposited`                     | Owner         | Set an address's allocation, or overwrite the assets counted as deposited by it.                                             |
| `deposit`                                          | listed payer  | Pay into a listed receiver's account. The deposit counts against the receiver's allocation.                                  |
| `redeem`, `request_withdrawal`                     | listed holder | Take unlocked shares. Both the holder and the receiver of the assets must be listed.                                         |
| `cancel_withdrawal`, `cancel_withdrawal_as_object` | request owner | Return the shares to the owner's account. An object owner proves itself with its `&mut UID`. A delisted owner cannot cancel. |
| `approve_transfer`                                 | PAS transfer  | Approve a transfer when sender and recipient are listed. Runs while paused.                                                  |
| `clawback`, `seize_request`                        | Owner         | Move shares from an account, or from a request of any owner, into the Owner's account. They are not burned.                  |

- The allocation limit is `ceil(deposit_cap × bps / 10,000)` of assets deposited. It is not checked at 10,000 bps. A withdrawal lowers the holder's deposited amount by the gross assets, down to zero.
- Finalization pays only a listed owner to a listed payout.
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
    admin -- "propose / revoke" --> admin
    admin -- grant / revoke --> creator
    creator -- "create vault, as Owner" --> owner
    owner -- grant / revoke --> operator
    owner -- grant / revoke --> pauser
    owner -- nominate --> nominee
    nominee -- "accept within 24h" --> owner
```

- A ProtocolAdmin is added in two steps: an existing one calls `propose_protocol_admin`, and the address itself calls `accept_protocol_admin`. It holds the role only once it accepts, so a mistyped address never becomes an administrator. `cancel_protocol_admin_proposal` withdraws a proposal.
- The last ProtocolAdmin cannot be revoked; only accepted administrators count. The last Operator can.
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
- `fees::collector`, `fees::new_params` and `vault_params::new` take no Registry, so retirement does not stop their earlier versions. The vault checks their values again after its version check: put a new rule there, not only in the constructor.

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

[Testing](../../docs/testing.md) lists the tests behind each authorization check and security invariant, and the line and branch coverage that CI measures.
