# Runbooks

Procedures for the people who operate the Upshift vault contracts on Sui. What each call does is in the [core package README](../../packages/upshift_vault/README.md); these pages give the order of the calls and what to check after each.

| Runbook | Use it |
|---|---|
| [Initial publish](initial-publish.md) | Once per network: publish the core package and set up the protocol roles. |
| [Create a vault](create-vault.md) | For each vault: publish its share currency, create the vault and configure it. |
| [Upgrade](upgrade.md) | For each upgrade of the core package, and to retire earlier versions. |
| [Routine operations](operations.md) | For each vault, as capital moves: send and return capital, report AUM, bring requests forward, finalize them and collect fees. |
| [Settings and roles](settings.md) | When the Owner changes a vault's settings, fees or Owner, and when a protocol role changes hands. |
| [Incident response](incident-response.md) | When a key, an AUM report or the code goes wrong. |

[scripts/test_runbooks.mjs](../../scripts/test_runbooks.mjs) runs these procedures on a local network and signs each step with a key apart from the client, as a wallet does. Run it after changing a runbook or the package. The commands were verified with Sui CLI 1.81.1 and jq 1.8.2.

## Start a session

Every runbook starts from a shell at the repository root, prepared as follows:

1. Set `NETWORK` and the addresses the runbook names ([variables](#shell-variables)), then run `sui client switch --env "${NETWORK}"`.
2. Paste the [functions](#functions).
3. Set the [IDs](#ids-from-the-records) the records already hold: none before the initial publish, then the core's, and a vault's once it is created.

## Shell variables

The commands read these variables. One address may hold several roles.

| Variable | Value |
|---|---|
| `NETWORK` | `mainnet` or `testnet`. |
| `ADMIN` | Address with ProtocolAdminRole; it also holds the core package's UpgradeCap. |
| `CREATOR` | Address with VaultCreatorRole. |
| `OWNER` | Address that owns a vault. |
| `OPERATOR` | Address with OperatorRole on a vault. |
| `CORE` | Latest core package ID. Call functions through it. |
| `ORIGINAL` | Core package ID of the first publish. Name types with it. Equal to `CORE` until the first upgrade. |
| `REGISTRY` | The shared Registry. |
| `UPGRADE_CAP` | The core package's UpgradeCap. |
| `ASSET` | The deposit asset's coin type. |
| `SYMBOL` | A vault's share symbol. Its records are under `deployments/${NETWORK}/vaults/${SYMBOL}`. |
| `SHARE` | A vault's share type, `<share package ID>::share::SHARE`. |
| `VAULT` | A shared Vault. |

The IDs come from the [records](#ids-from-the-records). `@0x6` is the Clock and `@0xc` the CoinRegistry. Keep `${...}` braces and the quotes around type arguments: `<` and `>` are redirections in a shell.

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

## Functions

These shell functions build and keep transactions, and read the records and the roles:

| Function | Does |
|---|---|
| `published <record>` | Prints the package the transaction published. |
| `created <type> <record>` | Prints the object it created whose type contains `<type>`. |
| `emitted <type> <field> <record>` | Prints that field of the event whose type contains `<type>`. |
| `record_publication <package dir> <record>` | Rewrites the package's `Published.toml` from a publish or upgrade. `NETWORK` names the entry, and the active environment must be its chain. |
| `build_tx <sender> <client command>...` | Simulates the transaction and writes its unsigned bytes to `tx.b64` only if the simulation succeeds ([signing](#signing)). |
| `run_and_record <record> <command>...` | Runs a client command that executes a transaction, keeps its output in the record and prints `success` and each event. |
| `execute_and_record <record> <signature>` | Executes the signed `tx.b64` through `run_and_record` ([signing](#signing)). |
| `settings <vault>` | Prints a vault's settings. |
| `roles <object>` | Prints who holds each role on a Vault or the Registry now, one `<role> <address>` line each. A pending Owner nominee follows the Owner with its deadline. |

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
    && "$@" | tee "${record}" \
    | jq -rn 'input | if .effects.status.status == "success" then "success", (.events[]? | "\(.type | sub("<.*"; "") | split("::") | last)\t\(.parsedJson | tojson)") else error("the transaction failed: \(.effects.status | tojson)") end'
}
execute_and_record() {
  run_and_record "$1" sui client execute-signed-tx --tx-bytes "$(cat tx.b64)" --signatures "$2" --json
}
build_tx() {
  local sender="$1" subcommand="$2" result
  shift 2
  rm -f tx.b64
  if [ "${subcommand}" = ptb ]; then sender="@${sender}"; fi
  sui client "${subcommand}" "$@" --sender "${sender}" --dry-run > dry-run.txt || return 1
  result=$(grep -m 1 '^Dry run completed, execution status:' dry-run.txt)
  printf '%s\n' "${result:-build_tx: the simulation printed no status}"
  case "${result}" in
    *"execution status: success") ;;
    *) return 1 ;;
  esac
  sui client "${subcommand}" "$@" --sender "${sender}" --serialize-unsigned-transaction > tx.b64 \
    || { rm -f tx.b64; return 1; }
}
settings() {
  sui client object "$1" --json \
    | jq -e '.content | {paused, queue_attached, subaccount_count, min_deposit, deposit_cap, max_deposit_amount, max_withdrawal_amount, cooldown_ms, fulfillment_window_ms, timelock_delay_ms, aum_limits: (.aum_limits | {increase_bps, decrease_bps, cumulative_increase_bps, cumulative_decrease_bps}), fees: (.fee_state | {management_fee_bps, performance_fee_rate, instant_redemption_fee_bps, watermark_window_ms, fee_collectors, performance_fee_recipients})}'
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

## IDs from the records

Set the core's IDs, then a vault's, which need `SYMBOL`:

```sh
CORE_RECORDS="deployments/${NETWORK}/core"
ORIGINAL=$(published "${CORE_RECORDS}/publish.json")
REGISTRY=$(created ::registry::Registry "${CORE_RECORDS}/publish.json")
UPGRADE_CAP=$(created ::package::UpgradeCap "${CORE_RECORDS}/publish.json")
CORE=$(sui client object "${UPGRADE_CAP}" --json | jq -r '.content.package')

VAULT_RECORDS="deployments/${NETWORK}/vaults/${SYMBOL}"
SHARE="$(published "${VAULT_RECORDS}/publish-share.json")::share::SHARE"
VAULT=$(emitted ::events::VaultCreated vault_id "${VAULT_RECORDS}/create-vault.json")
ASSET=$(jq -er '.events[].type | capture("::events::VaultCreated<(?<asset>.+), ").asset' "${VAULT_RECORDS}/create-vault.json")
```

## Signing

A step whose heading names an address, such as (`OWNER`), takes two commands. `SIGNER` is that address. Building needs no key, so the key stays with its wallet.

```sh
# 1. Simulate. Only a successful simulation writes the unsigned bytes to tx.b64.
build_tx "${SIGNER}" ptb <COMMANDS>

# 2. Sign tx.b64, then execute it and keep the output in RECORD.
execute_and_record "${RECORD}" <SIGNATURE>
```

- `build_tx` prints the simulation's status and keeps the whole simulation in `dry-run.txt`. Read its events and balance changes before signing.
- An abort is reported by module and function, such as `MoveAbort(... Identifier("auth") ... Some("new") ...)`, not by error name. Look the module up in the package's sources.
- `<SIGNATURE>` is a Sui signature in base64, from an MPC wallet, from a multisig through `sui keytool multi-sig-combine-partial-sig`, or from a key in the client's keystore: `sui keytool sign --address "${SIGNER}" --data "$(cat tx.b64)" --json | jq -r .suiSignature`.
- The bytes fix the gas coin and the versions of the address's owned objects. If `SIGNER` sends another transaction before step 2, build again.
- `RECORD` is the file the step names, or `result.json` for a step that names none. `execute_and_record` prints `success`, then each event; each step names the events to check.
