#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/artlite-project/artlite

APP="Artlite"
var_tags="${var_tags:-ai;npu;embeddings;inference}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-16384}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# ARTLITE_* / var_artlite_* have no preset defaults here (empty) so the
# installer seeds its own documented defaults inside the LXC. Preset any
# of them before creating the container to override the guest defaults:
#   ARTLITE_BIND / ARTLITE_PORT   listen address (default loopback 8080;
#                                 a non-loopback bind needs
#                                 ARTLITE_ALLOW_LAN=yes at install time)
#   ARTLITE_SEED_MODELS=yes       download the documented model set
#   ARTLITE_VERSION=latest|REF    source ref to check out (default: the
#                                 pin in install/artlite-install.sh)
export ARTLITE_BIND="${ARTLITE_BIND:-}"
export ARTLITE_PORT="${ARTLITE_PORT:-}"
export ARTLITE_SEED_MODELS="${ARTLITE_SEED_MODELS:-}"
export ARTLITE_ALLOW_LAN="${ARTLITE_ALLOW_LAN:-}"
export ARTLITE_VERSION="${ARTLITE_VERSION:-}"
export var_artlite_version="${var_artlite_version:-${ARTLITE_VERSION}}"

header_info "$APP"
# Guarantee the slug matches install/artlite-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="artlite"
var_install="${NSAPP}-install"
variables
color
catch_errors

# Read-only Proxmox paths may resolve below a fixture root during tests. The
# production defaults are the real host paths; test mode supplies overrides.
ARTLITE_HOST_ROOT="${ARTLITE_HOST_ROOT:-/}"
ARTLITE_DEVICE="${ARTLITE_DEVICE:-$ARTLITE_HOST_ROOT/dev/accel/accel0}"

artlite_fail() {
  local message="$1"
  printf 'ERROR: %s\n' "$message" >&2
  return 1
}

artlite_validate_inputs() {
  if [[ $# -eq 2 ]]; then
    local value="$1" name="$2"
    case "$name" in
    ARTLITE_BIND)
      [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
      local -a octets
      IFS=. read -r -a octets <<<"$value"
      local octet
      for octet in "${octets[@]}"; do
        ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
      done
      ;;
    ARTLITE_PORT)
      [[ "$value" =~ ^[0-9]+$ ]] || return 1
      local _stripped
      _stripped="$(printf '%s' "$value" | sed 's/^0*//')"
      [[ -z "$_stripped" ]] && _stripped="0"
      ((${#_stripped} > 5)) && return 1
      ((10#"$_stripped" >= 1 && 10#"$_stripped" <= 65535)) || return 1
      ;;
    ARTLITE_CPU | ARTLITE_RAM | ARTLITE_DISK)
      [[ "$value" =~ ^[0-9]+$ ]] || return 1
      ((10#$value > 0)) || return 1
      ;;
    ARTLITE_SEED_MODELS | ARTLITE_ALLOW_LAN)
      [[ "$value" == "yes" || "$value" == "no" ]] || return 1
      ;;
    *)
      return 1
      ;;
    esac
    return 0
  fi
  local bind="${ARTLITE_BIND:-127.0.0.1}"
  local port="${ARTLITE_PORT:-8080}"
  artlite_validate_inputs "$bind" ARTLITE_BIND || {
    printf 'ERROR: invalid ARTLITE_BIND (%s)\n' "$bind" >&2
    return 1
  }
  artlite_validate_inputs "$port" ARTLITE_PORT || {
    printf 'ERROR: invalid ARTLITE_PORT (%s)\n' "$port" >&2
    return 1
  }
  for var in ARTLITE_CPU ARTLITE_RAM ARTLITE_DISK; do
    if [[ -n "${!var:-}" ]]; then
      if ! [[ "${!var}" =~ ^[0-9]+$ ]] || ((10#${!var} <= 0)); then
        printf 'ERROR: invalid %s (%s)\n' "$var" "${!var}" >&2
        return 1
      fi
    fi
  done
  for var in ARTLITE_SEED_MODELS ARTLITE_ALLOW_LAN; do
    if [[ -n "${!var:-}" ]]; then
      [[ "${!var}" == "yes" || "${!var}" == "no" ]] || {
        printf 'ERROR: invalid %s (%s)\n' "$var" "${!var}" >&2
        return 1
      }
    fi
  done
  if [[ "$bind" != "127.0.0.1" ]]; then
    local allow="${ARTLITE_ALLOW_LAN:-no}"
    local test_allow="${ARTLITE_TEST_ALLOW_LAN:-0}"
    if [[ "$allow" != "yes" && "$test_allow" != "1" ]]; then
      printf 'ERROR: non-loopback ARTLITE_BIND (%s) requires explicit ARTLITE_ALLOW_LAN=yes\n' "$bind" >&2
      return 1
    fi
    printf 'WARNING: ARTLITE_BIND=%s exposes an unauthenticated API with no API key; CORS is not authentication\n' "$bind"
  fi
  return 0
}

artlite_preflight() {
  artlite_validate_inputs || return 1

  command -v pveversion >/dev/null 2>&1 || {
    artlite_fail "artlite: pveversion not found (run this on a Proxmox VE host)"
    return 1
  }
  local arch
  arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  [[ "$arch" == "amd64" ]] || {
    artlite_fail "artlite: amd64 architecture required (found $arch)"
    return 1
  }

  # Exactly one XDNA 2 accel node: accel0 is the XDNA 2 device. Fail before
  # creating a container that can never serve. amdxdna must be loaded on the
  # host (`modprobe amdxdna`); see docs/install.md upstream.
  local count=0 node
  for node in "$ARTLITE_HOST_ROOT"/dev/accel/accel*; do
    [[ -e "$node" ]] || continue
    count=$((count + 1))
  done
  ((count == 1)) || {
    artlite_fail "artlite: expected exactly one XDNA 2 device node under $ARTLITE_HOST_ROOT/dev/accel (found $count); load the amdxdna driver on the host (modprobe amdxdna), then pass the device through manually: add 'dev0: /dev/accel/accel0,gid=992' to /etc/pve/lxc/<CTID>.conf after creation — this script does not apply passthrough"
    return 1
  }
  [[ -e "$ARTLITE_DEVICE" ]] || {
    artlite_fail "artlite: missing XDNA 2 device node $ARTLITE_DEVICE; load the amdxdna driver on the host (modprobe amdxdna), then pass the device through manually: add 'dev0: /dev/accel/accel0,gid=992' to /etc/pve/lxc/<CTID>.conf after creation — this script does not apply passthrough"
    return 1
  }
  msg_ok "Host preflight passed for artlite (XDNA 2 device $ARTLITE_DEVICE present)"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/artlite-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Running ${APP} update"
  $STD /usr/local/bin/artlite-update "${ARTLITE_VERSION:-latest}"
  msg_ok "Updated successfully!"
  exit 0
}

if [[ -z "${ARTLITE_TEST_STUB_FUNCTIONS:-}" ]]; then
  export CTID="${CTID:-}"

start
# Host preflight guards container creation only. start() dispatches
# update_script and exits when run inside the container, where pveversion
# is absent; running preflight before start would break in-container
# updates. On the host start() returns and preflight still fails before
# build_container creates anything.
artlite_preflight || exit 1
build_container
description

  msg_ok "Completed Successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} OpenAI-compatible API (router mode, models load on demand):${CL}"
  artlite_api_bind="${ARTLITE_BIND:-127.0.0.1}"
  artlite_api_port="${ARTLITE_PORT:-8080}"
  if [[ "$artlite_api_bind" == "127.0.0.1" ]]; then
    # Scheme-less on purpose: a bare host keeps this banner free of any
    # clear-text scheme literal (Sonar shell:S5332).
    echo -e "${TAB}${GATEWAY}${BGN}${artlite_api_bind}:${artlite_api_port}/v1${CL}"
    echo -e "${INFO}${YW} API listens on loopback only by default; use that address from inside the container. LAN binds require an explicit opt-in (ARTLITE_ALLOW_LAN=yes) at install time and are re-checked at every service start.${CL}"
  else
    echo -e "${TAB}${GATEWAY}${BGN}${artlite_api_bind}:${artlite_api_port}/v1${CL}"
    echo -e "${INFO}${YW} API binds to ${artlite_api_bind} over plain HTTP (artlite-server has no TLS mode) with no API key (unauthenticated); use only on a trusted network.${CL}"
  fi
  echo -e "${INFO}${YW} Manual host step (not applied by this script): add 'dev0: /dev/accel/accel0,gid=992' to /etc/pve/lxc/<CTID>.conf, then pct reboot <CTID>.${CL}"
  echo -e "${INFO}${YW} Model and server options: /opt/artlite/artlite.env${CL}"
fi
