# Verification scripts

The Move unit tests cover what each call computes and when it aborts. These scripts cover what they cannot: building against the package from another package, the runbooks' shell tooling, and real transactions on a disposable local Sui network. [published_toml.jq](published_toml.jq) is not a test; the [runbooks](../docs/runbooks/README.md#records) use it to write `Published.toml`.

Use Node.js 22 or newer, and the Sui CLI and jq on `PATH`. No npm install is needed. Run from the repository root:

```sh
node scripts/check_auth_types.mjs
node scripts/check_published_toml.mjs
node scripts/test_coin_vault.mjs
node scripts/test_runbooks.mjs
```

Each check prints `PASS`; a failure exits nonzero. The local-network tests use temporary package copies and keys, never the user's wallet or a public network.

| Script                                               | Checks                                                                                                                                                                    | Local network |
| ---------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------- |
| [check_auth_types.mjs](check_auth_types.mjs)         | Visibility and abilities that keep authorization, creation inputs and withdrawal requests inside the package.                                                             | No            |
| [check_published_toml.mjs](check_published_toml.mjs) | The runbooks' `Published.toml` filter and shell functions, in bash, and in zsh when installed.                                                                            | No            |
| [test_coin_vault.mjs](test_coin_vault.mjs)           | The PTBs a holder's front end builds: deposit, instant redemption, and a withdrawal request shared, finalized to an address balance and cancelled.                        | Yes           |
| [test_runbooks.mjs](test_runbooks.mjs)               | The [runbooks](../docs/runbooks/README.md), signed outside the client as an MPC wallet signs, and that the events of the routine operations add up to the vault's ledger. | Yes           |
