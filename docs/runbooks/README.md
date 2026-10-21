# Runbooks

Procedures for the people who operate the Upshift vault contracts on Sui and sign with an MPC wallet. What each call does is in the [core package README](../../packages/upshift_vault/README.md); these pages give the order of the calls and what to check after each.

| Runbook                                   | Use it                                                                                                                         |
| ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| [Initial publish](initial-publish.md)     | Once per network: publish the core package and set up the protocol roles.                                                      |
| [Create a vault](create-vault.md)         | For each vault: publish its share currency, create the vault and configure it.                                                 |
| [Upgrade](upgrade.md)                     | For each upgrade of the core package, and to retire earlier versions.                                                          |
| [Routine operations](operations.md)       | For each vault, as capital moves: send and return capital, report AUM, bring requests forward, finalize them and collect fees. |
| [Incident response](incident-response.md) | When a key, an AUM report or the code goes wrong.                                                                              |

[scripts/test_runbooks.mjs](../../scripts/test_runbooks.mjs) runs these procedures on a local network and signs as an MPC wallet would. Run it after changing a runbook or the package. The commands were verified with Sui CLI 1.81.1 and jq 1.8.2.

## Shell variables

The commands read these variables. One MPC address may hold several roles.

| Variable      | Value                                                                                              |
| ------------- | -------------------------------------------------------------------------------------------------- |
| `NETWORK`     | `mainnet` or `testnet`.                                                                            |
| `ADMIN`       | MPC address with ProtocolAdminRole; it also holds the core package's UpgradeCap.                   |
| `CREATOR`     | MPC address with VaultCreatorRole.                                                                 |
| `OWNER`       | MPC address that owns a vault.                                                                     |
| `OPERATOR`    | MPC address with OperatorRole on a vault.                                                          |
| `PAUSER`      | Address with PauserRole on a vault, such as an alerting system.                                    |
| `CORE`        | Latest core package ID. Call functions through it.                                                 |
| `ORIGINAL`    | Core package ID of the first publish. Name types with it. Equal to `CORE` until the first upgrade. |
| `REGISTRY`    | The shared Registry.                                                                               |
| `UPGRADE_CAP` | The core package's UpgradeCap.                                                                     |
| `ASSET`       | The deposit asset's coin type.                                                                     |
| `SYMBOL`      | A vault's share symbol. Its records are under `deployments/${NETWORK}/vaults/${SYMBOL}`.           |
| `SHARE`       | A vault's share type, `<share package ID>::share::SHARE`.                                          |
| `VAULT`       | A shared Vault.                                                                                    |

The IDs come from the [records](#records). `@0x6` is the Clock and `@0xc` the CoinRegistry. Keep `${...}` braces and the quotes around type arguments: `<` and `>` are redirections in a shell.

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
    share/                  the vault's share package and its Published.toml
    publish-share.json
    create-share.json
    create-vault.json
    configure.json
```

- IDs are read from these files, not copied by hand.
- [scripts/published_toml.jq](../../scripts/published_toml.jq) writes a package's `Published.toml` from its publish or upgrade record. It refuses a network that is neither mainnet, testnet nor in the package's `Move.toml`, and a record that does not follow the file's entry for the network: another chain, a version other than the next or another UpgradeCap. A record already in the file leaves it unchanged.
- Public full nodes prune old transactions, so these files are the lasting record. Current state, such as the latest `CORE` or a vault's Owner, is read from the objects.

Seven shell functions read and keep the records, and read the roles:

| Function                                    | Does                                                                                                                                                      |
| ------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `published <record>`                        | Prints the package the transaction published.                                                                                                             |
| `created <type> <record>`                   | Prints the object it created whose type contains `<type>`.                                                                                                |
| `emitted <type> <field> <record>`           | Prints that field of the event whose type contains `<type>`.                                                                                              |
| `record_publication <package dir> <record>` | Rewrites the package's `Published.toml` from a publish or upgrade. `NETWORK` names the entry, and the active environment must be its chain.               |
| `run_and_record <record> <command>...`      | Runs a client command that executes a transaction and keeps its output in the record.                                                                     |
| `execute_and_record <record> <signature>`   | Executes the signed `tx.b64` through `run_and_record` ([signing](#signing-with-the-mpc-wallet)).                                                          |
| `roles <object>`                            | Prints who holds each role on a Vault or the Registry now, one `<role> <address>` line each. A pending Owner nominee follows the Owner with its deadline. |

The first three fail unless exactly one object or event matches. `run_and_record` stops before executing when the record is empty, when the active environment is not `NETWORK` (mainnet and testnet by their chain ID, any other by the environment's name), or when the record is under `deployments/` and already holds a successful transaction, such as one left from the previous step. A failed transaction is kept too, and the step's rerun replaces it. Define the functions once per session, in the repository root:

```sh
published() { jq -r '[.objectChanges[] | select(.type == "published") | .packageId] | if length == 1 then .[0] else error("\(length) published packages") end' "$1"; }
created() { jq -r --arg type "$1" '[.objectChanges[] | select(.type == "created" and (.objectType | contains($type))) | .objectId] | if length == 1 then .[0] else error("\(length) created objects of type \($type)") end' "$2"; }
emitted() { jq -r --arg type "$1" --arg field "$2" '[.events[]? | select(.type | contains($type)) | .parsedJson[$field]] | if length == 1 then .[0] else error("\(length) events of type \($type)") end' "$3"; }
record_publication() {
  local toml
  toml=$(jq -r -f scripts/published_toml.jq "$2" --arg network "$NETWORK" \
    --arg current "$(cat "$1/Published.toml" 2>/dev/null)" --arg manifest "$(cat "$1/Move.toml")" \
    --arg chain "$(sui client chain-identifier --format hex)" --arg sui "$(sui --version)") \
    && printf '%s\n' "$toml" > "$1/Published.toml"
}
run_and_record() {
  local record="$1" chain
  shift
  if [ -z "${record}" ]; then
    echo "run_and_record: name the record" >&2
    return 1
  fi
  chain=$(sui client chain-identifier --format hex) || return 1
  case "${NETWORK}:${chain}" in
    mainnet:35834a8a | testnet:4c78adac) ;;
    mainnet:* | testnet:*)
      echo "run_and_record: the active environment is chain ${chain}, not ${NETWORK}" >&2
      return 1
      ;;
    *)
      if [ "$(sui client active-env)" != "${NETWORK}" ]; then
        echo "run_and_record: NETWORK is \"${NETWORK}\", not the active environment" >&2
        return 1
      fi
      ;;
  esac
  case "${record}" in
    *deployments/*)
      if jq -e '.effects.status.status == "success"' "${record}" > /dev/null 2>&1; then
        echo "run_and_record: ${record} already holds a successful transaction" >&2
        return 1
      fi
      ;;
  esac
  mkdir -p "$(dirname "${record}")" \
    && "$@" | tee "${record}" | jq -e '.effects.status.status == "success"'
}
execute_and_record() {
  run_and_record "$1" sui client execute-signed-tx --tx-bytes "$(cat tx.b64)" --signatures "$2" --json
}
roles() {
  local object bag fields
  object=$(sui client object "$1" --json) \
    && bag=$(jq -er '.content.roles.members.id // error("the object holds no roles")' <<< "${object}") \
    && fields=$(sui client dynamic-field "${bag}" --limit 50 --json) \
    && jq -r '.content.roles | (.owner // empty | "OwnerRole\t\(.)"), (.pending_owner // empty | "OwnerRole\t\(.nominee)\tnominated until \(.expires_at_ms | tonumber / 1000 | floor | todate)")' <<< "${object}" \
    && jq -r 'if .nextPageToken then error("more than 50 role holders") else .dynamicFields // [] | map("\(.name.name | capture("::(?<role>\\w+)>$").role)\t\(.fieldObject.json.name.pos0)") | sort[] end' <<< "${fields}"
}
```

In a later session, set the IDs from the records:

```sh
CORE_RECORDS="deployments/${NETWORK}/core"
ORIGINAL=$(published "${CORE_RECORDS}/publish.json")
REGISTRY=$(created ::registry::Registry "${CORE_RECORDS}/publish.json")
UPGRADE_CAP=$(created ::package::UpgradeCap "${CORE_RECORDS}/publish.json")
CORE=$(sui client object "${UPGRADE_CAP}" --json | jq -r '.content.package')

VAULT_RECORDS="deployments/${NETWORK}/vaults/${SYMBOL}"
SHARE="$(published "${VAULT_RECORDS}/publish-share.json")::share::SHARE"
VAULT=$(emitted ::events::VaultCreated vault_id "${VAULT_RECORDS}/create-vault.json")
```

## Signing with the MPC wallet

Steps marked **MPC** take three commands; `MPC` is the address the step names. The MPC key is never on the machine that builds the transaction.

```sh
# 1. Simulate. Expect "execution status: success".
sui client ptb <COMMANDS> --sender "@${MPC}" --dry-run

# 2. Build the unsigned transaction. Only the base64 bytes go to stdout.
sui client ptb <COMMANDS> --sender "@${MPC}" --serialize-unsigned-transaction > tx.b64

# 3. Sign tx.b64 with the MPC wallet, then execute it and keep the output in RECORD. Expect "true".
execute_and_record "${RECORD}" <SIGNATURE>
```

- `sui client publish` and `sui client upgrade` take the sender without `@`: `--sender "${MPC}"`.
- The wallet must return a Sui signature over these bytes: base64 of `flag || signature || public key`.
- Step 2 builds the bytes even for a transaction that would abort. Run step 1 first, every time.
- A dry run reports an abort by module and function, such as `MoveAbort(... Identifier("auth") ... Some("new") ...)`, not by error name. Look the module up in the package's sources.
- The bytes fix the gas coin and the versions of the address's owned objects. If the MPC address sends another transaction before step 3, build the bytes again.
- `RECORD` is the file the step names, or `result.json` for a step that names none. `execute_and_record` refuses it as [`run_and_record`](#records) does.
- Check the events each step lists: `jq '.events[]? | {type, parsedJson}' "${RECORD}"`.

Before a session, run `sui client switch --env "${NETWORK}"` and define the [functions](#records).
