#!/usr/bin/env bash
# ADMIN publishes the core package, as docs/runbooks/initial-publish.md does, without the release
# tag: a curator's run is not a release. ADMIN then holds ProtocolAdminRole and the UpgradeCap.
# A rerun after success publishes nothing.
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
RECORD="${DEPLOYMENTS}/core/publish.json"

if ! succeeded "${RECORD}"; then
  # Published.toml keeps one publication per network. One this run did not make is someone else's
  # (on mainnet, possibly production): it is never published over.
  if [ -n "$(_entry "${CORE_PACKAGE}/Published.toml" 2> /dev/null)" ]; then
    if [ "${NETWORK}" = mainnet ]; then
      die "${CORE_PACKAGE}/Published.toml already records a mainnet publication that this run did not make; refusing to publish"
    fi
    die "${CORE_PACKAGE}/Published.toml already records a ${NETWORK} publication; run reset.sh to start a new run"
  fi
  if [ "${NETWORK}" = mainnet ]; then
    [ -z "$(git status --porcelain --untracked-files=no)" ] || die "commit or stash your changes first: mainnet publishes exactly a commit"
    note "publishing commit $(git rev-parse HEAD) to mainnet, signed by ADMIN $(_address publish ADMIN)"
    typed "publish mainnet"
  fi
fi

sui move --warnings-are-errors build --path "${CORE_PACKAGE}" --build-env "${NETWORK}" > /dev/null
step ADMIN "${RECORD}" publish "${CORE_PACKAGE}"

# record_publication reads a Published.toml that the first publish has not written yet, which
# set -e would treat as fatal.
set +e
record_publication "${CORE_PACKAGE}" "${RECORD}"
recorded=$?
set -e
[ "${recorded}" = 0 ] || die "could not record the publication in ${CORE_PACKAGE}/Published.toml"
# reset.sh removes only the entry this run made.
_entry "${CORE_PACKAGE}/Published.toml" > "${RUN}/publication"

load_ids
if [ "${NETWORK}" != localnet ]; then
  sui client verify-source "${CORE_PACKAGE}" || note "verify-source failed; the publication stands"
fi
roles "${REGISTRY}" | jq -c .roles
