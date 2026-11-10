#!/usr/bin/env bash
# A holder's flows on this run's vault, Coin or PAS:
#   04_user.sh all                       every flow below, in order; a rerun resumes
#   04_user.sh <op> [args] [--as USER_B] one operation, signed by USER_A unless --as names another
#   04_user.sh --list                    the operations and their arguments
# Amounts are in base units (USDC: 1000000 is 1 USDC). Shares come back to a Coin vault holder as
# Coin objects, and to a PAS holder's account; assets come back to the holder's address balance.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

list() {
  cat << 'EOF'
op                          what it does                                                  vault
account                     create the user's PAS Account (anyone may sign)               pas
deposit <amount>            deposit assets; shares to the user (PAS: to its account)       both
redeem <shares>             instant redemption; assets to the user's address balance      instant
request <shares> [finalizer] queue a withdrawal, paid to the user; prints its request id  queued
cancel <id>                 cancel the user's request <id>; the shares come back          queued
finalize <id> [owner]       finalize request <id> of owner (default: the user) once due   queued
transfer <to> <shares>      send shares to another user (PAS: account to account)         both
balance                     shares, assets, open requests (PAS: account and allocation)   both
all                         the sequence: deposits, a transfer, redemptions or requests   both
flags: --as USER_A|USER_B|<name> (signer, default USER_A)   --confirm-each   --list
EOF
}

# The user's share Coin of AMOUNT (Coin vault) as PAYMENT, merged from its share Coins.
share_coin() { payment "${WHO}" "${SHARE}" "$1" shares || die "${WHO} holds fewer than $1 shares"; }
# The PTB commands that unlock AMOUNT shares of the user's PAS account as `unlock`.
unlock() {
  ARGS+=(--move-call "${PAS}::account::new_auth" --assign auth
    --move-call "${PAS}::account::unlock_balance<${SHARE}>" "@$(account_of "${WHO}")" auth "$1" --assign unlock)
}
me() { _address user "${WHO}"; }
# The request id that a request op's record made.
recorded_request_id() { emitted ::events::WithdrawalRequested owner_request_id "$1"; }

op_account() {
  local holder
  [ "${KIND}" = pas ] || die "account: only a PAS vault keeps shares in accounts"
  holder="${1:-${WHO}}"
  step "${WHO}" "${RUN}/accounts/${holder}.json" ptb \
    --move-call "${PAS}::account::create_and_share" "@${PAS_NAMESPACE}" "@$(_address account "${holder}")"
  note "${holder}'s PAS account: $(account_of "${holder}")"
}

op_deposit() {
  [ -n "${1-}" ] || die "deposit <amount>"
  ARGS=()
  payment "${WHO}" "${ASSET}" "$1" payment || exit 1
  if [ "${KIND}" = pas ]; then
    ARGS+=(--move-call "${CORE}::pas_entry::deposit$(vt)" "@${VAULT}" "@${REGISTRY}" "${PAYMENT}" "@$(account_of "${WHO}")" 0)
  else
    ARGS+=(--move-call "${CORE}::coin_entry::deposit$(vt)" "@${VAULT}" "@${REGISTRY}" "${PAYMENT}" --assign shares
      --transfer-objects "[shares]" "@$(me)")
  fi
  step "${WHO}" "${OP_RECORD}" ptb "${ARGS[@]}"
}

op_redeem() {
  [ -n "${1-}" ] || die "redeem <shares>"
  ARGS=()
  if [ "${KIND}" = pas ]; then
    unlock "$1"
    ARGS+=(--move-call "${CORE}::pas_entry::redeem$(vt)" "@${VAULT}" "@${REGISTRY}" "@${POLICY}" unlock 0 --assign assets)
  else
    share_coin "$1"
    ARGS+=(--move-call "${CORE}::coin_entry::redeem$(vt)" "@${VAULT}" "@${REGISTRY}" "${PAYMENT}" --assign assets)
  fi
  ARGS+=(--move-call 0x2::coin::send_funds "<${ASSET}>" assets "@$(me)")
  step "${WHO}" "${OP_RECORD}" ptb "${ARGS[@]}"
}

op_request() {
  local id finalizer=none
  [ -n "${1-}" ] || die "request <shares> [finalizer]"
  [ -z "${2-}" ] || finalizer="some(@$(_address request "$2"))"
  id=$(next_request_id "${WHO}")
  ARGS=()
  if [ "${KIND}" = pas ]; then
    unlock "$1"
    ARGS+=(--move-call "${CORE}::pas_entry::request_withdrawal$(vt)" \
      "@${VAULT}" "@${REGISTRY}" "@${POLICY}" unlock "${id}" "@$(me)" "${finalizer}" @0x6)
  else
    share_coin "$1"
    ARGS+=(--move-call "${CORE}::coin_entry::request_withdrawal$(vt)" \
      "@${VAULT}" "@${REGISTRY}" "${PAYMENT}" "${id}" "@$(me)" "${finalizer}" @0x6)
  fi
  ARGS+=(--assign withdrawal_request --move-call "${CORE}::withdrawal::share<${SHARE}>" withdrawal_request)
  step "${WHO}" "${OP_RECORD}" ptb "${ARGS[@]}"
  note "${WHO}'s request $(recorded_request_id "${OP_RECORD}"): $(request_object "${WHO}" "$(recorded_request_id "${OP_RECORD}")")"
}

op_cancel() {
  local request
  [ -n "${1-}" ] || die "cancel <id>"
  request=$(request_object "${WHO}" "$1") || exit 1
  if [ "${KIND}" = pas ]; then
    step "${WHO}" "${OP_RECORD}" ptb \
      --move-call "${CORE}::pas_entry::cancel_withdrawal$(vt)" "@${VAULT}" "@${REGISTRY}" "@${request}" "@$(account_of "${WHO}")"
  else
    step "${WHO}" "${OP_RECORD}" ptb \
      --move-call "${CORE}::coin_entry::cancel_withdrawal$(vt)" "@${VAULT}" "@${REGISTRY}" "@${request}" --assign returned \
      --transfer-objects "[returned]" "@$(me)"
  fi
}

# The signer is the payout address, the named finalizer, or anyone once the fulfillment window has
# passed.
op_finalize() {
  local request
  [ -n "${1-}" ] || die "finalize <id> [owner]"
  request=$(request_object "${2:-${WHO}}" "$1") || exit 1
  step "${WHO}" "${OP_RECORD}" ptb \
    --move-call "${CORE}::vault::finalize_withdrawal$(vt)" "@${VAULT}" "@${REGISTRY}" "@${request}" @0x6
}

op_transfer() {
  local to
  [ -n "${2-}" ] || die "transfer <to> <shares>"
  to=$(_address transfer "$1") || exit 1
  ARGS=()
  if [ "${KIND}" = pas ]; then
    ARGS+=(--move-call "${PAS}::account::new_auth" --assign auth
      --move-call "${PAS}::account::send_balance<${SHARE}>" "@$(account_of "${WHO}")" auth "@$(account_of "$1")" "$2" --assign request
      --move-call "${CORE}::pas_entry::approve_transfer$(vt)" "@${VAULT}" "@${REGISTRY}" request
      --move-call "${PAS}::send_funds::resolve_balance<${SHARE}>" request "@${POLICY}")
  else
    share_coin "$2"
    ARGS+=(--transfer-objects "[${PAYMENT}]" "@${to}")
  fi
  step "${WHO}" "${OP_RECORD}" ptb "${ARGS[@]}"
}

op_balance() {
  local address shares
  address=$(me)
  if [ "${KIND}" = pas ]; then
    shares=$(shares_in "$(account_of "${WHO}" 2> /dev/null || echo 0x0)" 2> /dev/null || echo 0)
  else
    shares=$(coin_total "${address}" "${SHARE}")
  fi
  echo "${WHO} ${address}"
  echo "  shares       ${shares}"
  echo "  ${ASSET##*::}         $(($(address_balance "${address}" "${ASSET}") + $(coin_total "${address}" "${ASSET}")))"
  echo "  open requests $(open_requests "${WHO}" | tr '\n' ' ')"
  [ "${KIND}" != pas ] || echo "  allocation   $(allocation "${VAULT}" "${WHO}" | jq -c '{bps, deposited}')"
}

# The sequence, adapted to the vault's kind and to its mode now. Fixed record names make a rerun
# skip what succeeded.
op_all() {
  local queued
  queued=$(mode)
  if [ "${KIND}" = pas ]; then
    WHO=USER_A op_account USER_A
    WHO=USER_B op_account USER_B
    # The Owner's account receives clawed-back and seized shares (05_admin.sh).
    WHO=USER_A op_account OWNER
  fi
  WHO=USER_A run_op user/01-deposit-a deposit 1000000
  WHO=USER_B run_op user/02-deposit-b deposit 500000
  WHO=USER_B run_op user/03-transfer-b-a transfer USER_A 100000
  if [ "${KIND}" = pas ]; then
    ARGS=(--move-call "${PAS}::account::new_auth" --assign auth
      --move-call "${PAS}::account::send_balance<${SHARE}>" "@$(account_of USER_A)" auth "@$(account_of OWNER)" 1 --assign request
      --move-call "${CORE}::pas_entry::approve_transfer$(vt)" "@${VAULT}" "@${REGISTRY}" request
      --move-call "${PAS}::send_funds::resolve_balance<${SHARE}>" request "@${POLICY}")
    expect_abort "a transfer to an unlisted address (OWNER)" "${ARGS[@]}" --sender "@${USER_A}" || true
  fi
  if [ "${queued}" = instant ]; then
    WHO=USER_B run_op user/04-redeem-b redeem 200000
    WHO=USER_A run_op user/05-redeem-a redeem 100000
  else
    WHO=USER_A run_op user/04-request-a request 300000 "${FINALIZER-}"
    WHO=USER_A run_op user/05-request-a request 100000
    WHO=USER_A run_op user/06-cancel-a cancel "$(recorded_request_id "${RUN}/user/05-request-a.json")"
    WHO=USER_B run_op user/07-request-b request 200000
    note "pending for 05_admin.sh: USER_A's request $(recorded_request_id "${RUN}/user/04-request-a.json"), USER_B's $(recorded_request_id "${RUN}/user/07-request-b.json")"
  fi
  for WHO in USER_A USER_B; do op_balance; done
}

parse_flags "$@"
if [ -n "${LIST-}" ] || [ ${#ARGV[@]} -eq 0 ]; then
  list
  exit 0
fi
use_vault
op="${ARGV[0]}"
if [ "${op}" = all ]; then
  op_all
elif [ "${op}" = balance ] || [ "${op}" = account ]; then
  "op_${op}" "${ARGV[@]:1}"
else
  run_op "" "${op}" "${ARGV[@]:1}"
fi
