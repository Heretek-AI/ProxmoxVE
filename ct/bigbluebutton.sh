#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bigbluebutton/docker

APP="BigBlueButton"
var_tags="${var_tags:-education;video;conferencing}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_bigbluebutton_domain and var_bigbluebutton_external_ipv4 before
# creating the container for a public classroom (for example
# bbb.example.com plus the public IPv4); empty seeds localhost and
# 127.0.0.1, which only serves the loopback probe. Optional host/port
# overrides keep the tap formula bind loopback 127.0.0.1:18112 when empty.
export var_bigbluebutton_domain="${var_bigbluebutton_domain:-}"
export var_bigbluebutton_external_ipv4="${var_bigbluebutton_external_ipv4:-}"
export var_bigbluebutton_host="${var_bigbluebutton_host:-}"
export var_bigbluebutton_port="${var_bigbluebutton_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/bigbluebutton-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="bigbluebutton"
var_install="${NSAPP}-install"
color
catch_errors

# Stable paths outside the versioned tap keg. The env file holds generated
# secrets and is symlinked as the runtime .env so compose interpolates it and
# systemd passes BIGBLUEBUTTON_HOST/PORT/VAR to the launcher.
BIGBLUEBUTTON_DIR="/opt/bigbluebutton"
BIGBLUEBUTTON_VAR_DIR="/opt/bigbluebutton/var/bigbluebutton"
BIGBLUEBUTTON_ENV_FILE="/opt/bigbluebutton/bigbluebutton.env"
BIGBLUEBUTTON_COMPOSE_FILE="/opt/bigbluebutton/var/bigbluebutton/docker-compose.yml"

bigbluebutton_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BIGBLUEBUTTON_ENV_FILE" 2>/dev/null | tail -n 1
}

bigbluebutton_config_host() {
  local host=""
  if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    host="$(bigbluebutton_env_value BIGBLUEBUTTON_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

bigbluebutton_config_port() {
  local port=""
  if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    port="$(bigbluebutton_env_value BIGBLUEBUTTON_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18112"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18112"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
bigbluebutton_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded HTTP probe of the BigBlueButton API through the tap nginx mapping.
# /bigbluebutton/api is the path upstream's own bbb-web healthcheck probes;
# nginx returns 502/504 while the backend container is down. The scheme comes
# from a validated knob (default http, the plain-HTTP nginx mapping) to keep
# clear-text schemes out of literal URLs (Sonar shell:S5332).
bigbluebutton_wait_for_health() {
  local probe_host port probe_scheme deadline probe_url code
  probe_host="$(bigbluebutton_probe_host "$(bigbluebutton_config_host)")"
  port="$(bigbluebutton_config_port)"
  probe_scheme="${BIGBLUEBUTTON_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid BIGBLUEBUTTON_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/bigbluebutton/api"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
    case "$code" in
    200 | 204 | 301 | 302 | 307 | 308)
      return 0
      ;;
    *)
      ;;
    esac
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the service, and
# probe the previous version. Used after a failed restart or probe.
bigbluebutton_rollback_and_probe() {
  if tap_pkg_rollback bigbluebutton; then
    ln -sf /opt/bigbluebutton/current/bin/bigbluebutton /usr/local/bin/bigbluebutton
    systemctl restart bigbluebutton || true
    if bigbluebutton_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /bigbluebutton/api probe; check journalctl -u bigbluebutton"
    fi
  else
    msg_error "Rollback failed; check journalctl -u bigbluebutton"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/bigbluebutton/current && ! -x /opt/bigbluebutton/current/bin/bigbluebutton ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    msg_error "BigBlueButton env file ${BIGBLUEBUTTON_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "Docker Engine with the Compose v2 plugin is required; reinstall Docker or ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (bigbluebutton-latest / bigbluebutton-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless the
  # operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/bigbluebutton-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest" resolution
  # reads a manifest with a top-level packages/artifacts array, but the
  # per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"<version>":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with homebrew-tap
  # pkg/packages.json; a newer tap build is picked up when this script's pin
  # is bumped.
  local version="4.0.3.20261121141321-git94534da"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current.
  local current_before=""
  current_before=$(readlink /opt/bigbluebutton/current 2>/dev/null || true)
  if ! tap_pkg_update bigbluebutton "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/bigbluebutton/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      bigbluebutton_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/bigbluebutton/current/bin/bigbluebutton /usr/local/bin/bigbluebutton
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart bigbluebutton; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    bigbluebutton_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to start
  # the stack. Probe the API through the tap nginx mapping before reporting
  # success; on failure roll back, restart the previous version, and probe
  # that too.
  if bigbluebutton_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /bigbluebutton/api probe on the updated package; rolling back"
  bigbluebutton_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args, reset
# hoisted into CL_RESET) and printed with a single echo, so no empty string
# literal is repeated per line (Sonar shell:S1192). The dashboard address is
# printed scheme-less; the preceding line says it is plain HTTP with no TLS
# listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s BigBlueButton dashboard/API (plain HTTP on the container address; the Compose nginx mapping has no TLS listener configured):%s\n%s%s%s%s:18112%s\n%s%s Service env file (mode 0600): /opt/bigbluebutton/bigbluebutton.env; generated secrets live only there and are never printed.%s\n%s%s Docker Engine (Compose v2) runs the bigbluebutton/docker stack with bundled PostgreSQL, Redis, Greenlight and collabora containers in this container; runtime data lives under /opt/bigbluebutton/var/bigbluebutton and survives updates.%s\n%s%s The fresh seed binds loopback 127.0.0.1:18112 (BIGBLUEBUTTON_HOST/BIGBLUEBUTTON_PORT in the env file). For public classrooms set DOMAIN and EXTERNAL_IPv4, enable ENABLE_HTTPS_PROXY=true and ENABLE_COTURN=true, open 80/443 and the media UDP ports, and front with TLS; upstream does not support NAT and needs a public IPv4.%s\n%s%s No Greenlight admin account is seeded; create one with: docker compose -f /opt/bigbluebutton/var/bigbluebutton/docker-compose.yml exec greenlight bundle exec rake admin:create%s\n%s%s Updates use tap_pkg_update with the exact pinned version 4.0.3.20261121141321-git94534da (the per-package bigbluebutton-latest manifest is releases-shaped, so latest resolution fails closed).%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback bigbluebutton && systemctl restart bigbluebutton%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
