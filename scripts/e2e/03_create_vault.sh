#!/usr/bin/env bash
# CREATOR creates a vault for OWNER, as docs/runbooks/create-vault.md does: an immutable share
# package, its currency, the vault, then OWNER's acceptance and set-up (subaccount, Pauser, queue,
# PAS list).
#   03_create_vault.sh [--kind coin|pas] [--mode queued|instant] [--<param> VALUE]...
# Each parameter's default can be set in e2e.env as VAULT_<PARAM>; a flag overrides both.
# Run with --help for the parameters and their values for this network.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The parameters, as flag names. Amounts are in the asset's base units.
PARAMS="kind mode symbol name description min-deposit deposit-cap max-deposit max-withdrawal
  aum-increase-bps aum-decrease-bps cooldown-ms fulfillment-window-ms timelock-ms
  management-fee-bps performance-fee-rate instant-fee-bps watermark-window-ms"
var_of() { printf 'VAULT_%s' "$(printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_')"; }

ALLOW=()
while [ $# -gt 0 ]; do
  case "$1" in
    --help | -h) HELP=1 && shift ;;
    --allow)
      case "${2-}" in ?*:?*) ;; *) die "--allow takes ADDR:BPS, such as USER_A:10000" ;; esac
      ALLOW+=("$2")
      shift 2
      ;;
    --*)
      name="${1#--}"
      case " $(echo ${PARAMS}) " in *" ${name} "*) ;; *) die "unknown parameter $1; see --help" ;; esac
      [ $# -ge 2 ] || die "$1 needs a value"
      eval "$(var_of "${name}")=\"\$2\""
      shift 2
      ;;
    *) die "unexpected argument $1; see --help" ;;
  esac
done

# The defaults. Off mainnet the fee and timelock are set so that their events appear in minutes.
: "${VAULT_KIND:=coin}" "${VAULT_MODE:=queued}" "${VAULT_SYMBOL:=CURUSDC}"
: "${VAULT_NAME:=Curator USDC vault}" "${VAULT_DESCRIPTION:=Test vault. Not for deposits.}"
: "${VAULT_MIN_DEPOSIT:=100000}" "${VAULT_DEPOSIT_CAP:=1000000000}"
: "${VAULT_MAX_DEPOSIT:=100000000}" "${VAULT_MAX_WITHDRAWAL:=100000000}"
: "${VAULT_AUM_INCREASE_BPS:=1000}" "${VAULT_AUM_DECREASE_BPS:=500}"
: "${VAULT_FULFILLMENT_WINDOW_MS:=604800000}" "${VAULT_PERFORMANCE_FEE_RATE:=100000}"
: "${VAULT_WATERMARK_WINDOW_MS:=0}"
if [ "${VAULT_MODE}" = queued ]; then
  : "${VAULT_COOLDOWN_MS:=3600000}" "${VAULT_INSTANT_FEE_BPS:=0}"
else
  : "${VAULT_COOLDOWN_MS:=0}" "${VAULT_INSTANT_FEE_BPS:=50}"
fi
if [ "${NETWORK}" = mainnet ]; then
  : "${VAULT_TIMELOCK_MS:=86400000}" "${VAULT_MANAGEMENT_FEE_BPS:=100}"
else
  : "${VAULT_TIMELOCK_MS:=60000}" "${VAULT_MANAGEMENT_FEE_BPS:=1000}"
fi
if [ ${#ALLOW[@]} -eq 0 ]; then
  ALLOW=(USER_A:10000 USER_B:10000)
  [ -z "${FINALIZER-}" ] || ALLOW+=(FINALIZER:10000)
fi

show_params() {
  local name
  for name in ${PARAMS}; do printf '  --%-22s %s\n' "${name}" "$(eval "printf '%s' \"\${$(var_of "${name}")}\"")"; done
  [ "${VAULT_KIND}" != pas ] || printf '  --%-22s %s\n' allow "${ALLOW[*]}"
}
if [ -n "${HELP-}" ]; then
  echo "usage: $0 [--<param> VALUE]... [--allow ADDR:BPS]...   (values for ${NETWORK} now:)"
  show_params
  exit 0
fi

case "${VAULT_KIND}" in coin | pas) ;; *) die "--kind is coin or pas" ;; esac
case "${VAULT_MODE}" in queued | instant) ;; *) die "--mode is queued or instant" ;; esac
case "${VAULT_SYMBOL}" in "" | [!${UPPER}]* | *[!${UPPER}0123456789]*) die "--symbol takes capital letters and digits, starting with a letter" ;; esac
# They become Move byte-string literals in the share package.
case "${VAULT_NAME}${VAULT_DESCRIPTION}" in *'"'* | *'\'*) die "--name and --description cannot hold \" or \\" ;; esac
[ "${VAULT_KIND}" != pas ] || [ -n "${PAS_NAMESPACE-}" ] || die "a PAS vault needs PAS_NAMESPACE and PAS_TEMPLATES in ${E2E_CONFIG}"
for name in ADMIN CREATOR OWNER OPERATOR PAUSER SUBACCOUNT FEE_RECIPIENT; do
  _address 03_create_vault "${name}" > /dev/null || die "set ${name} in ${E2E_CONFIG}"
done

load_ids > /dev/null
[ -n "${REGISTRY-}" ] || die "no core package in this run yet: run 01_publish.sh"
roles "${REGISTRY}" | jq -e --arg c "${CREATOR}" '.roles.VaultCreatorRole // [] | index($c)' > /dev/null \
  || die "CREATOR has no VaultCreatorRole yet: run 02_grant_roles.sh --vault-creator CREATOR"

SYMBOL="${VAULT_SYMBOL}"
MODULE=$(printf '%s' "${SYMBOL}" | tr '[:upper:]' '[:lower:]')
RECORDS="${DEPLOYMENTS}/vaults/${SYMBOL}"
SHARE_DIR="${RUN}/share/${MODULE}"
ASSET="${CONFIG_ASSET}"

# Once the share package is published, the vault's parameters are fixed: a rerun resumes with the
# same ones, and a different flag is refused rather than silently ignored.
if succeeded "${RECORDS}/publish-share.json"; then
  [ "$(show_params)" = "$(cat "${RECORDS}/params" 2> /dev/null)" ] \
    || die "${SYMBOL} was started with other parameters (${RECORDS}/params); rerun with those, or use another --symbol"
fi
if ! succeeded "${RECORDS}/configure.json"; then
  echo "${VAULT_KIND} vault ${SYMBOL} on ${NETWORK}, asset ${ASSET}:"
  show_params
  confirm "Create it?" || die "stopped"
fi
mkdir -p "${RECORDS}"
echo "${SYMBOL}" > "${RUN}/symbol"

# 1. The share package, from the template with the vault's names and the asset's decimals. Made
# again until it is published, so that changed parameters reach it.
if ! succeeded "${RECORDS}/publish-share.json"; then
  show_params > "${RECORDS}/params"
  echo "${VAULT_KIND}" > "${RECORDS}/kind"
  rm -rf "${SHARE_DIR}"
  DECIMALS=$(asset_decimals "${ASSET_CURRENCY}" "${ASSET}") || die "ASSET_CURRENCY is not the Currency of ${ASSET}"
  rm -rf "${SHARE_DIR}.new"
  mkdir -p "${SHARE_DIR}.new/sources"
  cp packages/upshift_share_template/Move.toml packages/upshift_share_template/Move.lock "${SHARE_DIR}.new"
  cp packages/upshift_share_template/sources/share.move "${SHARE_DIR}.new/sources/${MODULE}.move"
  perl -pi -e "s/\bupshift_share\b/${MODULE}/" "${SHARE_DIR}.new/Move.toml" "${SHARE_DIR}.new/Move.lock"
  NAME="${VAULT_NAME}" DESCRIPTION="${VAULT_DESCRIPTION}" perl -pi \
    -e "s/\bupshift_share::share\b/${MODULE}::${MODULE}/; s/\bSHARE\b/${SYMBOL}/g;" \
    -e "s/^const DECIMALS: u8 = \d+;/const DECIMALS: u8 = ${DECIMALS};/;" \
    -e "s/^const SYMBOL: vector<u8> = b\"\w+\";/const SYMBOL: vector<u8> = b\"${SYMBOL}\";/;" \
    -e 's/^const NAME: vector<u8> = b".*";/const NAME: vector<u8> = b"$ENV{NAME}";/;' \
    -e 's/^const DESCRIPTION: vector<u8> = b".*";/const DESCRIPTION: vector<u8> = b"$ENV{DESCRIPTION}";/;' \
    "${SHARE_DIR}.new/sources/${MODULE}.move"
  mv "${SHARE_DIR}.new" "${SHARE_DIR}"
fi
succeeded "${RECORDS}/publish-share.json" \
  || sui move --warnings-are-errors build --path "${SHARE_DIR}" --build-env "${NETWORK}" > /dev/null

# 2. Publish it immutable.
step CREATOR "${RECORDS}/publish-share.json" ptb \
  --publish "${SHARE_DIR}" --assign upgrade_cap \
  --move-call 0x2::package::make_immutable upgrade_cap
record_publication "${SHARE_DIR}" "${RECORDS}/publish-share.json" > /dev/null || true
load_ids "${SYMBOL}" > /dev/null

# 3. The currency; its caps go to CREATOR until the vault takes them.
step CREATOR "${RECORDS}/create-share.json" ptb \
  --move-call "${SHARE_PACKAGE}::${MODULE}::create_share" "@${CREATOR_CAP}" @0xc --assign caps \
  --transfer-objects "[caps.0, caps.1]" "@${CREATOR}"
load_ids "${SYMBOL}" > /dev/null
ASSET="${CONFIG_ASSET}"

# 4. The vault, for OWNER with OPERATOR. FEE_RECIPIENT takes every fee to begin with. A PAS vault
# also takes the Namespace and Templates, and shares its Policy. CREATOR is the Owner until OWNER
# accepts, within 24 hours, in step 5.
create=(--move-call "${CORE}::coin_entry::create_vault_and_share<${ASSET},${SHARE}>" "@${REGISTRY}")
if [ "${VAULT_KIND}" = pas ]; then
  create=(--move-call "${CORE}::pas_entry::create_vault_and_share<${ASSET},${SHARE}>"
    "@${REGISTRY}" "@${PAS_NAMESPACE}" "@${PAS_TEMPLATES}")
fi
step CREATOR "${RECORDS}/create-vault.json" ptb \
  --move-call "${CORE}::fees::collector" "@${FEE_RECIPIENT}" 1000000 --assign collector \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign fee_collectors \
  --make-move-vec "<${ORIGINAL}::fees::Collector>" "[collector]" --assign performance_recipients \
  --move-call "${CORE}::fees::new_params" \
    "${VAULT_MANAGEMENT_FEE_BPS}" "${VAULT_PERFORMANCE_FEE_RATE}" "${VAULT_INSTANT_FEE_BPS}" \
    "${VAULT_WATERMARK_WINDOW_MS}" fee_collectors performance_recipients \
  --assign fee_params \
  --move-call "${CORE}::vault_params::new" \
    "@${OWNER}" "vector[@${OPERATOR}]" \
    "${VAULT_MIN_DEPOSIT}" "${VAULT_DEPOSIT_CAP}" "${VAULT_MAX_DEPOSIT}" "${VAULT_MAX_WITHDRAWAL}" \
    "${VAULT_AUM_INCREASE_BPS}" "${VAULT_AUM_DECREASE_BPS}" \
    "${VAULT_COOLDOWN_MS}" "${VAULT_FULFILLMENT_WINDOW_MS}" "${VAULT_TIMELOCK_MS}" fee_params \
  --assign params \
  --move-call "${CORE}::registry::auth<${ORIGINAL}::roles::VaultCreatorRole>" "@${REGISTRY}" \
  --assign creator_auth \
  "${create[@]}" "@${TREASURY_CAP}" "@${METADATA_CAP}" "@${ASSET_CURRENCY}" "@${SHARE_CURRENCY}" \
    creator_auth params @0x6
use_vault "${SYMBOL}" || exit 1

# 5. OWNER accepts the vault and sets it up in one transaction. A PAS vault blocks every user flow
# until it lists addresses.
ARGS=()
if [ "$(_address 03_create_vault OWNER)" != "$(_address 03_create_vault CREATOR)" ]; then
  ARGS+=(--move-call "${CORE}::vault::accept_owner$(vt)" "@${VAULT}" "@${REGISTRY}" @0x6)
fi
auth_args Owner owner_auth
ARGS+=(--move-call "${CORE}::vault::register_subaccount$(vt)" "@${VAULT}" "@${REGISTRY}" owner_auth "@${SUBACCOUNT}"
  --move-call "${CORE}::vault::grant_pauser$(vt)" "@${VAULT}" "@${REGISTRY}" owner_auth "@${PAUSER}")
if [ "${VAULT_MODE}" = queued ]; then
  ARGS+=(--move-call "${CORE}::vault::attach_withdrawal_queue$(vt)" "@${VAULT}" "@${REGISTRY}" owner_auth)
fi
if [ "${VAULT_KIND}" = pas ]; then
  for entry in "${ALLOW[@]}"; do
    holder=$(_address --allow "${entry%%:*}") || exit 1
    ARGS+=(--move-call "${CORE}::pas_entry::set_allowed$(vt)" "@${VAULT}" "@${REGISTRY}" owner_auth "@${holder}" "${entry##*:}")
  done
fi
step OWNER "${RECORDS}/configure.json" ptb "${ARGS[@]}"

settings "${VAULT}" | jq -c '{vault, paused, queue_attached, subaccount_count, cooldown_ms, timelock_delay_ms}'
roles "${VAULT}" | jq -c '{owner, roles}'
[ "${VAULT_KIND}" != pas ] || note "PAS Policy ${POLICY}"
