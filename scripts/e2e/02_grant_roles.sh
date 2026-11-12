#!/usr/bin/env bash
# ADMIN grants the protocol's roles:
#   02_grant_roles.sh --vault-creator CREATOR --protocol-admin 0x... [--revoke-protocol-admin ADMIN]
# Each flag repeats and takes an address or the name of a e2e.env variable. An address that
# holds the role already is skipped, so a rerun sends nothing.
# A ProtocolAdmin is proposed by ADMIN and holds the role only once it accepts in a transaction it
# signs itself, so three transactions at most: ADMIN's grants and proposals, each acceptance, then
# ADMIN's revocations, which the last-admin guard allows only once the new admins have accepted.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { die "usage: $0 [--protocol-admin ADDR]... [--vault-creator ADDR]... [--revoke-protocol-admin ADDR]..."; }
[ $# -gt 0 ] || usage
load_ids > /dev/null
[ -n "${REGISTRY-}" ] || die "no core package in this run yet: run 01_publish.sh"

current=$(roles "${REGISTRY}") || die "cannot read the Registry's roles"
pending=$(sui client object "${REGISTRY}" --json | jq -c '.content.pending_protocol_admins.contents // []') \
  || die "cannot read the Registry's pending ProtocolAdmins"
# holds ROLE ADDRESS: whether ADDRESS has ROLE now.
holds() { jq -e --arg role "$1" --arg addr "$2" '(.roles[$role] // []) | index($addr)' <<< "${current}" > /dev/null; }
is_pending() { jq -e --arg addr "$1" 'index($addr)' <<< "${pending}" > /dev/null; }

AUTH=(--move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" --assign admin_auth)
ARGS=("${AUTH[@]}")
REVOKE=("${AUTH[@]}")
# Each acceptance as "SIGNER ADDRESS": SIGNER is the flag's value, a e2e.env name or an address.
accepts=()
changes=()
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || usage
  address=$(_address "$1" "$2") || exit 1
  case "$1" in
    --protocol-admin) role=ProtocolAdminRole call=propose_protocol_admin want=1 ;;
    --vault-creator) role=VaultCreatorRole call=grant_vault_creator want=1 ;;
    --revoke-protocol-admin) role=ProtocolAdminRole call=revoke_protocol_admin want=0 ;;
    *) usage ;;
  esac
  if holds "${role}" "${address}"; then has=1; else has=0; fi
  if [ "${has}" = "${want}" ]; then
    echo "skip ${call} ${address}: done already"
  elif [ "${call}" = revoke_protocol_admin ]; then
    REVOKE+=(--move-call "${CORE}::registry::${call}" "@${REGISTRY}" admin_auth "@${address}")
    changes+=("${call} $2 ${address}")
  else
    if [ "${call}" != propose_protocol_admin ] || ! is_pending "${address}"; then
      ARGS+=(--move-call "${CORE}::registry::${call}" "@${REGISTRY}" admin_auth "@${address}")
      changes+=("${call} $2 ${address}")
    fi
    if [ "${call}" = propose_protocol_admin ]; then
      accepts+=("$2 ${address}")
      changes+=("accept_protocol_admin $2 ${address}, signed by $2")
    fi
  fi
  shift 2
done

if [ ${#changes[@]} -eq 0 ]; then
  note "nothing to change"
  roles "${REGISTRY}" | jq -c .roles
  exit 0
fi
printf '   %s\n' "${changes[@]}"
if [ "${NETWORK}" = mainnet ]; then typed "grant mainnet"; fi

mkdir -p "${DEPLOYMENTS}/core"
next_record() { echo "${DEPLOYMENTS}/core/roles-$(($(find "${DEPLOYMENTS}/core" -name 'roles-*.json' | wc -l | tr -d ' ') + 1)).json"; }
if [ ${#ARGS[@]} -gt ${#AUTH[@]} ]; then step ADMIN "$(next_record)" ptb "${ARGS[@]}"; fi
for entry in "${accepts[@]}"; do
  # The proposed address signs; one held outside the keystore is signed for by pasting.
  step "${entry% *}" "$(next_record)" ptb --move-call "${CORE}::registry::accept_protocol_admin" "@${REGISTRY}"
done
if [ ${#REVOKE[@]} -gt ${#AUTH[@]} ]; then step ADMIN "$(next_record)" ptb "${REVOKE[@]}"; fi
roles "${REGISTRY}" | jq -c .roles
