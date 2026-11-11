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

if [ "${NETWORK}" = mainnet ]; then
  # A vault that still holds assets, fees or requests would be left with no records to act on it.
  # Every vault of the run is checked; one that cannot be read stops the reset.
  for records in "${DEPLOYMENTS}"/vaults/*/; do
    [ -d "${records}" ] || continue
    symbol=$(basename "${records}")
    load_ids "${symbol}" > /dev/null || die "cannot read the records of ${symbol}"
    [ -n "${VAULT-}" ] || continue
    held=$(sui client object "${VAULT}" --json | jq -er '.content | "\(.idle | if type == "object" then .value else . end) \(.deployed_aum) \(.total_collectable_fees) \(.pending_requests)"') \
      || die "cannot read ${symbol}'s vault ${VAULT}"
    read -r idle deployed fees pending <<< "${held}"
    if [ "${idle}" != 0 ] || [ "${deployed}" != 0 ] || [ "${fees}" != 0 ] || [ "${pending}" != 0 ]; then
      die "${symbol} still holds assets, fees or requests (idle ${idle}, deployed ${deployed}, fees ${fees}, pending ${pending}): empty it first"
    fi
  done
  typed "reset mainnet${REGISTRY:+ ${REGISTRY:2:8}}"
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
# Unsigned bytes this run left go with its archive, so the next run cannot sign them. Bytes it did
# not build, such as a runbook's awaiting signatures, stay.
if [ -e tx.b64 ] && cmp -s tx.b64 "${ARCHIVE}/tx.b64"; then
  rm -f tx.b64
  note "moved this run's unsigned tx.b64 into ${ARCHIVE}"
fi
note "ready: run 01_publish.sh for a new core package"
