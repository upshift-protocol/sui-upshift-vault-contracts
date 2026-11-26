#!/usr/bin/env bash
# The vault's Owner, Operator and Pauser flows on this run's vault, Coin or PAS:
#   05_admin.sh all              every flow below, in order; a rerun resumes
#   05_admin.sh <op> [args]      one operation, signed by the role it needs
#   05_admin.sh --list           the operations, their signer and arguments
# Amounts are in base units (USDC: 1000000 is 1 USDC). Run 04_user.sh all first: `all` here
# expedites and finalizes the requests it leaves, and on a PAS vault takes shares back.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

list() {
  cat << 'EOF'
op                                     signer      what it does
deploy <amount>                        OPERATOR    send idle capital to SUBACCOUNT
return <amount>                        SUBACCOUNT, then OPERATOR: capital back into the vault
report-aum <deployed>                  OPERATOR    report what the deployed capital is worth now
expedite <user> <id>                   OPERATOR    make a user's request due now
finalize <user> <id> [signer]          payout      pay out a due request (default signer: the user)
charge-fees                            OPERATOR    charge the management fee accrued so far (anyone may)
charge-performance-fee                 OPERATOR    charge the fee on a gain above the high watermark (anyone may)
collect-fees                           OPERATOR    pay the collected fees to the recipients (anyone may)
pause / unpause                        PAUSER / OWNER
set-limits <cap> <max-dep> <max-wd>    OWNER       deposit cap and per-transaction limits
set-min-deposit <amount>               OWNER
set-cooldown <ms>                      OWNER       a request's wait before it is due
set-aum-limits <inc-bps> <dec-bps>     OWNER       how far one AUM report may move
set-instant-fee <bps>                  OWNER       instant redemption fee
set-fee-recipients <addr:ppm>...       OWNER       split of the fees, parts per million summing to 1000000
metadata <name> <description> <url>    OWNER       the share currency's metadata
schedule-mgmt-fee <bps>                OWNER       a new management fee, applied after the timelock
cancel-mgmt-fee / execute-mgmt-fee     OWNER
grant-operator / revoke-operator <a>   OWNER
grant-pauser / revoke-pauser <a>       OWNER
register-subaccount / deregister-subaccount <a>   OWNER
attach-queue / detach-queue            OWNER       queued withdrawals on / instant redemption on
nominate-owner <a> / cancel-nomination OWNER
accept-owner <nominee>                 nominee     then set OWNER in e2e.env to the nominee
allow <addr> <bps>                     OWNER       PAS: list an address (0 bps removes it)
set-deposited <addr> <amount>          OWNER       PAS: correct what an address counts as deposited
clawback <user> <shares>               OWNER       PAS: take shares from a user's account into the Owner's
seize <user> <id>                      OWNER       PAS: take the shares of a user's pending request
all                                    (each)      the sequence; see scripts/e2e/README.md
flags: --confirm-each   --list
EOF
}

me_of() { _address admin "$1"; }
# role_call ROLE MODULE FUNCTION ARGS...: one call on the vault with ROLE's Auth (Owner, Operator),
# signed by the e2e.env address of that name.
role_call() {
  local role="$1" module="$2" fn="$3" auth
  shift 3
  auth="$(printf '%s' "${role}" | tr '[:upper:]' '[:lower:]')_auth"
  ARGS=()
  auth_args "${role}" "${auth}"
  ARGS+=(--move-call "${CORE}::${module}::${fn}$(vt)" "@${VAULT}" "@${REGISTRY}" "${auth}" "$@")
  step "$(printf '%s' "${role}" | tr '[:lower:]' '[:upper:]')" "${OP_RECORD}" ptb "${ARGS[@]}"
}
owner_call() { role_call Owner vault "$@"; }
operator_call() { role_call Operator vault "$@"; }
# A vault call that needs no role; OPERATOR signs it.
open_call() { step OPERATOR "${OP_RECORD}" ptb --move-call "${CORE}::vault::$1$(vt)" "@${VAULT}" "@${REGISTRY}" "${@:2}"; }
need() { [ -n "${2-}" ] || die "$1"; }

# operator_withdraw also takes the system DenyList (0x403), before the Auth.
op_deploy() {
  need "deploy <amount>" "$1"
  ARGS=()
  auth_args Operator operator_auth
  ARGS+=(--move-call "${CORE}::vault::operator_withdraw$(vt)" "@${VAULT}" "@${REGISTRY}" @0x403 operator_auth "@${SUBACCOUNT}" "$1")
  step OPERATOR "${OP_RECORD}" ptb "${ARGS[@]}"
}
# SUBACCOUNT sends the capital to OPERATOR, which returns it to the vault.
op_return() {
  need "return <amount>" "$1"
  # A rerun after the second transaction failed: SUBACCOUNT has sent the capital already.
  if ! succeeded "$(sub_record to-operator)"; then
    ARGS=()
    payment SUBACCOUNT "${ASSET}" "$1" capital || exit 1
    ARGS+=(--move-call 0x2::coin::send_funds "<${ASSET}>" "${PAYMENT}" "@${OPERATOR}")
    step SUBACCOUNT "$(sub_record to-operator)" ptb "${ARGS[@]}"
  fi
  ARGS=()
  payment OPERATOR "${ASSET}" "$1" capital || exit 1
  auth_args Operator operator_auth
  ARGS+=(--move-call "${CORE}::vault::operator_deposit$(vt)" "@${VAULT}" "@${REGISTRY}" "${PAYMENT}" operator_auth)
  step OPERATOR "${OP_RECORD}" ptb "${ARGS[@]}"
}
op_report_aum() { need "report-aum <deployed>" "$1" && operator_call operator_update_aum "$1" @0x6; }
op_expedite() {
  need "expedite <user> <id>" "${2-}"
  operator_call operator_expedite_withdrawal "@$(request_object "$1" "$2")" @0x6
}
op_finalize() {
  need "finalize <user> <id> [signer]" "${2-}"
  step "${3:-$1}" "${OP_RECORD}" ptb \
    --move-call "${CORE}::vault::finalize_withdrawal$(vt)" "@${VAULT}" "@${REGISTRY}" "@$(request_object "$1" "$2")" @0x6
}
op_charge_fees() { open_call charge_management_fee @0x6; }
# Aborts unless the share price is above its high watermark, as after a reported gain.
op_charge_performance_fee() { open_call charge_performance_fees @0x6; }
op_collect_fees() { open_call collect_fees; }

op_pause() {
  ARGS=()
  auth_args Pauser pauser_auth
  ARGS+=(--move-call "${CORE}::vault::pause<${ASSET},${SHARE},${ORIGINAL}::roles::PauserRole>" "@${VAULT}" "@${REGISTRY}" pauser_auth)
  step PAUSER "${OP_RECORD}" ptb "${ARGS[@]}"
}
op_unpause() { owner_call unpause; }

op_set_limits() { need "set-limits <cap> <max-deposit> <max-withdrawal>" "${3-}" && owner_call update_limits "$1" "$2" "$3"; }
op_set_min_deposit() { need "set-min-deposit <amount>" "$1" && owner_call set_min_deposit "$1"; }
op_set_cooldown() { need "set-cooldown <ms>" "$1" && owner_call set_cooldown "$1"; }
op_set_aum_limits() { need "set-aum-limits <increase-bps> <decrease-bps>" "${2-}" && owner_call set_aum_limits "$1" "$2"; }
op_set_instant_fee() { need "set-instant-fee <bps>" "$1" && owner_call update_instant_redemption_fee "$1"; }
op_set_fee_recipients() {
  local entry i=0 names=""
  need "set-fee-recipients <addr:ppm>..." "${1-}"
  ARGS=()
  for entry in "$@"; do
    ARGS+=(--move-call "${CORE}::fees::collector" "@$(me_of "${entry%%:*}")" "${entry##*:}" --assign "c${i}")
    names="${names}${names:+, }c${i}"
    i=$((i + 1))
  done
  ARGS+=(--make-move-vec "<${ORIGINAL}::fees::Collector>" "[${names}]" --assign collectors)
  # The fees charged so far go to the recipients they were charged for.
  ARGS+=(--move-call "${CORE}::vault::charge_management_fee$(vt)" "@${VAULT}" "@${REGISTRY}" @0x6
    --move-call "${CORE}::vault::collect_fees$(vt)" "@${VAULT}" "@${REGISTRY}")
  auth_args Owner owner_auth
  ARGS+=(--move-call "${CORE}::vault::update_fee_collectors$(vt)" "@${VAULT}" "@${REGISTRY}" owner_auth collectors)
  step OWNER "${OP_RECORD}" ptb "${ARGS[@]}"
}
op_metadata() {
  need "metadata <name> <description> <icon url>" "${3-}"
  ARGS=()
  auth_args Owner owner_auth
  ARGS+=(--move-call "${CORE}::vault::update_metadata$(vt)" "@${VAULT}" "@${REGISTRY}" "@${SHARE_CURRENCY}" owner_auth
    "\"$1\"" "\"$2\"" "\"$3\"")
  step OWNER "${OP_RECORD}" ptb "${ARGS[@]}"
}

op_schedule_mgmt_fee() { need "schedule-mgmt-fee <bps>" "$1" && owner_call schedule_management_fee_change "$1" @0x6; }
op_cancel_mgmt_fee() { owner_call cancel_management_fee_change; }
op_execute_mgmt_fee() { owner_call execute_management_fee_change @0x6; }

op_grant_operator() { need "grant-operator <address>" "$1" && owner_call grant_operator "@$(me_of "$1")"; }
op_revoke_operator() { need "revoke-operator <address>" "$1" && owner_call revoke_operator "@$(me_of "$1")"; }
op_grant_pauser() { need "grant-pauser <address>" "$1" && owner_call grant_pauser "@$(me_of "$1")"; }
op_revoke_pauser() { need "revoke-pauser <address>" "$1" && owner_call revoke_pauser "@$(me_of "$1")"; }
op_register_subaccount() { need "register-subaccount <address>" "$1" && owner_call register_subaccount "@$(me_of "$1")"; }
op_deregister_subaccount() { need "deregister-subaccount <address>" "$1" && owner_call deregister_subaccount "@$(me_of "$1")"; }
op_attach_queue() { owner_call attach_withdrawal_queue; }
op_detach_queue() { owner_call detach_withdrawal_queue; }
op_nominate_owner() { need "nominate-owner <address>" "$1" && owner_call nominate_owner "@$(me_of "$1")" @0x6; }
op_cancel_nomination() { owner_call cancel_owner_nomination; }
op_accept_owner() {
  need "accept-owner <nominee>" "$1"
  step "$1" "${OP_RECORD}" ptb --move-call "${CORE}::vault::accept_owner$(vt)" "@${VAULT}" "@${REGISTRY}" @0x6
  note "the Owner is now $(me_of "$1"): set OWNER=$(me_of "$1") in ${E2E_CONFIG}"
}

pas_only() { [ "${KIND}" = pas ] || die "$1: only on a PAS vault"; }
pas_call() { role_call Owner pas_entry "$@"; }
op_allow() { pas_only allow && need "allow <address> <bps>" "${2-}" && pas_call set_allowed "@$(me_of "$1")" "$2"; }
op_set_deposited() { pas_only set-deposited && need "set-deposited <address> <amount>" "${2-}" && pas_call set_deposited "@$(me_of "$1")" "$2"; }
op_clawback() {
  pas_only clawback
  need "clawback <user> <shares>" "${2-}"
  ARGS=()
  auth_args Owner owner_auth
  ARGS+=(--move-call "${PAS}::account::clawback_balance<${SHARE}>" "@$(account_of "$1")" "$2" --assign clawback
    --move-call "${CORE}::pas_entry::clawback$(vt)" "@${VAULT}" "@${REGISTRY}" owner_auth "@${POLICY}" clawback "@$(account_of OWNER)")
  step OWNER "${OP_RECORD}" ptb "${ARGS[@]}"
}
op_seize() {
  pas_only seize
  need "seize <user> <id>" "${2-}"
  pas_call seize_request "@$(request_object "$1" "$2")" "@$(account_of OWNER)"
}

# A deposit while paused, dry run only: the vault refuses it.
paused_deposit_refused() {
  ARGS=()
  payment USER_A "${ASSET}" "$(sui client object "${VAULT}" --json | jq -r .content.min_deposit)" payment 2> /dev/null || {
    note "USER_A has no asset to show that a paused vault refuses deposits"
    return 0
  }
  deposit_args USER_A
  expect_abort "a deposit while paused" "${ARGS[@]}" --sender "@${USER_A}" || true
}

# Waits for the scheduled management fee change, off mainnet, where the timelock is short. The
# timelock runs on the chain's Clock, which can lag the machine's, so the wait reads the Clock.
wait_for_fee_change() {
  local key ready clock waited=0
  key=$(sui client object "${VAULT}" --json | jq -er '.objType | sub("::vault::Vault<.*"; "::vault::MgmtFeeKey")') \
    && ready=$(_dynamic_field "${VAULT}" "${key}" | jq -r '.ready_at_ms // empty') || return 1
  [ -n "${ready}" ] || return 0
  while clock=$(sui client object 0x6 --json | jq -er '.content.timestamp_ms') && [ "${clock}" -lt "${ready}" ]; do
    [ "${waited}" -gt 0 ] || note "waiting $(((ready - clock + 999) / 1000))s for the management fee change's timelock, by the chain's clock"
    if [ "${waited}" -ge 600 ]; then
      echo "wait_for_fee_change: the chain's clock is at ${clock} ms after ${waited}s, and the change is ready at ${ready} ms" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
  [ -n "${clock}" ]
}

# The sequence. Fixed record names make a rerun skip what succeeded.
op_all() {
  local pending_a pending_b
  run_op admin/01-deploy deploy 500000
  run_op admin/02-report-gain report-aum 510000
  run_op admin/03-performance-fee charge-performance-fee
  # A report moves AUM by at most its limit, measured on the deployed AUM it replaces: back to
  # 500000 is a 2% loss, and then the whole position returns, leaving nothing deployed.
  run_op admin/04-report-loss report-aum 500000
  run_op admin/05-return return 500000
  run_op admin/06-collect-fees collect-fees
  run_op admin/07-schedule-fee schedule-mgmt-fee 800
  run_op admin/08-cancel-fee cancel-mgmt-fee
  run_op admin/09-schedule-fee schedule-mgmt-fee 500

  if [ -f "${RUN}/user/04-request-a.json" ]; then
    pending_a=$(recorded_request_id "${RUN}/user/04-request-a.json")
    run_op admin/10-expedite-a expedite USER_A "${pending_a}"
    run_op admin/11-finalize-a finalize USER_A "${pending_a}" "$([ -n "${FINALIZER-}" ] && echo FINALIZER || echo USER_A)"
  fi

  if ! succeeded "${RUN}/admin/13-unpause.json"; then
    run_op admin/12-pause pause
    paused_deposit_refused
  fi
  run_op admin/13-unpause unpause
  run_op admin/14-limits set-limits 2000000000 200000000 200000000
  run_op admin/15-min-deposit set-min-deposit 200000

  if [ "${KIND}" = pas ]; then
    run_op admin/16-set-deposited set-deposited USER_A 900000
    run_op admin/17-clawback clawback USER_A 50000
    if [ -f "${RUN}/user/07-request-b.json" ]; then
      pending_b=$(recorded_request_id "${RUN}/user/07-request-b.json")
      run_op admin/18-seize-b seize USER_B "${pending_b}"
    fi
  fi

  if [ "${NETWORK}" = mainnet ]; then
    note "the fee change waits for the mainnet timelock: run 05_admin.sh execute-mgmt-fee once it has passed"
  else
    succeeded "${RUN}/admin/19-execute-fee.json" || wait_for_fee_change
    run_op admin/19-execute-fee execute-mgmt-fee
  fi
  run_op admin/20-charge-fees charge-fees
  run_op admin/21-collect-fees collect-fees
  settings "${VAULT}" | jq -c '{paused, queue_attached, deposit_cap, min_deposit, fees: (.fees | {management_fee_bps, pending_management_fee})}'
}

parse_flags "$@"
if [ -n "${LIST-}" ] || [ ${#ARGV[@]} -eq 0 ]; then
  list
  exit 0
fi
use_vault || exit 1
if [ "${ARGV[0]}" = all ]; then
  op_all
else
  run_op "" "${ARGV[@]}"
fi
