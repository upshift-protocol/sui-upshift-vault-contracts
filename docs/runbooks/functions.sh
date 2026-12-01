# Shell functions for the runbooks in this directory, for bash and zsh. Source this file once per
# shell, from the repository root: source docs/runbooks/functions.sh
# What each function does: README.md, "Functions".

# An interactive zsh reads "#" as the start of a comment only with this option, and the runbooks'
# blocks have comments.
if [ -n "${ZSH_VERSION-}" ]; then setopt interactive_comments; fi

# The Sui CLI that CI runs and the runbooks are verified with. Change it with the pins in
# .github/workflows/ci.yml.
SUI_CLI_VERSION=1.84.0
check_sui() {
  local version
  version=$(sui --version) || return 1
  case "${version}" in
    "sui ${SUI_CLI_VERSION}-"*) ;;
    *)
      echo "check_sui: ${version} is not Sui CLI ${SUI_CLI_VERSION}, which CI runs and the runbooks are verified with; install that version first" >&2
      return 1
      ;;
  esac
}

published() { jq -r '[.objectChanges[] | select(.type == "published") | .packageId] | if length == 1 then .[0] else error("\(length) published packages") end' "$1"; }
created() { jq -r --arg type "$1" '[.objectChanges[] | select(.type == "created" and (.objectType | contains($type))) | .objectId] | if length == 1 then .[0] else error("\(length) created objects of type \($type)") end' "$2"; }
succeeded() { jq -e '.effects.status.status == "success"' "$1" > /dev/null 2>&1; }
emitted() { jq -r --arg type "$1" --arg field "$2" '[.events[]? | select(.type | contains($type)) | .parsedJson[$field]] | if length == 1 then .[0] else error("\(length) events of type \($type)") end' "$3"; }
# The lines of a Published.toml's entry for NETWORK.
_entry() { awk -v entry="[published.${NETWORK}]" '$0 == entry { found = 1; next } /^\[/ { found = 0 } found' "$1"; }
record_publication() {
  local toml current
  current=$(cat "$1/Published.toml" 2>/dev/null || true)
  toml=$(jq -r -f scripts/published_toml.jq "$2" --arg network "$NETWORK" \
    --arg current "${current}" --arg manifest "$(cat "$1/Move.toml")" \
    --arg chain "$(sui client chain-identifier --format hex)" --arg sui "$(sui --version)") || return 1
  if [ "${toml}" = "${current}" ]; then
    echo "record_publication: $1/Published.toml already holds this record"
    return 0
  fi
  printf '%s\n' "$toml" > "$1/Published.toml" || return 1
  echo "record_publication: $1/Published.toml, [published.${NETWORK}]:"
  _entry "$1/Published.toml" | grep -E '^(published-at|version) '
}
# Whether NETWORK is the client's active environment: mainnet and testnet by their chain, any other
# by the environment's name. $1 names the caller in the message.
_on_network() {
  local chain
  chain=$(sui client chain-identifier --format hex) || return 1
  case "${NETWORK}:${chain}" in
    mainnet:35834a8a | testnet:4c78adac) ;;
    mainnet:* | testnet:*)
      echo "$1: the active environment is chain ${chain}, not ${NETWORK}" >&2
      return 1
      ;;
    *:35834a8a | *:4c78adac)
      echo "$1: NETWORK is \"${NETWORK}\", but the active environment is the mainnet or testnet chain" >&2
      return 1
      ;;
    *)
      if [ "$(sui client active-env)" != "${NETWORK}" ]; then
        echo "$1: NETWORK is \"${NETWORK}\", not the active environment" >&2
        return 1
      fi
      ;;
  esac
}
# Whether a transaction may be kept in the record $2: it is named, on NETWORK, and not a step that
# succeeded already.
_recordable() {
  if [ -z "$2" ]; then
    echo "$1: name the record" >&2
    return 1
  fi
  if [ "$(dirname "$2")" = / ]; then
    echo "$1: $2 is at the filesystem root; a variable in its path is not set" >&2
    return 1
  fi
  _on_network "$1" || return 1
  case "$2" in
    *deployments/*)
      if succeeded "$2"; then
        echo "$1: $2 already holds a successful transaction" >&2
        return 1
      fi
      ;;
  esac
}
run_and_record() {
  local record="$1"
  shift
  _recordable run_and_record "${record}" || return 1
  mkdir -p "$(dirname "${record}")" \
    && "$@" | tee "${record}" \
    | jq -Rrn '[inputs] | join("\n") | . as $text | (fromjson? // null) | if type != "object" then error("the client printed no transaction: \($text)") elif .effects.status.status == "success" then "success", (.events[]? | "\(.type | sub("<.*"; "") | split("::") | last)\t\(.parsedJson | tojson)") else error("the transaction failed: \(.effects.status | tojson)") end'
}
execute_and_record() {
  local code
  if [ ! -s tx.b64 ]; then
    echo "execute_and_record: no tx.b64 here; build_tx did not write one" >&2
    return 1
  fi
  if [ -z "$2" ]; then
    echo "execute_and_record: no signature; SIGNATURE is not set" >&2
    return 1
  fi
  _recordable execute_and_record "$1" || return 1
  run_and_record "$1" sui client execute-signed-tx --tx-bytes "$(cat tx.b64)" --signatures "$2" --json
  code=$?
  # Bytes that reached the chain cannot run again, so the next step builds its own.
  if jq -e .effects "$1" > /dev/null 2>&1; then rm -f tx.b64; fi
  return "${code}"
}
# An address given as such, or by the name of the variable that holds it, such as OWNER.
_address() {
  local value
  if [ -z "$2" ]; then
    echo "$1: name the signer" >&2
    return 1
  fi
  case "$2" in
    0x*[!0-9a-fA-F]* | 0x) ;;
    0x*) value="$2" ;;
    [A-Za-z_]*[!A-Za-z0-9_]*) ;;
    [A-Za-z_]*) eval "value=\${$2-}" ;;
  esac
  case "$2" in
    0x*[!0-9a-fA-F]* | 0x | [A-Za-z_]*[!A-Za-z0-9_]* | [!0A-Za-z_]* | 0[!x]*)
      echo "$1: $2 is neither an address nor a variable's name" >&2
      return 1
      ;;
  esac
  if [ -z "${value}" ]; then
    echo "$1: $2 is not set" >&2
    return 1
  fi
  printf '%s\n' "${value}"
}
# The runbooks' IDs and addresses that are not set now.
_unset() {
  local name value names=""
  for name in NETWORK CORE ORIGINAL REGISTRY UPGRADE_CAP SYMBOL ASSET SHARE_PACKAGE CREATOR_CAP SHARE \
    TREASURY_CAP METADATA_CAP SHARE_CURRENCY ASSET_CURRENCY VAULT ADMIN CREATOR OWNER OPERATOR; do
    eval "value=\${${name}-}"
    [ -n "${value}" ] || names="${names}${names:+, }${name}"
  done
  printf '%s\n' "${names:-none of the IDs and addresses, so a value of the step itself is missing}"
}
build_tx() {
  local sender subcommand="$2" result errors arg
  rm -f tx.b64
  sender=$(_address build_tx "$1") || return 1
  shift 2
  # An unset variable leaves an argument such as "@", "::vault::..." or "<,${SHARE}>".
  for arg in "$@"; do
    case "${arg}" in
      "" | @ | ::* | *"<,"* | *",,"* | *",>"* | *"<>"* | *"<::"* | *",::"* | *"@]"* | *"@,"*)
        echo "build_tx: \"${arg}\" lacks a value. Not set now: $(_unset)" >&2
        return 1
        ;;
    esac
  done
  _on_network build_tx || return 1
  if [ "${subcommand}" = ptb ]; then sender="@${sender}"; fi
  if ! errors=$(sui client "${subcommand}" "$@" --sender "${sender}" --serialize-unsigned-transaction 2>&1 > tx.b64); then
    printf '%s\n' "${errors}" >&2
    rm -f tx.b64
    return 1
  fi
  # Simulate the very bytes that will be signed.
  if ! sui client serialized-tx "$(cat tx.b64)" --dry-run > dry-run.txt 2>&1; then
    cat dry-run.txt >&2
    rm -f tx.b64
    return 1
  fi
  result=$(grep -m 1 '^Dry run completed, execution status:' dry-run.txt)
  printf '%s\n' "${result:-build_tx: the simulation printed no status; see dry-run.txt}"
  case "${result}" in
    *"execution status: success") ;;
    *)
      rm -f tx.b64
      return 1
      ;;
  esac
  echo "build_tx: wrote tx.b64, the bytes it simulated. Sign them, then run execute_and_record."
}
# The decimals of an asset's Currency, once the object is shown to be the Currency of that asset.
asset_decimals() {
  sui client object "$1" --json | jq -er --arg asset "$2" '
    def short: gsub("0x0+(?=[0-9a-fA-F])"; "0x");
    ("0x2::coin_registry::Currency<\($asset)>" | short) as $type
    | if (.objType | short) == $type then .content.decimals | floor
      else error("\(.objectId) is a \(.objType), not \($type)") end'
}
# The value of an object's dynamic field whose name has type $2, and with $3 the address that the
# name holds, or null. The pages are read until it is found and none is kept, as every withdrawal
# request leaves a field on its vault for good.
_dynamic_field() {
  local page value token
  local -a cursor
  while page=$(sui client dynamic-field "$1" --limit 1000 "${cursor[@]}" --json) \
    && value=$(jq -c --arg type "$2" --arg addr "${3-}" 'first(.dynamicFields[]? | select(.name.name == $type and ($addr == "" or (.fieldObject.json.name.pos0 | ascii_downcase) == $addr)) | .fieldObject.json.value) // null' <<< "${page}") \
    && token=$(jq -r '.nextPageToken // empty' <<< "${page}"); do
    if [ "${value}" != null ] || [ -z "${token}" ]; then
      printf '%s\n' "${value}"
      return 0
    fi
    cursor=(--cursor "${token}")
  done
  return 1
}
# A scheduled management fee rate is read from the vault's dynamic field, as old events can be pruned.
settings() {
  local object key change
  object=$(sui client object "$1" --json) \
    && key=$(jq -er '.objType | sub("::vault::Vault<.*"; "::vault::MgmtFeeKey")' <<< "${object}") \
    && change=$(_dynamic_field "$1" "${key}") \
    && jq -e --argjson change "${change}" '
      ($change | if . then {bps: .value, from: (.ready_at_ms | tonumber / 1000 | floor | todate),
        until: (.expires_at_ms | tonumber / 1000 | floor | todate)} else null end) as $pending
      | {vault: .objectId, type: .objType} + (.content | {paused, queue_attached, subaccount_count, min_deposit, deposit_cap, max_deposit_amount, max_withdrawal_amount, cooldown_ms, fulfillment_window_ms, timelock_delay_ms, aum_limits: (.aum_limits | {increase_bps, decrease_bps, cumulative_increase_bps, cumulative_decrease_bps}), fees: (.fee_state | {management_fee_bps, pending_management_fee: $pending, performance_fee_rate, instant_redemption_fee_bps, watermark_window_ms, fee_collectors, performance_fee_recipients})})' <<< "${object}"
}
roles() {
  local object bag fields
  object=$(sui client object "$1" --json) \
    && bag=$(jq -er '.content.roles.members.id // error("the object holds no roles")' <<< "${object}") \
    && fields=$(sui client dynamic-field "${bag}" --limit 50 --json) \
    && jq --argjson fields "${fields}" '
      if $fields.nextPageToken then error("more than 50 role holders") else . end
      | {object: .objectId, type: .objType, owner: .content.roles.owner,
        pending_owner: (.content.roles.pending_owner
          | if . then {nominee, until: (.expires_at_ms | tonumber / 1000 | floor | todate)} else null end),
        roles: ($fields.dynamicFields // []
          | map({role: (.name.name | capture("::(?<role>\\w+)>$").role), address: .fieldObject.json.name.pos0})
          | group_by(.role) | map({key: .[0].role, value: (map(.address) | sort)}) | from_entries)}' <<< "${object}"
}
# The key names the address in full, so a short address is padded to 64 digits first.
allocation() {
  local holder object key entry
  holder=$(_address allocation "$2") \
    && holder=$(jq -rn --arg addr "${holder}" '$addr | ascii_downcase | ltrimstr("0x") | "0x" + ((("0" * 64) + .)[-64:])') \
    && object=$(sui client object "$1" --json) \
    && key=$(jq -er '.objType | sub("::vault::Vault<.*"; "::pas_state::AllocationKey")' <<< "${object}") \
    && entry=$(_dynamic_field "$1" "${key}" "${holder}") \
    && jq -n --arg holder "${holder}" --argjson entry "${entry}" '{holder: $holder} + ($entry // {bps: "0", deposited: "0"})'
}
sign_tx() {
  local signer signature
  if [ ! -s tx.b64 ]; then
    echo "sign_tx: no tx.b64 here; build_tx did not write one" >&2
    return 1
  fi
  signer=$(_address sign_tx "$1") || return 1
  if ! signature=$(sui keytool sign --address "${signer}" --data "$(cat tx.b64)" --json | jq -er .suiSignature); then
    echo "sign_tx: keytool could not sign as ${signer}. If its key is not in the client's keystore, sign tx.b64 with its wallet and set SIGNATURE to the signature in base64." >&2
    return 1
  fi
  printf '%s\n' "${signature}"
}
load_ids() {
  # DEPLOYMENTS moves the records elsewhere, as scripts/e2e does for each run.
  local root="${DEPLOYMENTS:-deployments/${NETWORK}}" core vault
  core="${root}/core"
  if [ -z "${NETWORK}" ]; then
    echo "load_ids: set NETWORK first" >&2
    return 1
  fi
  unset CORE ORIGINAL REGISTRY UPGRADE_CAP
  # ASSET stays: before the vault exists, create-vault sets it by hand.
  unset SHARE_PACKAGE CREATOR_CAP TREASURY_CAP METADATA_CAP SHARE_CURRENCY SHARE VAULT
  if succeeded "${core}/publish.json"; then
    ORIGINAL=$(published "${core}/publish.json") \
      && REGISTRY=$(created ::registry::Registry "${core}/publish.json") \
      && UPGRADE_CAP=$(created ::package::UpgradeCap "${core}/publish.json") \
      && CORE=$(sui client object "${UPGRADE_CAP}" --json | jq -er '.content.package') || return 1
    printf 'CORE=%s\nORIGINAL=%s\nREGISTRY=%s\nUPGRADE_CAP=%s\n' "${CORE}" "${ORIGINAL}" "${REGISTRY}" "${UPGRADE_CAP}"
  fi
  [ -n "$1" ] || return 0
  vault="${root}/vaults/$1"
  if [ ! -d "${vault}" ]; then
    echo "load_ids: no records for $1 on ${NETWORK} yet"
  fi
  if succeeded "${vault}/publish-share.json"; then
    SHARE_PACKAGE=$(published "${vault}/publish-share.json") \
      && CREATOR_CAP=$(created ::ShareCreatorCap "${vault}/publish-share.json") || return 1
    printf 'SHARE_PACKAGE=%s\nCREATOR_CAP=%s\n' "${SHARE_PACKAGE}" "${CREATOR_CAP}"
  fi
  if succeeded "${vault}/create-share.json"; then
    TREASURY_CAP=$(created ::coin::TreasuryCap "${vault}/create-share.json") \
      && METADATA_CAP=$(created ::coin_registry::MetadataCap "${vault}/create-share.json") \
      && SHARE_CURRENCY=$(created ::coin_registry::Currency "${vault}/create-share.json") \
      && SHARE=$(jq -er '[.objectChanges[] | select(.type == "created") | .objectType | capture("::coin::TreasuryCap<(?<share>.+)>$").share] | if length == 1 then .[0] else error("\(length) TreasuryCaps") end' "${vault}/create-share.json") || return 1
    printf 'TREASURY_CAP=%s\nMETADATA_CAP=%s\nSHARE_CURRENCY=%s\nSHARE=%s\n' "${TREASURY_CAP}" "${METADATA_CAP}" "${SHARE_CURRENCY}" "${SHARE}"
  fi
  if succeeded "${vault}/create-vault.json"; then
    VAULT=$(emitted ::events::VaultCreated vault_id "${vault}/create-vault.json") \
      && ASSET=$(jq -er '.events[].type | capture("::events::VaultCreated<(?<asset>.+), ").asset' "${vault}/create-vault.json") || return 1
    printf 'VAULT=%s\nASSET=%s\n' "${VAULT}" "${ASSET}"
  fi
}
# The version that a package's Published.toml records for NETWORK, or nothing.
_recorded_version() { _entry "$1/Published.toml" 2> /dev/null | awk '$1 == "version" { print $3 }'; }
upgrade_record() {
  local cap recorded
  cap=$(sui client object "${UPGRADE_CAP}" --json | jq -er '.content.version') || return 1
  recorded=$(_recorded_version packages/upshift_vault)
  if [ "${recorded}" != "${cap}" ]; then
    echo "upgrade_record: the UpgradeCap is at version ${cap}, but Published.toml records ${recorded:-no version} for ${NETWORK}; record the last upgrade first" >&2
    return 1
  fi
  printf 'deployments/%s/core/upgrade-%s.json\n' "${NETWORK}" "$((cap + 1))"
}
release_tag() {
  local directory="${1:-packages/upshift_vault}" version
  version=$(_recorded_version "${directory}")
  case "${version}" in
    "" | *[!0-9]*)
      echo "release_tag: ${directory}/Published.toml has no version for [published.${NETWORK:-<NETWORK unset>}]; record the publication first" >&2
      return 1
      ;;
  esac
  printf 'release/%s/v%s\n' "${NETWORK}" "${version}"
}
