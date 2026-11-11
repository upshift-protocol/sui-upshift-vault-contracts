# Shared by every curator script. It loads curator.env, checks the network, keeps this run's records
# under runs/<network>/current/ and builds on the runbooks' functions: every transaction is built,
# dry-run on the bytes that will be signed, signed by the named address and kept as a record.
# Written for bash 3.2, the macOS default.

CURATOR_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# A relative CURATOR_CONFIG names a file from where the runner is, before the move to the root.
case "${CURATOR_CONFIG-}" in "" | /*) ;; *) CURATOR_CONFIG="${PWD}/${CURATOR_CONFIG}" ;; esac
cd "${CURATOR_ROOT}" || exit 1
CURATOR=scripts/curator
source docs/runbooks/functions.sh

die() {
  echo "$(basename "$0"): $*" >&2
  exit 1
}
note() { echo "-- $*"; }

CURATOR_CONFIG="${CURATOR_CONFIG:-${CURATOR}/curator.env}"
[ -f "${CURATOR_CONFIG}" ] || die "no ${CURATOR_CONFIG}: copy ${CURATOR}/curator.example.env to it and fill it in"
# shellcheck source=/dev/null
source "${CURATOR_CONFIG}"

case "${NETWORK-}" in
  localnet | testnet | mainnet) ;;
  *) die "set NETWORK in ${CURATOR_CONFIG} to localnet, testnet or mainnet" ;;
esac
# Mainnet spends real funds and can publish over nothing twice: it is opt-in for each command.
if [ "${NETWORK}" = mainnet ] && [ "${CURATOR_MAINNET-}" != 1 ]; then
  die "NETWORK is mainnet: rerun with CURATOR_MAINNET=1 in the environment to confirm"
fi
_on_network "$(basename "$0")" || die "switch the CLI first: sui client switch --env ${NETWORK}"

# The network's USDC and PAS objects. localnet has neither: curator.env names them.
case "${NETWORK}" in
  testnet)
    : "${ASSET:=0xa1ec7fc00a6f40db9693ad1415d0c193ad3906494428cf252621037bd7117e29::usdc::USDC}"
    : "${ASSET_CURRENCY:=0xce3bcf36c28c6fcea2b307f52f441ac297d14797d6a4da106fdf423162d7149d}"
    : "${PAS_NAMESPACE:=0xf7c77ac8bbbdf47f7b1cf8ac8aa489cfc4dff25847f3e2e1db53bde5c454be2b}"
    : "${PAS_TEMPLATES:=0x094eabbc951fd6284adc8ca20534f59df892f3a60c277fd8e9db62207a07c529}"
    ;;
  mainnet)
    : "${ASSET:=0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC}"
    : "${ASSET_CURRENCY:=0x75cfbbf8c962d542e99a1d15731e6069f60a00db895407785b15d14f606f2b4a}"
    : "${PAS_NAMESPACE:=0xf4d3d9ecc611dcb361aae1548ff08792da4bf9d8a78b1398dbdc601e1e3b118e}"
    : "${PAS_TEMPLATES:=0x5afadef1b6bc6c01bc9c2a5869134743d5a61e95a3c8d3a338c7b212e4e9c673}"
    ;;
esac
# curator.env may set ASSET; load_ids keeps it, as create-vault needs it before the vault exists.
CONFIG_ASSET="${ASSET-}"
SUI_TYPE=0x2::sui::SUI
# Spelled out: in a UTF-8 locale, bash 3.2 lets the range [A-Z] match lowercase letters too.
UPPER=ABCDEFGHIJKLMNOPQRSTUVWXYZ

RUN_ROOT="${CURATOR}/runs/${NETWORK}"
RUN="${RUN_ROOT}/current"
DEPLOYMENTS="${RUN}/deployments"
CORE_PACKAGE=packages/upshift_vault
# Every role in curator.env; all but FEE_RECIPIENT sign, so need SUI for gas.
ROLES="ADMIN CREATOR OWNER OPERATOR PAUSER SUBACCOUNT FEE_RECIPIENT USER_A USER_B FINALIZER"

# A y/N question. CURATOR_YES=1 answers yes off mainnet, so that a test or CI can run unattended.
confirm() {
  local answer
  if [ "${CURATOR_YES-}" = 1 ] && [ "${NETWORK}" != mainnet ]; then return 0; fi
  [ -r /dev/tty ] || die "$1: needs an answer, and there is no terminal (set CURATOR_YES=1 off mainnet)"
  printf '%s [y/N] ' "$1" > /dev/tty
  read -r answer < /dev/tty
  case "${answer}" in y | Y | yes) return 0 ;; *) return 1 ;; esac
}

# typed PHRASE: the runner types PHRASE exactly. Used for mainnet's irreversible steps; nothing
# answers it for them.
typed() {
  local answer
  [ -r /dev/tty ] || die "type \"$1\" to go on, from a terminal"
  printf 'Type "%s" to go on: ' "$1" > /dev/tty
  read -r answer < /dev/tty
  [ "${answer}" = "$1" ] || die "stopped: \"${answer}\" is not \"$1\""
}

# sign SIGNER: with the CLI keystore when it holds the key; otherwise the runner signs tx.b64
# elsewhere (Ledger, multisig, custody) and pastes the signature.
sign() {
  local signature
  if signature=$(sign_tx "$1" 2> /dev/null); then
    printf '%s\n' "${signature}"
    return 0
  fi
  [ -r /dev/tty ] || {
    echo "sign: the keystore has no key for $1, and there is no terminal to paste a signature" >&2
    return 1
  }
  {
    echo "The keystore has no key for $1 ($(_address sign "$1")). Sign these bytes with its wallet:"
    cat tx.b64
    printf 'Paste the base64 signature: '
  } > /dev/tty
  read -r signature < /dev/tty
  [ -n "${signature}" ] || return 1
  printf '%s\n' "${signature}"
}

# The gas lines of the last dry run, for the summary before a mainnet signature.
_gas_summary() { grep -iE "computation cost|storage cost|storage rebate" dry-run.txt 2> /dev/null | sed 's/[│|]//g; s/^ *//' || true; }

# step SIGNER RECORD <client subcommand and args>...: one transaction. A record that holds a
# success is skipped, so a script resumes where it stopped.
step() {
  local signer="$1" record="$2" signature status=0
  shift 2
  if succeeded "${record}"; then
    echo "skip ${record#"${RUN}"/}: done already"
    return 0
  fi
  echo "== ${record#"${RUN}"/} (signed by ${signer})"
  mkdir -p "$(dirname "${record}")"
  # build_tx writes tx.b64 at the repository root, where a runbook's bytes may await signatures.
  # A copy in the run marks the bytes as this run's; any others are left alone.
  if [ -e tx.b64 ] && ! cmp -s tx.b64 "${RUN}/tx.b64"; then
    die "tx.b64 holds unsigned bytes this run did not build; sign them or move them away first"
  fi
  build_tx "${signer}" "$@" || {
    rm -f "${RUN}/tx.b64"
    return 1
  }
  cp tx.b64 "${RUN}/tx.b64"
  if [ "${NETWORK}" = mainnet ] || [ -n "${CONFIRM_EACH-}" ]; then
    echo "   signer ${signer} $(_address step "${signer}")"
    _gas_summary | sed 's/^/   /'
    if ! confirm "Sign and execute ${record##*/}?"; then
      rm -f tx.b64 "${RUN}/tx.b64"
      die "stopped before signing ${record##*/}"
    fi
  fi
  signature=$(sign "${signer}") || return 1
  execute_and_record "${record}" "${signature}" || status=$?
  # execute_and_record removes tx.b64 once the transaction executed, whether it succeeded or not.
  [ -e tx.b64 ] || rm -f "${RUN}/tx.b64"
  return "${status}"
}

# withdraw TYPE AMOUNT: a PTB input that draws AMOUNT of TYPE from the sender's address balance.
withdraw() { printf 'withdrawal<%s>(%s)' "$1" "$2"; }

# The SUI a wallet's Coin objects and address balance hold, for one coin type.
# The jq filters read one _balance_json, so a caller that needs several makes one CLI call.
_balance_json() { sui client balance "$1" --coin-type "$2" --with-coins --json 2> /dev/null; }
_ADDRESS_BALANCE='.[0][0].balance.addressBalance // 0'
_COIN_TOTAL='[.[0][0].coins[]?.balance | tonumber] | add // 0'
# Its Coin<TYPE> objects, largest first.
_COIN_IDS='.[0][0].coins // [] | sort_by(.balance | tonumber) | reverse | .[].coinObjectId'
address_balance() { _balance_json "$1" "$2" | jq -r "${_ADDRESS_BALANCE}"; }
coin_total() { _balance_json "$1" "$2" | jq -r "${_COIN_TOTAL}"; }
# total_balance OWNER TYPE: its address balance plus its Coin objects.
total_balance() {
  local address coins
  read -r address coins < <(_balance_json "$1" "$2" | jq -r "[(${_ADDRESS_BALANCE}), (${_COIN_TOTAL})] | @tsv")
  echo $((${address:-0} + ${coins:-0}))
}

# payment WHO TYPE AMOUNT NAME: appends to ARGS the PTB commands that make a Coin<TYPE> of AMOUNT
# from WHO's address balance or else from its Coin objects (a faucet sends Coin objects), and sets
# PAYMENT to the PTB argument that names that coin: NAME, or NAME.0 after a split.
payment() {
  local type="$2" amount="$3" name="$4" owner balances first="" rest="" id
  owner=$(_address payment "$1") || return 1
  balances=$(_balance_json "${owner}" "${type}")
  if [ "$(jq -r "${_ADDRESS_BALANCE}" <<< "${balances}")" -ge "${amount}" ]; then
    ARGS+=(--move-call 0x2::coin::redeem_funds "<${type}>" "$(withdraw "${type}" "${amount}")" --assign "${name}")
    PAYMENT="${name}"
    return 0
  fi
  PAYMENT="${name}.0"
  if [ "$(jq -r "${_COIN_TOTAL}" <<< "${balances}")" -lt "${amount}" ]; then
    echo "payment: $1 holds less than ${amount} of ${type##*::}, in Coin objects or its address balance" >&2
    return 1
  fi
  if [ "${type}" = "${SUI_TYPE}" ]; then
    ARGS+=(--split-coins gas "[${amount}]" --assign "${name}")
    return 0
  fi
  for id in $(jq -r "${_COIN_IDS}" <<< "${balances}"); do
    if [ -z "${first}" ]; then first="${id}"; else rest="${rest}${rest:+, }@${id}"; fi
  done
  if [ -n "${rest}" ]; then ARGS+=(--merge-coins "@${first}" "[${rest}]"); fi
  ARGS+=(--split-coins "@${first}" "[${amount}]" --assign "${name}")
}

# The vault this run made, with its IDs, roles and kind. SYMBOL comes from 03_create_vault.sh.
# Returns 1 with a message rather than exiting, so that status.sh and reset.sh can go on without it.
use_vault() {
  local symbol="${1:-$(cat "${RUN}/symbol" 2> /dev/null)}" problem=""
  if [ -z "${symbol}" ]; then
    problem="no vault in this run yet: run 03_create_vault.sh"
  else
    SYMBOL="${symbol}"
    if ! load_ids "${SYMBOL}" > /dev/null; then
      problem="cannot read the records of ${SYMBOL}"
    elif [ -z "${VAULT-}" ]; then
      problem="${SYMBOL} has no vault yet: finish 03_create_vault.sh"
    else
      KIND=$(cat "${DEPLOYMENTS}/vaults/${SYMBOL}/kind")
      if [ "${KIND}" = pas ] && ! pas_ids; then problem="cannot read the PAS package or the vault's Policy"; fi
    fi
  fi
  [ -z "${problem}" ] && return 0
  echo "$(basename "$0"): ${problem}" >&2
  return 1
}
vt() { printf '<%s,%s>' "${ASSET}" "${SHARE}"; }
mode() {
  if [ "$(sui client object "${VAULT}" --json | jq -r '.content.queue_attached')" = true ]; then
    echo queued
  else
    echo instant
  fi
}

# pas_ids: the latest PAS package, from the UpgradeCap the Namespace names, and the vault's Policy.
pas_ids() {
  local cap
  cap=$(sui client object "${PAS_NAMESPACE}" --json | jq -er '.content.upgrade_cap_id') \
    && PAS=$(sui client object "${cap}" --json | jq -er '.content.package') \
    && POLICY=$(emitted ::events::PasVaultCreated policy_id "${DEPLOYMENTS}/vaults/${SYMBOL}/create-vault.json")
}

# auth_args ROLE NAME: the PTB commands that take the vault's Auth for ROLE (Owner, Operator,
# Pauser) as NAME.
auth_args() {
  ARGS+=(--move-call "${CORE}::vault::auth<${ASSET},${SHARE},${ORIGINAL}::roles::$1Role>" "@${VAULT}" "@${REGISTRY}" --assign "$2")
}

# The PAS Account of WHO, from the record of its creation in this run, or ACCOUNT_<WHO> in
# curator.env for one made elsewhere.
account_of() {
  local record="${RUN}/accounts/$1.json" preset
  # Accounts are recorded by curator.env name; the check also keeps eval to a variable name.
  case "$1" in "" | [!${UPPER}]* | *[!${UPPER}0123456789_]*)
    echo "account_of: \"$1\" is not a curator.env name, such as USER_A" >&2
    return 1
    ;;
  esac
  eval "preset=\${ACCOUNT_$1-}"
  if [ -n "${preset}" ]; then
    echo "${preset}"
  elif succeeded "${record}"; then
    created ::account::Account "${record}"
  else
    echo "account_of: $1 has no PAS account in this run; run: 04_user.sh account --as $1" >&2
    return 1
  fi
}

# deposit_args WHO: appends the deposit of PAYMENT, with the shares to WHO's PAS account or address.
deposit_args() {
  if [ "${KIND}" = pas ]; then
    ARGS+=(--move-call "${CORE}::pas_entry::deposit$(vt)" "@${VAULT}" "@${REGISTRY}" "${PAYMENT}" "@$(account_of "$1")" 0)
  else
    ARGS+=(--move-call "${CORE}::coin_entry::deposit$(vt)" "@${VAULT}" "@${REGISTRY}" "${PAYMENT}" --assign shares
      --transfer-objects "[shares]" "@$(_address deposit "$1")")
  fi
}

# Every record of this run; share/ holds the share package and its build output, not records.
_records() { find "${RUN}" -path "${RUN}/share" -prune -o -name '*.json' -type f -print 2> /dev/null | sort; }

# _requests WHO: "owner_request_id request_id" for each request WHO made in this run, from the
# WithdrawalRequested events of its records.
_requests() {
  local owner record
  owner=$(_address requests "$1") || return 1
  for record in $(_records); do
    jq -r --arg owner "${owner}" '.events[]? | select((.type | contains("::events::WithdrawalRequested<")) and .parsedJson.owner == $owner) | "\(.parsedJson.owner_request_id) \(.parsedJson.request_id)"' "${record}" 2> /dev/null
  done
}
# The request id that a request op's record made.
recorded_request_id() { emitted ::events::WithdrawalRequested owner_request_id "$1"; }
# request_object WHO ID: the WithdrawalRequest that WHO made with the numeric ID.
request_object() {
  local found
  found=$(_requests "$1" | awk -v id="$2" '$1 == id && !found { print $2; found = 1 }')
  if [ -z "${found}" ]; then
    echo "request_object: $1 made no request $2 in this run" >&2
    return 1
  fi
  echo "${found}"
}
# next_request_id WHO: one above the highest numeric ID WHO used; an ID is never reused, even after
# its request closes.
next_request_id() { _requests "$1" | sort -n | tail -1 | awk '{ print $1 + 1 } END { if (NR == 0) print 1 }'; }
# open_requests WHO: the numeric IDs of WHO's requests whose object still exists.
open_requests() {
  local id object
  _requests "$1" | sort -n -u | while read -r id object; do
    if sui client object "${object}" --json > /dev/null 2>&1; then echo "${id}"; fi
  done
}

# Activity scripts: run_op RECORD_NAME OP ARGS... calls op_<OP>. With `all`, each op has a fixed
# record name so that a rerun skips what succeeded; a manual op gets the next number in ops/.
OP_COUNTER_FILE="${RUN}/ops/.counter"
run_op() {
  local name="$1" op="$2" fn
  shift 2
  fn="op_$(printf '%s' "${op}" | tr '-' '_')"
  declare -F "${fn}" > /dev/null || die "unknown operation \"${op}\": see --list"
  if [ -z "${name}" ]; then
    mkdir -p "${RUN}/ops"
    local n
    n=$(($(cat "${OP_COUNTER_FILE}" 2> /dev/null || echo 0) + 1))
    echo "${n}" > "${OP_COUNTER_FILE}"
    name="ops/$(printf '%03d' "${n}")-${op}"
  fi
  OP_RECORD="${RUN}/${name}.json"
  if succeeded "${OP_RECORD}"; then
    echo "skip ${name}: done already"
    return 0
  fi
  if [ -n "${CONFIRM_EACH-}" ] && [ "${NETWORK}" != mainnet ]; then
    confirm "Run ${op} $*?" || {
      echo "skip ${op}: declined"
      return 0
    }
  fi
  "${fn}" "$@"
}
# A second transaction of the same op, such as the hand-back in `return`.
sub_record() { printf '%s-%s.json\n' "${OP_RECORD%.json}" "$1"; }

# A dry run that must abort, to show a check the vault makes, with nothing signed.
expect_abort() {
  local what="$1" output
  shift
  output=$(sui client ptb "$@" --dry-run 2>&1 || true)
  if grep -q "MoveAbort" <<< "${output}"; then
    note "${what}: refused, as expected ($(grep -o -m 1 'function_name: Some("[a-z_]*")' <<< "${output}" || echo abort))"
  else
    note "${what}: NOT refused; check the vault's settings"
    return 1
  fi
}

# Global flags of the activity scripts. Sets WHO, CONFIRM_EACH, LIST and leaves the rest in ARGV.
# WHO is checked by 04_user.sh, the one script that signs as it.
parse_flags() {
  WHO=USER_A
  ARGV=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --as)
        WHO="$2"
        shift 2
        ;;
      --confirm-each)
        CONFIRM_EACH=1
        shift
        ;;
      --list | -h | --help)
        LIST=1
        shift
        ;;
      *)
        ARGV+=("$1")
        shift
        ;;
    esac
  done
}
