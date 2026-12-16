#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenHands/OpenHands

APP="OpenHands"
var_tags="${var_tags:-ai;agents;development}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-24}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18148 (plain HTTP). A non-loopback bind makes the upstream
# session-key policy strip the key from HTML and show the API key entry
# screen; front it with a TLS reverse proxy and authentication.
export var_openhands_host="${var_openhands_host:-}"
export var_openhands_port="${var_openhands_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/openhands-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="openhands"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (mirrors the
# installer/formula; survives current swaps). It holds generated
# secrets, so it is mode 0600.
OPENHANDS_ENV_FILE="/opt/openhands/openhands.env"
OPENHANDS_PORT_DEFAULT="18148"
OPENHANDS_HOST_DEFAULT="127.0.0.1"

# Read one KEY from the per-service env file without printing secrets.
openhands_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENHANDS_ENV_FILE" 2>/dev/null | tail -n 1
}

# OH_BIND_HOST/PORT from the env file (operator-editable), falling back
# to the tap formula service bind 127.0.0.1:18148 when unset or malformed.
openhands_env_host() {
  local host=""
  if [[ -s "$OPENHANDS_ENV_FILE" ]]; then
    host="$(openhands_env_value OH_BIND_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$OPENHANDS_HOST_DEFAULT" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

openhands_env_port() {
  local port=""
  if [[ -s "$OPENHANDS_ENV_FILE" ]]; then
    port="$(openhands_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OPENHANDS_PORT_DEFAULT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$OPENHANDS_PORT_DEFAULT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
openhands_probe_host() {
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

# One bounded probe of the agent-server liveness route through ingress.
openhands_probe_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

openhands_wait_for_alive() {
  local probe_host port deadline probe_url
  probe_host="$(openhands_probe_host "$(openhands_env_host)")"
  port="$(openhands_env_port)"
  probe_url="http://${probe_host}:${port}/alive"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if openhands_probe_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
openhands_rollback_and_probe() {
  if tap_pkg_rollback openhands; then
    ln -sf /opt/openhands/current/bin/openhands /usr/local/bin/openhands
    systemctl restart openhands || true
    if openhands_wait_for_alive; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /alive probe; check journalctl -u openhands"
    fi
  else
    msg_error "Rollback failed; check journalctl -u openhands"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/openhands/current && ! -x /opt/openhands/current/bin/openhands ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$OPENHANDS_ENV_FILE" ]]; then
    msg_error "OpenHands env file ${OPENHANDS_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged launcher requires Node 24 and uv/uvx on PATH; fail
  # before touching the tap package when the runtime is missing.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1 || ! command -v uvx >/dev/null 2>&1; then
    msg_error "${APP} requires uv/uvx on PATH; reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (openhands-latest / openhands-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/openhands-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.54.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="1.54.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/openhands/current 2>/dev/null || true)
  if ! tap_pkg_update openhands "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/openhands/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      openhands_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/openhands/current/bin/openhands /usr/local/bin/openhands
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart openhands; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    openhands_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe the ingress /alive route before reporting success; on
  # failure roll back, restart the previous version, and probe that too.
  if openhands_wait_for_alive; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /alive probe on the updated package; rolling back"
  openhands_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OpenHands Agent Canvas dashboard (plain HTTP on the container address; the packaged ingress has no TLS listener configured):%s\n%s%s%s%s:18148%s\n%s%s Service secrets and settings: /opt/openhands/openhands.env (mode 0600); operator copy with the generated credentials: /root/openhands-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s The agent runs as root inside this container and can execute shell commands, read/write files and use the network: anyone who can reach the UI/API can drive it. Keep the loopback bind (127.0.0.1:18148 by default; OH_BIND_HOST/PORT are operator-editable in the env file) and front it with your own TLS reverse proxy and authentication before any wider exposure. Non-loopback binds strip the session key from HTML and show the API key entry screen (paste LOCAL_BACKEND_API_KEY from the env file or credentials copy).%s\n%s%s First start downloads CPython 3.12 and the pinned Python services (openhands-agent-server 1.69.0, openhands-automation 1.40.0) from PyPI via uvx into the uv cache: it needs network access and can take several minutes, so the install/update /alive probe waits up to 600 seconds. LLM provider keys are configured in the web UI (Settings -> LLM profiles), not seeded here; state lives under /opt/openhands/var/openhands outside the versioned tap keg.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 1.54.0 (the per-package openhands-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; the pin is kept in step with homebrew-tap pkg/packages.json), relink the launcher, restart the service, and gate on the bounded /alive probe, rolling back to the previous version when restart or probe fails. Until the standalone openhands artifact is published to Heretek-AI/homebrew-tap, both install and update fail closed with no version activated.%s\n%s%s Licence: MIT (upstream OpenHands/OpenHands); upstream desktop apps are not packaged here.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
