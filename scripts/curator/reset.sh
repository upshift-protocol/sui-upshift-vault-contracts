#!/usr/bin/env bash
# Start over: the current run moves to runs/<network>/archive/<UTC time>/, and the network's
# entry that this run wrote into packages/upshift_vault/Published.toml is removed (a copy goes into
# the archive), so that the next 01_publish.sh publishes a new core package. Nothing on chain
# changes: the old packages and vaults stay, and the archive keeps their IDs.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ -d "${RUN}" ] || {
  note "no current run on ${NETWORK}: nothing to reset"
  exit 0
}
load_ids > /dev/null || true
SYMBOL=$(cat "${RUN}/symbol" 2> /dev/null || true)

if [ "${NETWORK}" = mainnet ]; then
  # A vault that still holds assets or requests would be left with no records to act on it.
  if [ -n "${SYMBOL}" ] && use_vault "${SYMBOL}" 2> /dev/null; then
    held=$(sui client object "${VAULT}" --json | jq -r '.content | "\(.idle | if type == "object" then .value else . end) \(.deployed_aum) \(.pending_requests)"')
    read -r idle deployed pending <<< "${held}"
    if [ "${idle:-0}" != 0 ] || [ "${deployed:-0}" != 0 ] || [ "${pending:-0}" != 0 ]; then
      die "${SYMBOL} still holds assets or requests (idle ${idle}, deployed ${deployed}, pending ${pending}): empty it first"
    fi
  fi
  typed "reset mainnet ${REGISTRY:2:8}"
else
  confirm "Archive the ${NETWORK} run${REGISTRY:+ with Registry ${REGISTRY}} and start over?" || die "stopped"
fi

ARCHIVE="${RUN_ROOT}/archive/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "${RUN_ROOT}/archive"
mv "${RUN}" "${ARCHIVE}"
note "archived the run in ${ARCHIVE}"

# Only the entry this run recorded is removed; one written by anyone else stays.
toml="${CORE_PACKAGE}/Published.toml"
if [ -f "${ARCHIVE}/publication" ] && [ -f "${toml}" ]; then
  if [ "$(_entry "${toml}")" = "$(cat "${ARCHIVE}/publication")" ]; then
    cp "${toml}" "${ARCHIVE}/Published.toml"
    awk -v entry="[published.${NETWORK}]" '$0 == entry { skip = 1; next } /^\[/ { skip = 0 } !skip' "${toml}" > "${toml}.tmp"
    # A file left with only its header comments is no publication at all.
    if grep -q '^\[' "${toml}.tmp"; then mv "${toml}.tmp" "${toml}"; else rm -f "${toml}.tmp" "${toml}"; fi
    note "removed [published.${NETWORK}] from ${toml}"
  else
    note "${toml}'s ${NETWORK} entry is not this run's; it stays"
  fi
fi
# Unsigned bytes of this run must not be signed by the next one.
rm -f tx.b64
note "ready: run 01_publish.sh for a new core package"
