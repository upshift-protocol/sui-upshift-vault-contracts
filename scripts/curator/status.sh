#!/usr/bin/env bash
# This run's IDs, the vault's settings and roles, and each address's balances.
#   status.sh              readable text
#   status.sh --markdown   the IDs and addresses as Markdown tables, for a hand-off page
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_ids > /dev/null
[ -n "${REGISTRY-}" ] || die "no core package in this run yet: run 01_publish.sh"
SYMBOL=$(cat "${RUN}/symbol" 2> /dev/null || true)
if [ -n "${SYMBOL}" ]; then use_vault "${SYMBOL}" 2> /dev/null || SYMBOL=""; fi

ids() {
  echo "Core package (original)|${ORIGINAL}"
  echo "Core package (latest)|${CORE}"
  echo "Registry|${REGISTRY}"
  echo "UpgradeCap|${UPGRADE_CAP}"
  [ -n "${SYMBOL}" ] || return 0
  echo "${SYMBOL} share package|${SHARE_PACKAGE}"
  echo "${SYMBOL} share type|${SHARE}"
  echo "${SYMBOL} Vault|${VAULT}"
  echo "${SYMBOL} Currency<Share>|${SHARE_CURRENCY}"
  echo "${SYMBOL} TreasuryCap (in the Vault)|${TREASURY_CAP}"
  echo "${SYMBOL} MetadataCap (in the Vault)|${METADATA_CAP}"
  echo "Asset|${ASSET}"
  if [ "${KIND}" = pas ]; then
    echo "PAS package|${PAS}"
    echo "PAS Namespace|${PAS_NAMESPACE}"
    echo "PAS Policy|${POLICY}"
    for who in USER_A USER_B OWNER; do
      account=$(account_of "${who}" 2> /dev/null) && echo "PAS Account of ${who}|${account}"
    done
  fi
  return 0
}
addresses() {
  for role in ADMIN CREATOR OWNER OPERATOR PAUSER SUBACCOUNT FEE_RECIPIENT USER_A USER_B FINALIZER; do
    eval "address=\${${role}-}"
    [ -z "${address}" ] || echo "${role}|${address}"
  done
}

if [ "${1-}" = --markdown ]; then
  printf '| Object | ID |\n| --- | --- |\n'
  ids | awk -F'|' '{ printf "| %s | `%s` |\n", $1, $2 }'
  printf '\n| Role | Address |\n| --- | --- |\n'
  addresses | awk -F'|' '{ printf "| %s | `%s` |\n", $1, $2 }'
  exit 0
fi

echo "## ${NETWORK}: $(basename "$(cd "${RUN}" && pwd)") run"
ids | awk -F'|' '{ printf "%-34s %s\n", $1, $2 }'
echo
echo "## Registry roles"
roles "${REGISTRY}" | jq -c .roles
if [ -n "${SYMBOL}" ]; then
  echo
  echo "## ${SYMBOL} (${KIND}, $(mode))"
  settings "${VAULT}" | jq -c 'del(.type)'
  roles "${VAULT}" | jq -c '{owner, pending_owner, roles}'
  sui client object "${VAULT}" --json | jq -c '.content | {idle: .idle, deployed_aum, total_supply: .treasury_cap.total_supply.value?, pending_requests}' 2> /dev/null || true
fi
echo
echo "## Balances (base units)"
addresses | while IFS='|' read -r role address; do
  printf '%-14s %s  SUI %s  %s %s\n' "${role}" "${address}" \
    "$(($(address_balance "${address}" "${SUI_TYPE}") + $(coin_total "${address}" "${SUI_TYPE}")))" \
    "${ASSET##*::}" "$(($(address_balance "${address}" "${ASSET}") + $(coin_total "${address}" "${ASSET}")))"
done
