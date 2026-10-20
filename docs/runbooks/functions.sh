# Shell functions for the runbooks in this directory, for bash and zsh. Source this file once per
# shell, from the repository root: source docs/runbooks/functions.sh
# What each function does: README.md, "Functions".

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
    | jq -Rrn '[inputs] | join("\n") | . as $text | (fromjson? // null) | if type != "object" then error("the client printed no transaction: \($text)") elif .effects.status.status == "success" then "success", (.events[]? | "\(.type | sub("<.*"; "") | split("::") | last)\t\(.parsedJson | tojson)") else error("the transaction failed: \(.effects.status | tojson)") end'
}
execute_and_record() {
  if [ ! -s tx.b64 ] || [ -z "$2" ]; then
    echo "execute_and_record: give the record and the signature, where build_tx wrote tx.b64" >&2
    return 1
  fi
  run_and_record "$1" sui client execute-signed-tx --tx-bytes "$(cat tx.b64)" --signatures "$2" --json
}
build_tx() {
  local sender="$1" subcommand="$2" result errors
  shift 2
  rm -f tx.b64
  if [ "${subcommand}" = ptb ]; then sender="@${sender}"; fi
  if ! sui client "${subcommand}" "$@" --sender "${sender}" --dry-run > dry-run.txt 2>&1; then
    cat dry-run.txt >&2
    return 1
  fi
  result=$(grep -m 1 '^Dry run completed, execution status:' dry-run.txt)
  printf '%s\n' "${result:-build_tx: the simulation printed no status; see dry-run.txt}"
  case "${result}" in
    *"execution status: success") ;;
    *) return 1 ;;
  esac
  if ! errors=$(sui client "${subcommand}" "$@" --sender "${sender}" --serialize-unsigned-transaction 2>&1 > tx.b64); then
    printf '%s\n' "${errors}" >&2
    rm -f tx.b64
    return 1
  fi
  echo "build_tx: wrote tx.b64. Sign it, then run execute_and_record."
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
