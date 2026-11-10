#!/usr/bin/env bash
# The run's addresses.
#   check   each role's address and balances, and what the next steps need (any network)
#   keys    a new keystore key for every empty role in curator.env (localnet and testnet)
#   fund    FUNDER sends each address its SUI, and the users their asset (localnet and testnet)
set -eo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROLES="ADMIN CREATOR OWNER OPERATOR PAUSER SUBACCOUNT FEE_RECIPIENT USER_A USER_B FINALIZER"
# The roles that sign, so need SUI for gas; FEE_RECIPIENT only receives.
SIGNERS="ADMIN CREATOR OWNER OPERATOR PAUSER SUBACCOUNT USER_A USER_B FINALIZER"
# Base units: SUI 9 decimals; the asset's (USDC: 6).
SUI_FOR() { case "$1" in ADMIN) echo 1000000000 ;; CREATOR) echo 500000000 ;; *) echo 200000000 ;; esac; }
ASSET_FOR() { case "$1" in USER_A) echo 3000000 ;; USER_B) echo 2000000 ;; *) echo 0 ;; esac; }

# set_config NAME VALUE: writes NAME=VALUE into curator.env, in place of an empty NAME= line.
set_config() {
  local tmp="${CURATOR_CONFIG}.tmp"
  if grep -q "^$1=" "${CURATOR_CONFIG}"; then
    awk -v name="$1" -v value="$2" 'index($0, name "=") == 1 { print name "=" value; next } { print }' "${CURATOR_CONFIG}" > "${tmp}"
    mv "${tmp}" "${CURATOR_CONFIG}"
  else
    printf '%s=%s\n' "$1" "$2" >> "${CURATOR_CONFIG}"
  fi
}

keys() {
  local role value alias address
  [ "${NETWORK}" != mainnet ] || die "keys: bring your own wallets on mainnet; set them in ${CURATOR_CONFIG}"
  for role in ${ROLES}; do
    eval "value=\${${role}-}"
    [ -z "${value}" ] || continue
    alias="curator-$(printf '%s' "${role}" | tr '[:upper:]_' '[:lower:]-')"
    address=$(sui client addresses --json | jq -r --arg a "${alias}" '.addresses[] | select(.[0] == $a) | .[1]')
    if [ -z "${address}" ]; then
      # The recovery phrase is not printed: the key stays in the CLI keystore.
      address=$(sui client new-address ed25519 "${alias}" --json | jq -er .address)
      echo "created ${alias}: ${address}"
    else
      echo "reused  ${alias}: ${address}"
    fi
    set_config "${role}" "${address}"
    eval "${role}=${address}"
  done
  echo "wrote ${CURATOR_CONFIG}"
}

check() {
  local role address sui asset missing=0
  printf '%-14s %-66s %14s %14s\n' ROLE ADDRESS "SUI" "${ASSET##*::}"
  for role in ${ROLES}; do
    eval "address=\${${role}-}"
    if [ -z "${address}" ]; then
      printf '%-14s %-66s\n' "${role}" "(not set)"
      [ "${role}" = FINALIZER ] || missing=1
      continue
    fi
    sui=$(($(address_balance "${address}" "${SUI_TYPE}") + $(coin_total "${address}" "${SUI_TYPE}")))
    asset=$(($(address_balance "${address}" "${ASSET}") + $(coin_total "${address}" "${ASSET}")))
    printf '%-14s %-66s %14s %14s\n' "${role}" "${address}" "${sui}" "${asset}"
    case " ${SIGNERS} " in
      *" ${role} "*) if [ "${sui}" -lt 50000000 ]; then
        echo "   ${role} needs SUI for gas (about 0.05 SUI or more)"
        missing=1
      fi ;;
    esac
    if [ "$(ASSET_FOR "${role}")" -gt 0 ] && [ "${asset}" -lt 1000000 ]; then
      echo "   ${role} needs ${ASSET##*::} for 04_user.sh all (about $(ASSET_FOR "${role}") base units)"
      missing=1
    fi
  done
  if [ "${NETWORK}" = testnet ] && [ "${missing}" = 1 ]; then
    echo
    echo "Testnet SUI: https://faucet.sui.io (or: sui client faucet --address <address>)"
    echo "Testnet USDC: https://faucet.circle.com (Sui Testnet)"
    echo "Or set FUNDER and run: $0 fund"
  fi
  return 0
}

# One PTB from FUNDER: the totals come from its address balance or Coin objects, then each
# address gets its part into its address balance. An address that holds several roles is paid once.
fund() {
  local role address seen=" " sui_parts="" asset_parts="" sui_total=0 asset_total=0 i amount
  [ "${NETWORK}" != mainnet ] || die "fund: fund the mainnet wallets yourself"
  [ -n "${FUNDER-}" ] || die "fund: set FUNDER in ${CURATOR_CONFIG}"
  local -a sui_to=() asset_to=()
  for role in ${SIGNERS}; do
    eval "address=\${${role}-}"
    [ -n "${address}" ] || continue
    case "${seen}" in *" ${address} "*) continue ;; esac
    seen="${seen}${address} "
    [ "${address}" != "${FUNDER}" ] || continue
    amount=$(SUI_FOR "${role}")
    sui_to+=("${address}") && sui_parts="${sui_parts}${sui_parts:+, }${amount}" && sui_total=$((sui_total + amount))
    amount=$(ASSET_FOR "${role}")
    if [ "${amount}" -gt 0 ]; then
      asset_to+=("${address}") && asset_parts="${asset_parts}${asset_parts:+, }${amount}" && asset_total=$((asset_total + amount))
    fi
  done
  ARGS=()
  payment FUNDER "${SUI_TYPE}" "${sui_total}" sui || die "fund: FUNDER needs ${sui_total} MIST of SUI plus gas"
  local sui="${PAYMENT}"
  ARGS+=(--split-coins "${sui}" "[${sui_parts}]" --assign sui_parts)
  for i in "${!sui_to[@]}"; do
    ARGS+=(--move-call 0x2::coin::send_funds "<${SUI_TYPE}>" "sui_parts.${i}" "@${sui_to[${i}]}")
  done
  ARGS+=(--move-call 0x2::coin::destroy_zero "<${SUI_TYPE}>" "${sui}")
  if [ "${asset_total}" -gt 0 ]; then
    payment FUNDER "${ASSET}" "${asset_total}" asset || die "fund: FUNDER needs ${asset_total} of ${ASSET##*::}"
    local asset="${PAYMENT}"
    ARGS+=(--split-coins "${asset}" "[${asset_parts}]" --assign asset_parts)
    for i in "${!asset_to[@]}"; do
      ARGS+=(--move-call 0x2::coin::send_funds "<${ASSET}>" "asset_parts.${i}" "@${asset_to[${i}]}")
    done
    ARGS+=(--move-call 0x2::coin::destroy_zero "<${ASSET}>" "${asset}")
  fi
  step FUNDER "${RUN}/accounts/fund-$(date -u +%Y%m%dT%H%M%S).json" ptb "${ARGS[@]}"
  check
}

case "${1-}" in
  check) check ;;
  keys) keys ;;
  fund) fund ;;
  *) die "usage: $0 check | keys | fund" ;;
esac
