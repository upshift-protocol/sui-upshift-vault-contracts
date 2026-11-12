# End-to-end run

An end-to-end run of Upshift on a fresh deployment, configurable to rehearse a curator's vault on the curator's own wallets: publish the core package, grant the protocol roles, create a USDC vault (Coin or PAS), then exercise what users and admins do. A run can be reset and repeated as often as needed on localnet and testnet. On mainnet, extra guards protect the publish and the reset.

```
00_accounts ─► 01_publish ─► 02_grant_roles ─► 03_create_vault ─► 04_user ◄─► 05_admin
 (addresses)    (ADMIN)       (ADMIN, inputs)    (CREATOR, OWNER)    (users)    (Owner, Operator, Pauser)
                                                                         │
                                         reset ◄─────────────────────────┘  then 01 again
```

Every transaction goes through the [runbooks](../../docs/runbooks/README.md)' shell functions. It is built, dry-run on the exact bytes that will be signed, signed by the address that holds the role, and kept as a JSON record. A step whose record already succeeded is skipped, so any script can be rerun after a failure.

## Prerequisites

- The Sui CLI (the version in [`Published.toml`](../../packages/upshift_vault/) once published, 1.82 or newer), `jq`, `bash` and `perl`.
- The CLI's active environment matches `NETWORK`: `sui client switch --env testnet`. The scripts check the chain.
- Run from anywhere in the repository; each script moves to the repository root itself.
- Localnet is mainly for [`scripts/test_e2e.mjs`](../test_e2e.mjs), which sets it up. By hand, it needs what that test does: `[environments] localnet = "<sui client chain-identifier>"` in the `Move.toml` of `packages/upshift_vault` and `packages/upshift_share_template`, PAS published on the local network with the core package's PAS dependencies pointing at it, and `ASSET`, `ASSET_CURRENCY`, `PAS_NAMESPACE` and `PAS_TEMPLATES` in `e2e.env`. `01_publish.sh` stops early when the localnet environment is missing.

## Quickstart: automatic

Testnet, with new keys for every role. Copy the config:

```sh
cp scripts/e2e/e2e.example.env scripts/e2e/e2e.env
```

The minimum `e2e.env` sets two values and leaves every role empty, for `00_accounts.sh keys` to fill:

```sh
NETWORK=testnet
FUNDER=0x...   # an address in your CLI keystore with about 3.5 testnet SUI and 5 testnet USDC
```

USDC, PAS and the vault parameters default to testnet's. Then:

```sh
sui client switch --env testnet         # the CLI's active environment must match NETWORK
scripts/e2e/00_accounts.sh keys     # a new keystore key for each empty role
scripts/e2e/00_accounts.sh fund     # FUNDER sends each role its SUI, and the users their USDC
scripts/e2e/00_accounts.sh check    # each address's balance, and anything still missing
scripts/e2e/01_publish.sh
scripts/e2e/02_grant_roles.sh --vault-creator CREATOR
scripts/e2e/03_create_vault.sh      # Coin vault, queued withdrawals, default parameters
scripts/e2e/04_user.sh all
scripts/e2e/05_admin.sh all
scripts/e2e/status.sh
```

To fund FUNDER, get testnet SUI from <https://faucet.sui.io> and testnet USDC from <https://faucet.circle.com>. Without a FUNDER, skip `fund` and fund each address `check` names from the faucets instead.

For a PAS vault, use `03_create_vault.sh --kind pas` instead. Everything else is the same.

`03_create_vault.sh` makes `CREATOR` the vault's Owner at first and nominates `OWNER`, who accepts in the set-up transaction it signs right after. `OWNER` must accept within 24 hours of the vault's creation; see [Troubleshooting](#troubleshooting) when a run stopped for longer between the two.

`02_grant_roles.sh --protocol-admin ADDR` adds a second ProtocolAdmin in two steps: `ADMIN` proposes it, then `ADDR` signs its own acceptance. `ADDR` holds the role only once it accepts. Revocations (`--revoke-protocol-admin`) run last, after the acceptances.

A PAS vault's shares move only with `04_user.sh transfer`, not from a wallet. A wallet builds a share transfer from the template the vault registers, which calls the package by its MVR name, `@upshiftfinance/vault`. That name resolves to the released package, not to the one this run published, so the wallet's transfer fails.

`05_admin.sh all`'s `charge-fees` and `collect-fees` succeed but emit no events. The management fee accrues by the second on the vault's assets: on the run's ~1.2 USDC at the default 10%/yr, the few minutes of a run add up to less than one base unit, which rounds to 0. To see `ManagementFeeCharged` and `FeesCollected`, wait at least an hour (about 14 base units by then), then:

```sh
scripts/e2e/05_admin.sh charge-fees
scripts/e2e/05_admin.sh collect-fees    # the fee goes to FEE_RECIPIENT
```

## Quickstart: manual

The same set-up, then one operation at a time:

```sh
scripts/e2e/03_create_vault.sh --mode queued --cooldown-ms 600000
scripts/e2e/04_user.sh deposit 500000                # USER_A deposits 0.5 USDC
scripts/e2e/04_user.sh deposit 250000 --as USER_B
scripts/e2e/05_admin.sh deploy 300000                # Operator → SUBACCOUNT
scripts/e2e/05_admin.sh report-aum 310000            # the position is worth 0.31 USDC
scripts/e2e/05_admin.sh charge-performance-fee     # the gain is above the watermark
scripts/e2e/04_user.sh request 200000                # prints the request id, e.g. 1
scripts/e2e/05_admin.sh expedite USER_A 1            # due now instead of after the cooldown
scripts/e2e/04_user.sh finalize 1                    # USER_A, the payout address, finalizes
scripts/e2e/05_admin.sh return 300000                # SUBACCOUNT → Operator → vault
scripts/e2e/04_user.sh balance
```

`04_user.sh --list` and `05_admin.sh --list` show every operation, its signer and its arguments. Add `--confirm-each` to be asked before each operation.

## Run modes

| Mode         | Command                                | What happens                                                                                              | Records                                      |
| ------------ | -------------------------------------- | --------------------------------------------------------------------------------------------------------- | -------------------------------------------- |
| Automatic    | `04_user.sh all`, `05_admin.sh all`    | The whole sequence below, adapted to the vault's kind and mode. A rerun skips what succeeded and resumes. | `runs/<network>/current/user/`, `…/admin/`   |
| Manual       | `04_user.sh <op> [args] [--as USER_B]` | One operation. Each call is a new transaction.                                                            | `runs/<network>/current/ops/<NNN>-<op>.json` |
| Step through | add `--confirm-each`                   | Asks before each operation (and, on mainnet, before each signature).                                      | as above                                     |
| List         | `--list`                               | Prints the operations; sends nothing.                                                                     | none                                         |

On mainnet, `--confirm-each` is always on.

What `all` does:

| Script        | Coin or PAS, queued                                                                                                                                                                                                                                                                                                                                                                                                       | Instant                                         |
| ------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------- |
| `04_user.sh`  | PAS only: accounts for USER_A, USER_B and OWNER, and a refused transfer to the unlisted OWNER (dry run). Then: A and B deposit, B sends A shares, A requests twice and cancels the second, B requests.                                                                                                                                                                                                                    | A and B deposit, B sends A shares, both redeem. |
| `05_admin.sh` | Capital out, a gain reported, fees charged, a small loss reported, all capital back, fees collected. A fee change scheduled, cancelled and scheduled again. A's first request expedited and finalized. Pause (a deposit is refused, dry run), unpause. New limits and minimum deposit. PAS only: `set-deposited`, a clawback from A, and B's request seized. The fee change executed after its timelock, then fees again. | Same, without the request steps.                |

Run `04_user.sh all` before `05_admin.sh all`: the admin sequence acts on the requests and PAS accounts that the user sequence leaves.

`all` is for one vault per run. Its records have fixed names under `user/` and `admin/`, so after a second `03_create_vault.sh --symbol …` in the same run, `all` would skip every step as done. For another vault, run `reset.sh` first, or use single operations.

## Environment variables

Set in `scripts/e2e/e2e.env`, copied from [`e2e.example.env`](e2e.example.env). It is gitignored.

| Variable                         | Needed for            | Default                                                  | Example / notes                                                                           |
| -------------------------------- | --------------------- | -------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| `NETWORK`                        | every script          | `testnet`                                                | `localnet`, `testnet` or `mainnet`; must match the CLI's active env                       |
| `ADMIN`                          | 01, 02                | (none)                                                   | Publishes; holds the UpgradeCap and the first ProtocolAdminRole                           |
| `CREATOR`                        | 03                    | (none)                                                   | Gets VaultCreatorRole in 02                                                               |
| `OWNER`                          | 03, 05                | (none)                                                   | The vault's Owner; accepts the vault in 03. After `accept-owner`, set it to the new Owner |
| `OPERATOR`                       | 03, 05                | (none)                                                   | The curator: capital, AUM, expedite; also signs fee charges                               |
| `PAUSER`                         | 03, 05                | (none)                                                   | May pause                                                                                 |
| `SUBACCOUNT`                     | 03, 05                | (none)                                                   | Receives deployed capital and returns it                                                  |
| `FEE_RECIPIENT`                  | 03                    | (none)                                                   | Receives every fee at first; only receives, needs no SUI                                  |
| `USER_A`, `USER_B`               | 04, 05 `all`          | (none)                                                   | Holders. On a PAS vault, listed at creation                                               |
| `FINALIZER`                      | optional              | empty                                                    | Named finalizer of A's first request in `all`; listed on a PAS vault                      |
| `FUNDER`                         | `00_accounts.sh fund` | empty                                                    | Pays each role's SUI and the users' USDC (localnet, testnet)                              |
| `ASSET`, `ASSET_CURRENCY`        | 03, 04, 05            | the network's USDC and its `Currency` (testnet, mainnet) | Required on localnet                                                                      |
| `PAS_NAMESPACE`, `PAS_TEMPLATES` | a PAS vault           | the network's (testnet, mainnet)                         | Required on localnet                                                                      |
| `ACCOUNT_<NAME>`                 | optional, PAS         | empty                                                    | A PAS Account made outside this run, e.g. `ACCOUNT_USER_A=0x...`                          |
| `VAULT_<PARAM>`                  | optional, 03          | see [Vault parameters](#vault-parameters)                | `VAULT_KIND=pas`, `VAULT_TIMELOCK_MS=120000`                                              |

Usually set in the shell, for one command. The scripts also read them from `e2e.env`, so never leave `E2E_MAINNET=1` in a config file, where it would apply to every command:

| Variable      | Effect                                                                                    |
| ------------- | ----------------------------------------------------------------------------------------- |
| `E2E_MAINNET` | `1` lets a script run when `NETWORK=mainnet`. Without it, every script stops.             |
| `E2E_YES`     | `1` answers the y/N questions off mainnet, for unattended runs. Never answers on mainnet. |
| `E2E_CONFIG`  | Another config file, e.g. to keep a testnet and a localnet setup side by side.            |

`lib.sh` also sets `DEPLOYMENTS` to the run's records, which the runbooks' `load_ids` reads. Don't set it by hand.

## Vault parameters

Flags of `03_create_vault.sh`. Each can also be set as `VAULT_<NAME>` in `e2e.env`, and a flag overrides the file. `03_create_vault.sh --help` prints the values that would be used now. Amounts are in base units (USDC has 6 decimals: `1000000` is 1 USDC).

| Flag                      | Default                                               | Notes                                                    |
| ------------------------- | ----------------------------------------------------- | -------------------------------------------------------- |
| `--kind`                  | `coin`                                                | `coin` or `pas`                                          |
| `--mode`                  | `queued`                                              | `queued` (requests) or `instant` (redemption)            |
| `--symbol`                | `CURUSDC`                                             | Capital letters and digits; also the share's module name |
| `--name`, `--description` | `Curator USDC vault`, `Test vault. Not for deposits.` |                                                          |
| `--min-deposit`           | `100000` (0.1 USDC)                                   |                                                          |
| `--deposit-cap`           | `1000000000` (1,000 USDC)                             |                                                          |
| `--max-deposit`           | `100000000` (100 USDC)                                | Per deposit                                              |
| `--max-withdrawal`        | `100000000` (100 USDC)                                | Per redemption or request                                |
| `--aum-increase-bps`      | `1000`                                                | How far one AUM report may raise AUM                     |
| `--aum-decrease-bps`      | `500`                                                 | How far one AUM report may lower AUM                     |
| `--cooldown-ms`           | `3600000` queued, `0` instant                         | A request's wait before it is due                        |
| `--fulfillment-window-ms` | `86400000`                                            | After it, anyone may finalize a due request              |
| `--timelock-ms`           | `60000`; **`86400000` on mainnet**                    | Delay of a management fee change                         |
| `--management-fee-bps`    | `1000` (10%/yr); **`100` on mainnet**                 | High off mainnet, so fee events appear within minutes    |
| `--performance-fee-rate`  | `100000` (10%)                                        | Parts per million of the gain                            |
| `--instant-fee-bps`       | `0` queued, `50` instant                              |                                                          |
| `--watermark-window-ms`   | `0`                                                   |                                                          |
| `--allow ADDR:BPS`        | `USER_A:10000 USER_B:10000` (+ `FINALIZER`)           | PAS: the allow list; repeat the flag                     |

## Operations

`04_user.sh`, signed by `--as` (default `USER_A`):

| Op                             | Coin vault                         | PAS vault                                 |
| ------------------------------ | ---------------------------------- | ----------------------------------------- |
| `account [holder]`             | n/a                                | Create a PAS Account (anyone may sign)    |
| `deposit <amount>`             | Shares as a Coin to the user       | Shares into the user's account            |
| `redeem <shares>`              | Instant mode; assets to the user   | Same, from the account                    |
| `request <shares> [finalizer]` | Queued mode; prints the request id | Same, from the account                    |
| `cancel <id>`                  | Shares back as a Coin              | Shares back into the account              |
| `finalize <id> [owner]`        | Pays a due request                 | Same                                      |
| `transfer <to> <shares>`       | A share Coin to the other user     | Account to account, approved by the vault |
| `balance`                      | Shares, assets, open requests      | Plus the account and allocation           |

`05_admin.sh`, each op signed by the role it needs:

| Role            | Ops                                                                                                                                                                                         |
| --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Operator        | `deploy <amount>`, `return <amount>`, `report-aum <deployed>`, `expedite <user> <id>`, `charge-fees` (management), `charge-performance-fee` (after a gain), `collect-fees`                  |
| Payout / anyone | `finalize <user> <id> [signer]`                                                                                                                                                             |
| Pauser / Owner  | `pause`, `unpause`                                                                                                                                                                          |
| Owner: settings | `set-limits <cap> <max-dep> <max-wd>`, `set-min-deposit`, `set-cooldown`, `set-aum-limits`, `set-instant-fee`, `set-fee-recipients <addr:ppm>...`, `metadata`                               |
| Owner: timelock | `schedule-mgmt-fee <bps>`, `cancel-mgmt-fee`, `execute-mgmt-fee`                                                                                                                            |
| Owner: roles    | `grant-operator`, `revoke-operator`, `grant-pauser`, `revoke-pauser`, `register-subaccount`, `deregister-subaccount`, `attach-queue`, `detach-queue`, `nominate-owner`, `cancel-nomination` |
| Nominee         | `accept-owner <nominee>`, then set `OWNER` in `e2e.env`                                                                                                                                     |
| Owner: PAS      | `allow <addr> <bps>`, `set-deposited <addr> <amount>`, `clawback <user> <shares>`, `seize <user> <id>`                                                                                      |

Addresses can be given as `0x...` or as the name of a `e2e.env` variable, such as `USER_B`. Request ids are per user: 1, 2 and so on, as `request` prints them.

## Reset and re-run

`reset.sh` starts over:

1. It moves `runs/<network>/current/` to `runs/<network>/archive/<UTC time>/`. Nothing is deleted, and the old IDs stay readable there.
2. It removes the `[published.<network>]` entry that this run wrote into `packages/upshift_vault/Published.toml`, keeping a copy in the archive. An entry the run didn't write is left alone.

The next `01_publish.sh` then publishes a new core package, and the flow starts again from `02`. Nothing changes on chain: earlier packages and vaults stay where they are. Your `e2e.env` and its keys are kept.

## Mainnet

| Situation                  | Guard                                                                                                                                      |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| Any script                 | `E2E_MAINNET=1` in the shell, and the CLI on mainnet (checked by chain id)                                                                 |
| Every transaction          | A summary (signer, gas from the dry run) and a `y` before signing                                                                          |
| `01_publish.sh`            | Refuses if `Published.toml` already records a mainnet publication this run didn't make. Needs a clean `git status`. Type `publish mainnet` |
| `02_grant_roles.sh`        | Lists each change; type `grant mainnet`                                                                                                    |
| `reset.sh`                 | Refuses while the vault holds assets or pending requests; type `reset mainnet <first 8 hex digits of the Registry>`                        |
| `00_accounts.sh keys/fund` | Refused: bring your own wallets                                                                                                            |
| `04`/`05`                  | `--confirm-each` is forced                                                                                                                 |
| `03_create_vault.sh`       | 1-day timelock and 1%/yr management fee by default                                                                                         |

Before the first mainnet publish:

- [ ] A full testnet run, including a reset, has passed with the same commit
- [ ] `git status` is clean, and `git rev-parse HEAD` is the commit you mean to publish
- [ ] `ADMIN` is the wallet that should hold the UpgradeCap: ideally a multisig or hardware wallet, not a hot key
- [ ] Every role in `e2e.env` is the intended mainnet address, and none is a testnet key
- [ ] Each signer holds SUI for gas; the users hold USDC only for what you plan to deposit

## Signing outside the keystore

When the CLI keystore has no key for a signer, such as a Ledger, a multisig or a custody wallet, the script prints the transaction bytes (`tx.b64`) and asks for the signature. Sign the bytes with that wallet and paste the base64 signature. The bytes are exactly the ones that were dry-run. This needs a terminal; an unattended run stops instead.

## Troubleshooting

| Symptom                                           | Cause / fix                                                                                                                                                                                                       |
| ------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `the active environment is chain …, not testnet`  | `sui client switch --env <NETWORK>`                                                                                                                                                                               |
| `already records a testnet publication`           | A publication from another run. Run `reset.sh` (it only removes its own entry), or remove the entry from `Published.toml` yourself                                                                                |
| Dry run aborts in `vault::deposit` or `redeem`    | Paused vault, a limit (min deposit, max per transaction, deposit cap), or instant redemption on a queued vault                                                                                                    |
| `ENotListed`                                      | PAS: the sender, receiver or payout isn't on the list. `05_admin.sh allow <addr> 10000`                                                                                                                           |
| `ENotEligibleYet`                                 | The request's cooldown hasn't passed: wait, or `05_admin.sh expedite <user> <id>`                                                                                                                                 |
| `payment: … holds less than …`                    | Fund the address; `00_accounts.sh check` shows balances                                                                                                                                                           |
| A script stopped halfway                          | Rerun it: steps that succeeded are skipped                                                                                                                                                                        |
| `no vault in this run yet`                        | Run `03_create_vault.sh` (after a reset, from `01`)                                                                                                                                                               |
| Dry run aborts in `roles` during 03's `configure` | `OWNER` did not accept within 24 hours of creation. `CREATOR`, still the Owner, nominates `OWNER` again as the [settings runbook](../../docs/runbooks/settings.md) does; then rerun 03. Or use another `--symbol` |
| `… was started with other parameters`             | `03_create_vault.sh` resumes a vault with the parameters in its `params` record. Rerun with those, or pick another `--symbol`                                                                                     |
