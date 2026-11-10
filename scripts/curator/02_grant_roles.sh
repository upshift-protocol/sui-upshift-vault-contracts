#!/usr/bin/env bash
# ADMIN grants the protocol's roles in one transaction:
#   02_grant_roles.sh --vault-creator CREATOR --protocol-admin 0x... [--revoke-protocol-admin ADMIN]
# Each flag repeats and takes an address or the name of a curator.env variable. An address that
# holds the role already is skipped, so a rerun sends nothing.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { die "usage: $0 [--protocol-admin ADDR]... [--vault-creator ADDR]... [--revoke-protocol-admin ADDR]..."; }
[ $# -gt 0 ] || usage
load_ids > /dev/null
[ -n "${REGISTRY-}" ] || die "no core package in this run yet: run 01_publish.sh"

current=$(roles "${REGISTRY}") || die "cannot read the Registry's roles"
# holds ROLE ADDRESS: whether ADDRESS has ROLE now.
holds() { jq -e --arg role "$1" --arg addr "$2" '(.roles[$role] // []) | index($addr)' <<< "${current}" > /dev/null; }

ARGS=(--move-call "${CORE}::registry::auth<${ORIGINAL}::roles::ProtocolAdminRole>" "@${REGISTRY}" --assign admin_auth)
changes=()
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || usage
  address=$(_address "$1" "$2") || exit 1
  case "$1" in
    --protocol-admin) role=ProtocolAdminRole call=grant_protocol_admin want=1 ;;
    --vault-creator) role=VaultCreatorRole call=grant_vault_creator want=1 ;;
    --revoke-protocol-admin) role=ProtocolAdminRole call=revoke_protocol_admin want=0 ;;
    *) usage ;;
  esac
  if holds "${role}" "${address}"; then has=1; else has=0; fi
  if [ "${has}" = "${want}" ]; then
    echo "skip ${call} ${address}: done already"
  else
    ARGS+=(--move-call "${CORE}::registry::${call}" "@${REGISTRY}" admin_auth "@${address}")
    changes+=("${call} $2 ${address}")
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
n=$(find "${DEPLOYMENTS}/core" -name 'roles-*.json' | wc -l | tr -d ' ')
step ADMIN "${DEPLOYMENTS}/core/roles-$((n + 1)).json" ptb "${ARGS[@]}"
roles "${REGISTRY}" | jq -c .roles
