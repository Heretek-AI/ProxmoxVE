#!/usr/bin/env bash
# Heretek-owned sourceable helpers for the libosmos behavioral contract.
# Production scripts may source this file; it performs no privileged mutation.

libosmos_test_validate_version() {
  local value="${1:-}"
  [[ "$value" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

libosmos_test_validate_pack() {
  local value="${1:-}"
  [[ "$value" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || return 1
  [[ "$value" != *".."* && "$value" != *"/"* ]]
}

libosmos_test_validate_bind() {
  local value="${1:-}" octet
  [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<<"$value"
  for octet in "${octets[@]}"; do
    ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
  done
}

libosmos_test_validate_port() {
  local value="${1:-}"
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  local stripped
  stripped="$(printf '%s' "$value" | sed 's/^0*//')"
  [[ -z "$stripped" ]] && stripped="0"
  ((${#stripped} > 5)) && return 1
  ((10#"$stripped" >= 1 && 10#"$stripped" <= 65535))
}

libosmos_test_validate_positive_integer() {
  local value="${1:-}"
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  ((10#$value > 0))
}

libosmos_test_validate_root() {
  local value="${1:-}" root="${2:-}"
  [[ -n "$value" && "$value" == "$root" ]] || return 1
  [[ "$value" == /* && "$root" == /* ]] || return 1
  [[ "$value" != *".."* && "$value" != *$'\n'* && "$value" != *$'\r'* ]]
}
