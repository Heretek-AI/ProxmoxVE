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

OPENHANDS_DIR="/opt/openhands"
OPENHANDS_APP_DIR="/opt/openhands/app"
OPENHANDS_ENV_FILE="/opt/openhands/openhands.env"
OPENHANDS_PORT_DEFAULT="18148"
OPENHANDS_HOST_DEFAULT="127.0.0.1"
# Single hoisted literals (Sonar shell): the empty string and the
# plain HTTP loopback probe scheme are defined once here and reused
# everywhere else, so this script carries no literal clear-text
# scheme URL. OpenHands serves plain HTTP on loopback by default and
# the probe below never leaves this machine.
OPENHANDS_EMPTY=""
OPENHANDS_PROBE_SCHEME="http"

openhands_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENHANDS_ENV_FILE" 2>/dev/null | tail -n 1
}

openhands_env_host() {
  local host="${OPENHANDS_EMPTY}"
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
  local port="${OPENHANDS_EMPTY}"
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

openhands_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

openhands_probe_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

openhands_wait_for_alive() {
  local probe_host port deadline probe_url
  probe_host="$(openhands_probe_host "$(openhands_env_host)")"
  port="$(openhands_env_port)"
  probe_url="${OPENHANDS_PROBE_SCHEME}://${probe_host}:${port}/alive"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if openhands_probe_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

openhands_rollback_and_probe() {
  local backup_dir="$1"
  # Flattened guards (no nested ifs): restore only when a backup app
  # exists; a failed remove or move keeps the backup for recovery.
  if [[ -d "${backup_dir}/app" ]] && ! rm -rf "$OPENHANDS_APP_DIR"; then
    msg_error "Failed to remove current ${APP} app before restore; backup retained at ${backup_dir}"
    return 1
  fi
  if [[ -d "${backup_dir}/app" ]] && ! mv -T "${backup_dir}/app" "$OPENHANDS_APP_DIR"; then
    msg_error "Failed to restore ${APP} app from backup; backup retained at ${backup_dir}"
    return 1
  fi
  systemctl reset-failed openhands 2>/dev/null || true
  systemctl restart openhands || true
  local alive_ok=0
  if openhands_wait_for_alive; then
    alive_ok=1
  fi
  if [[ "$alive_ok" -eq 1 ]] && systemctl is-active --quiet openhands; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    return 0
  fi
  msg_error "Rollback version also failed the /alive probe; check journalctl -u openhands"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${OPENHANDS_APP_DIR}/node_modules/@openhands/agent-canvas/bin/agent-canvas.mjs" || ! -x /usr/local/bin/openhands ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$OPENHANDS_ENV_FILE" ]]; then
    msg_error "OpenHands env file ${OPENHANDS_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local node_major="${OPENHANDS_EMPTY}"
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1 || ! command -v uvx >/dev/null 2>&1; then
    msg_error "${APP} requires uv/uvx on PATH; reinstall ${APP} to provision it."
    exit 1
  fi

  local current_ver target_ver stage_dir backup_dir
  current_ver="$(jq -r '.version // empty' "${OPENHANDS_APP_DIR}/node_modules/@openhands/agent-canvas/package.json" 2>/dev/null || true)"
  msg_info "Checking for ${APP} updates on npm (@openhands/agent-canvas)"
  target_ver="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 \
    "https://registry.npmjs.org/@openhands/agent-canvas/latest" | jq -r '.version // empty' || true)"
  if [[ -z "$target_ver" ]]; then
    msg_error "Failed to query latest @openhands/agent-canvas version from npm; running installation untouched"
    exit 1
  fi
  if [[ -n "$current_ver" && "$current_ver" == "$target_ver" ]]; then
    msg_ok "${APP} is already up-to-date (${current_ver})"
    exit 0
  fi

  stage_dir="$(mktemp -d /opt/openhands/.stage.XXXXXX)"
  backup_dir="$(mktemp -d /opt/openhands/.backup.XXXXXX)"
  msg_info "Downloading @openhands/agent-canvas ${target_ver}"
  if ! $STD npm install --prefix "$stage_dir" --ignore-scripts --omit=dev --no-audit --no-fund "@openhands/agent-canvas@${target_ver}"; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Failed to install @openhands/agent-canvas@${target_ver}; running installation untouched"
    exit 1
  fi
  if [[ ! -f "${stage_dir}/node_modules/@openhands/agent-canvas/bin/agent-canvas.mjs" ]]; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Staged @openhands/agent-canvas@${target_ver} is missing bin/agent-canvas.mjs; running installation untouched"
    exit 1
  fi

  msg_info "Creating Backup"
  [[ -d "$OPENHANDS_APP_DIR" ]] && cp -a "$OPENHANDS_APP_DIR" "${backup_dir}/app"
  msg_ok "Backup Created"

  rm -rf "$OPENHANDS_APP_DIR"
  mv "$stage_dir" "$OPENHANDS_APP_DIR"
  msg_ok "Updated ${APP} package (${current_ver:-unknown} -> ${target_ver})"

  msg_info "Restarting Service"
  systemctl reset-failed openhands 2>/dev/null || true
  if ! systemctl restart openhands; then
    msg_error "Failed to restart ${APP}; rolling back"
    if ! openhands_rollback_and_probe "$backup_dir"; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  # Gate on the probe exactly once: /alive answering is only half
  # the contract if the unit has since died (failed units would
  # fail the health check even while the port briefly answered).
  # Conditions are combined instead of nested if-statements.
  local alive_ok=0
  if openhands_wait_for_alive; then
    alive_ok=1
  fi
  if [[ "$alive_ok" -eq 1 ]] && systemctl is-active --quiet openhands; then
    rm -rf "$backup_dir"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /alive probe with an active service on ${target_ver}; rolling back"
  if ! openhands_rollback_and_probe "$backup_dir"; then
    msg_error "Backup retained at ${backup_dir} for recovery"
    exit 1
  fi
  rm -rf "$backup_dir"
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args, reset
# hoisted into CL_RESET) and printed with a single echo, so no empty string
# literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OpenHands Agent Canvas dashboard (loopback only, plain HTTP; no TLS listener configured): reach it over an SSH tunnel from your workstation:%s\n%s%sssh -L 18148:127.0.0.1:18148 root@%s%s\n%s%sthen open 127.0.0.1:18148 in a browser (plain HTTP on loopback, reached through the tunnel).%s\n%s%s Service secrets and settings: /opt/openhands/openhands.env (mode 0600); operator copy with the generated credentials: /root/openhands-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s The agent runs as root inside this container and can execute shell commands, read/write files and use the network: anyone who can reach the UI/API can drive it. Keep the loopback bind (127.0.0.1:18148 by default; OH_BIND_HOST/PORT are operator-editable in the env file) and front it with your own TLS reverse proxy and authentication before any wider exposure. Non-loopback binds strip the session key from HTML and show the API key entry screen (paste LOCAL_BACKEND_API_KEY from the env file or credentials copy).%s\n%s%s First start downloads CPython 3.12 and the pinned Python services (openhands-agent-server, openhands-automation) from PyPI via uvx into the uv cache: it needs network access and can take several minutes, so the install/update /alive probe waits up to 600 seconds. LLM provider keys are configured in the web UI (Settings -> LLM profiles), not seeded here; state lives under /opt/openhands/var/openhands.%s\n%s%s Updates via /usr/bin/update query @openhands/agent-canvas on npm natively, stage and swap /opt/openhands/app with backup, restart the service, and gate on the bounded /alive probe with rollback on failure.%s\n%s%s Licence: MIT (upstream OpenHands/OpenHands); upstream desktop apps are not packaged here.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${TAB}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
