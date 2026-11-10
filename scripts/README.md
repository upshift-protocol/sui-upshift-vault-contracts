# Verification scripts

The Move unit tests cover what each call computes and when it aborts. These scripts cover what they cannot: building against the package from another package, the runbooks' shell tooling, and real transactions on a disposable local Sui network. [published_toml.jq](published_toml.jq) is not a test; the [runbooks](../docs/runbooks/README.md#records) use it to write `Published.toml`.

Use Node.js 22 or newer, and the Sui CLI and jq on `PATH`. No npm install is needed. Run from the repository root:

```sh
node scripts/check_auth_types.mjs
node scripts/check_published_toml.mjs
node scripts/test_coin_vault.mjs
node scripts/test_pas_vault.mjs
node scripts/test_upgrade.mjs
node scripts/test_runbooks.mjs
node scripts/test_curator.mjs
```

Each script's first line says what it runs and where. A `PASS` line follows for each step or behavior checked, under headings when a script has several parts; a failure stops with an assertion error and exits nonzero. The local-network tests use temporary package copies and keys, never the user's wallet or a public network.

| Script                                               | What it checks                                                                                                                                                                                                                                                                                                                                             | Runs on                                                    |
| ---------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| [check_auth_types.mjs](check_auth_types.mjs)         | Which functions another package can call, which `Auth` a call accepts, and which values it cannot copy or store.                                                                                                                                                                                                                                           | The compiler only                                          |
| [check_published_toml.mjs](check_published_toml.mjs) | The runbooks' `Published.toml` filter and shell functions.                                                                                                                                                                                                                                                                                                 | jq and bash, and zsh when installed, with a stand-in `sui` |
| [test_coin_vault.mjs](test_coin_vault.mjs)           | The PTBs a holder's front end builds: deposit, redemption and a queued withdrawal.                                                                                                                                                                                                                                                                         | A temporary local network                                  |
| [test_pas_vault.mjs](test_pas_vault.mjs)             | A PAS vault's flows: the transfer template, deposit, transfer, redemption, withdrawal, clawback and seizure.                                                                                                                                                                                                                                               | A temporary local network                                  |
| [test_upgrade.mjs](test_upgrade.mjs)                 | That the working tree can upgrade from each network's latest release, the tag `release/<network>/v<N>` that the publish and upgrade runbooks create: a Coin vault and a PAS vault made through the release keep working, and retirement stops the release when the working tree raised the marker. Each version that `Published.toml` records has its tag. | A temporary local network, and the repository's tags       |
| [test_runbooks.mjs](test_runbooks.mjs)               | The [runbooks](../docs/runbooks/README.md)' blocks run as written, and that the events add up to the vault's ledger.                                                                                                                                                                                                                                       | A temporary local network                                  |
| [test_curator.mjs](test_curator.mjs)                 | The [curator flow](curator/README.md) as a partner runs it: keys and funding, publish, roles, a Coin vault and both activity sequences, the mainnet guards, a reset, then a new publish and a PAS vault.                                                                                                                                                   | A temporary local network                                  |

[curator/](curator/README.md) holds the curator flow itself: scripts a partner runs on their own wallets, on localnet, testnet or mainnet.
