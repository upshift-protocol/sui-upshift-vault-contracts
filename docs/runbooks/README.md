# Runbooks

Procedures for the people who operate the Upshift vault contracts on Sui and sign with an MPC wallet. What each call does is in the [core package README](../../packages/upshift_vault/README.md); these pages give the order of the calls and what to check after each.

| Runbook | Use it |
|---|---|
| [Initial publish](initial-publish.md) | Once per network: publish the core package and set up the protocol roles. |
| [Create a vault](create-vault.md) | For each vault: publish its share currency, create the vault and configure it. |
| [Upgrade](upgrade.md) | For each upgrade of the core package, and to retire earlier versions. |
| [Incident response](incident-response.md) | When a key, an AUM report or the code goes wrong. |

[scripts/test_runbooks.mjs](../../scripts/test_runbooks.mjs) runs these procedures on a local network and signs as an MPC wallet would. Run it after changing a runbook or the package. The commands were verified with Sui CLI 1.81.1.

## Shell variables

The commands read these variables. One MPC address may hold several roles.

| Variable | Value |
|---|---|
| `NETWORK` | `mainnet` or `testnet`. |
| `ADMIN` | MPC address with ProtocolAdminRole; it also holds the core package's UpgradeCap. |
| `CREATOR` | MPC address with VaultCreatorRole. |
| `OWNER` | MPC address that owns a vault. |
| `OPERATOR` | Address with OperatorRole on a vault. |
| `CORE` | Latest core package ID. Call functions through it. |
| `ORIGINAL` | Core package ID of the first publish. Name types with it. Equal to `CORE` until the first upgrade. |
| `REGISTRY` | The shared Registry. |
| `UPGRADE_CAP` | The core package's UpgradeCap. |
| `ASSET` | The deposit asset's coin type. |
| `SHARE` | A vault's share type, `<share package ID>::share::SHARE`. |
| `VAULT` | A shared Vault. |

`@0x6` is the Clock and `@0xc` the CoinRegistry. Keep `${...}` braces and the quotes around type arguments: `<` and `>` are redirections in a shell.

## Signing with the MPC wallet

Steps marked **MPC** take three commands; `MPC` is the address the step names. The MPC key is never on the machine that builds the transaction.

```sh
# 1. Simulate. Expect "execution status: success".
sui client ptb <COMMANDS> --sender "@${MPC}" --dry-run

# 2. Build the unsigned transaction. Only the base64 bytes go to stdout.
sui client ptb <COMMANDS> --sender "@${MPC}" --serialize-unsigned-transaction > tx.b64

# 3. Sign tx.b64 with the MPC wallet, then execute.
sui client execute-signed-tx --tx-bytes "$(cat tx.b64)" --signatures <SIGNATURE> --json > result.json
```

- `sui client publish` and `sui client upgrade` take the sender without `@`: `--sender "${MPC}"`.
- The wallet must return a Sui signature over these bytes: base64 of `flag || signature || public key`.
- Step 2 builds the bytes even for a transaction that would abort. Run step 1 first, every time.
- A dry run reports an abort by module and function, such as `MoveAbort(... Identifier("auth") ... Some("new") ...)`, not by error name. Look the module up in the package's sources.
- The bytes fix the gas coin and the versions of the address's owned objects. If the MPC address sends another transaction before step 3, build the bytes again.
- In `result.json`, check that `effects.status.status` is `success` and that the events each step lists were emitted.

Before a session, check `sui client active-env`.
