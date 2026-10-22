# Runbooks

Procedures for the people who operate the Upshift vault contracts on Sui. Each runbook stands alone: its "Before you start" sets up the shell, and each step is a block to run as written, after replacing the `0x...` and other example values. What each call does is in the [core package README](../../packages/upshift_vault/README.md).

| Runbook                                   | Use it                                                                                                                         |
| ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| [Initial publish](initial-publish.md)     | Once per network: publish the core package and set up the protocol roles.                                                      |
| [Create a vault](create-vault.md)         | For each vault: publish its share currency, create the vault and configure it.                                                 |
| [Upgrade](upgrade.md)                     | For each upgrade of the core package, and to retire earlier versions.                                                          |
| [Routine operations](operations.md)       | For each vault, as capital moves: send and return capital, report AUM, bring requests forward, finalize them and collect fees. |
| [Settings and roles](settings.md)         | When the Owner changes a vault's settings, fees or Owner, and when a protocol role changes hands.                              |
| [Incident response](incident-response.md) | When a key, an AUM report or the code goes wrong.                                                                              |

[scripts/test_runbooks.mjs](../../scripts/test_runbooks.mjs) runs the runbooks' blocks as written on a local network, in bash. Run it after changing a runbook or the package. [scripts/check_published_toml.mjs](../../scripts/check_published_toml.mjs) also runs the shell functions in zsh, with a stand-in `sui`. The commands were verified with Sui CLI 1.81.1 and jq 1.8.2.

## Signing

A step whose heading names an address, such as (`ADMIN`), is signed by that address in three commands. From [initial publish](initial-publish.md#1-publish-admin):

```sh
build_tx ADMIN publish packages/upshift_vault
SIGNATURE=$(sign_tx ADMIN)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

1. `build_tx` takes the signer by its variable's name, so that an unset one is named. It writes the unsigned bytes to `tx.b64` and simulates exactly those bytes, keeping them only if the simulation succeeds. It keeps the whole simulation in `dry-run.txt`, with the events and balance changes the bytes would cause. An abort is reported by module and function, such as `MoveAbort(... Identifier("auth") ... Some("new") ...)`; look the module up in the package's sources.
2. `sign_tx` signs `tx.b64` with the signer's key in the client's keystore. Otherwise sign `tx.b64` with the address's wallet and set `SIGNATURE` to a Sui signature over these bytes: base64 of `flag || signature || public key`, as `sign_tx` prints it. A bare signature is rejected at execution. `sui keytool multi-sig-combine-partial-sig` combines a multisig's.
3. `execute_and_record` executes the signed bytes, keeps the client's output in `RECORD` and prints `success`, then each event. A step without a record keeps it in `result.json`. Bytes that reached the chain are removed, so that the next step builds its own.

A block runs the three in a row, so a key in the keystore signs at once. To read `dry-run.txt` first, or to sign with a wallet, run the block up to `build_tx`, sign `tx.b64`, set `SIGNATURE`, then run the rest of the block from `execute_and_record` on. Running the whole block again builds new bytes, which the signature does not cover.

The bytes fix the gas coin and the versions of the address's owned objects. If the address sends another transaction before step 3, build again.

## Variables

Each runbook sets the variables it uses. One address may hold several roles.

| Variable      | Value                                                                                              |
| ------------- | -------------------------------------------------------------------------------------------------- |
| `NETWORK`     | `mainnet` or `testnet`.                                                                            |
| `ADMIN`       | Address with ProtocolAdminRole; it also holds the core package's UpgradeCap.                       |
| `CREATOR`     | Address with VaultCreatorRole.                                                                     |
| `OWNER`       | Address that owns a vault.                                                                         |
| `OPERATOR`    | Address with OperatorRole on a vault.                                                              |
| `PAUSER`      | Address with PauserRole on a vault, such as an alerting system.                                    |
| `CORE`        | Latest core package ID. Call functions through it.                                                 |
| `ORIGINAL`    | Core package ID of the first publish. Name types with it. Equal to `CORE` until the first upgrade. |
| `REGISTRY`    | The shared Registry.                                                                               |
| `UPGRADE_CAP` | The core package's UpgradeCap.                                                                     |
| `SYMBOL`      | A vault's share symbol. Its records are under `deployments/${NETWORK}/vaults/${SYMBOL}`.           |
| `ASSET`       | A vault's deposit asset's coin type.                                                               |
| `SHARE`       | A vault's share type, such as `<share package ID>::upusdc::UPUSDC`.                                |
| `VAULT`       | A shared Vault.                                                                                    |

`load_ids` sets the IDs from the [records](#records). `@0x6` is the Clock and `@0xc` the CoinRegistry. Keep `${...}` braces and the quotes around type arguments: `<` and `>` are redirections in a shell.

## Records

Every transaction of the initial publish, vault creation and upgrade is kept as the client printed it, and committed:

```text
deployments/<network>/
  core/
    publish.json
    handover.json           after a publish from a deployer key
    grant-vault-creator.json
    grant-protocol-admin.json
    upgrade-<version>.json
    upgrade-<version>-retire.json
  vaults/<symbol>/
    publish-share.json
    create-share.json
    create-vault.json
    configure.json
```

- A vault's share package is `packages/<module>`, one source for every network, like the core package. Its `Published.toml` holds each network's entry.
- IDs are read from these files, not copied by hand.
- [scripts/published_toml.jq](../../scripts/published_toml.jq) writes a package's `Published.toml` from its publish or upgrade record. It refuses a network that is neither mainnet, testnet nor in the package's `Move.toml`, and a record that does not follow the file's entry for the network: another chain, a version other than the next or another UpgradeCap. A record already in the file leaves it unchanged.
- Public full nodes prune old transactions, so these files are the lasting record. Current state, such as the latest `CORE` or a vault's Owner, is read from the objects.

## Functions

[functions.sh](functions.sh) defines these shell functions for bash and zsh. Each runbook sources it from the repository root.

| Function                                                                                                 | Does                                                                                                                                                                                                                                                                                                                                                                                                |
| -------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `load_ids [<symbol>]`                                                                                    | Sets and prints the IDs the network's successful records hold: the core's, and with a symbol the vault's. It first forgets the IDs of an earlier network or vault, except `ASSET`, which create-vault sets by hand before the vault exists.                                                                                                                                                         |
| `build_tx <sender> <client command>...`                                                                  | Writes the transaction's unsigned bytes to `tx.b64` and keeps them only if their simulation succeeds. The sender is an address or the name of a variable that holds one, such as `OWNER`. It stops on an unset sender or an argument that an unset variable left empty, and names which of the runbooks' IDs and addresses are not set. It also stops when the active environment is not `NETWORK`. |
| `sign_tx <signer>`                                                                                       | Prints the signature of `tx.b64` by the signer's key in the client's keystore. The signer is given as `build_tx`'s sender is.                                                                                                                                                                                                                                                                       |
| `upgrade_record`                                                                                         | Prints the record of the core package's next upgrade, and refuses while `Published.toml` lacks the last one.                                                                                                                                                                                                                                                                                        |
| `execute_and_record <record> <signature>`                                                                | Executes the signed `tx.b64` through `run_and_record`, then removes the bytes if they reached the chain.                                                                                                                                                                                                                                                                                            |
| `run_and_record <record> <command>...`                                                                   | Runs a client command that executes a transaction, keeps its output in the record and prints `success` and each event.                                                                                                                                                                                                                                                                              |
| `record_publication <package dir> <record>`                                                              | Rewrites the package's `Published.toml` from a publish or upgrade, and prints the entry. `NETWORK` names the entry, and the active environment must be its chain.                                                                                                                                                                                                                                   |
| `asset_decimals <currency> <asset>`                                                                      | Prints the decimals of an asset's Currency, and fails unless the object is `0x2::coin_registry::Currency<asset>`.                                                                                                                                                                                                                                                                                   |
| `settings <vault>`                                                                                       | Prints a vault's ID, type and settings, and a scheduled management fee rate with the window in which it can be applied, read from the vault's dynamic field rather than its events.                                                                                                                                                                                                                 |
| `roles <object>`                                                                                         | Prints a Vault's or the Registry's ID and type, and who holds each role on it now: its Owner, a pending nominee with the deadline, and the holders of each other role.                                                                                                                                                                                                                              |
| `published <record>`, `created <type> <record>`, `emitted <type> <field> <record>`, `succeeded <record>` | Read a record: the package it published, the object it created whose type contains `<type>`, a field of the event whose type contains `<type>`, and whether it succeeded.                                                                                                                                                                                                                           |

The record readers fail unless exactly one package, object or event matches. `run_and_record` stops before executing when the record is empty, when the active environment is not `NETWORK` (mainnet and testnet by their chain ID, any other by the environment's name), or when the record is under `deployments/` and already holds a successful transaction, such as one left from the previous step. A failed transaction is kept too, and the step's rerun replaces it.
