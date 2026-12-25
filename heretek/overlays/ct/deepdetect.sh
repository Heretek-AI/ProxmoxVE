#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jolibrain/deepdetect

APP="DeepDetect"
var_tags="${var_tags:-ai;inference;machine-learning}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_deepdetect_host / var_deepdetect_port before creating the
# container to change the bind; empty keeps loopback 127.0.0.1:18144.
export var_deepdetect_host="${var_deepdetect_host:-}"
export var_deepdetect_port="${var_deepdetect_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/deepdetect-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="deepdetect"
var_install="${NSAPP}-install"
color
catch_errors

DEEPDETECT_DIR="/opt/deepdetect"
DEEPDETECT_ENV_FILE="/opt/deepdetect/deepdetect.env"
DEEPDETECT_VAR_DIR="/opt/deepdetect/var/deepdetect"

deepdetect_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DEEPDETECT_ENV_FILE" 2>/dev/null | tail -n 1
}

deepdetect_var_root() {
  local configured=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    configured="$(deepdetect_env_value DEEPDETECT_VAR || true)"
  fi
  case "$configured" in
  /*) printf '%s\n' "$configured" ;;
  *) printf '%s\n' "$DEEPDETECT_VAR_DIR" ;;
  esac
}

deepdetect_config_host() {
  local host=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    host="$(deepdetect_env_value DEEPDETECT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="127.0.0.1"
    ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

deepdetect_config_port() {
  local port=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    port="$(deepdetect_env_value DEEPDETECT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18144"
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18144"
  fi
  printf '%s\n' "$port"
}

deepdetect_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

deepdetect_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"code":200'* && "$body" == *'"method":"/info"'* ]]
}

deepdetect_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(deepdetect_probe_host "$(deepdetect_config_host)")"
  port="$(deepdetect_config_port)"
  probe_url="http://${probe_host}:${port}/info"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if deepdetect_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

deepdetect_rollback_and_probe() {
  local backup_dir="$1" var_dir="${2:-$DEEPDETECT_VAR_DIR}" rc=0
  systemctl stop deepdetect || true
  if [[ -d "${backup_dir}/cpu" ]]; then
    rm -rf "${var_dir}/cpu"
    cp -a "${backup_dir}/cpu" "${var_dir}/cpu" || rc=1
  fi
  if ((rc != 0)); then
    msg_error "Failed to restore ${APP} runtime from backup; backup retained at ${backup_dir}"
    return 1
  fi
  systemctl restart deepdetect || true
  if deepdetect_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} runtime (healthy again); the update itself failed"
    return 0
  fi
  msg_error "Rollback runtime also failed the /info probe; check journalctl -u deepdetect"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/deepdetect-serve || ! -x /usr/local/bin/deepdetect-setup ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$DEEPDETECT_ENV_FILE" ]]; then
    msg_error "DeepDetect env file ${DEEPDETECT_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v python3.12 >/dev/null 2>&1; then
    msg_error "${APP} requires python3.12 on PATH (the wheel is cp312); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1; then
    msg_error "${APP} requires uv on PATH (Python venv bootstrap); reinstall ${APP} to provision it."
    exit 1
  fi

  local backup_dir var_dir
  var_dir="$(deepdetect_var_root)"
  backup_dir="$(mktemp -d /opt/deepdetect/.backup.XXXXXX)"
  msg_info "Creating Backup"
  if [[ -d "${var_dir}/cpu" ]] && ! cp -a "${var_dir}/cpu" "${backup_dir}/cpu"; then
    rm -rf "$backup_dir"
    msg_error "Failed to back up ${APP} runtime under ${var_dir}; running installation untouched"
    exit 1
  fi
  msg_ok "Backup Created"

  msg_info "Updating OS packages and verifying ${APP} Python runtime"
  if ! apt_update_safe || ! $STD apt-get upgrade -y; then
    rm -rf "$backup_dir"
    msg_error "OS package upgrade failed; running installation untouched"
    exit 1
  fi
  msg_info "Stopping ${APP} service before runtime repair"
  systemctl stop deepdetect || true
  if ! $STD env DEEPDETECT_VAR="$var_dir" /usr/local/bin/deepdetect-setup --repair; then
    msg_error "DeepDetect runtime repair failed; rolling back"
    if deepdetect_rollback_and_probe "$backup_dir" "$var_dir"; then
      rm -rf "$backup_dir"
    else
      msg_error "Backup retained at ${backup_dir} for recovery"
    fi
    exit 1
  fi
  msg_ok "Updated ${APP} runtime"

  msg_info "Restarting Service"
  if ! systemctl restart deepdetect; then
    msg_error "Failed to restart ${APP}; rolling back"
    if deepdetect_rollback_and_probe "$backup_dir" "$var_dir"; then
      rm -rf "$backup_dir"
    else
      msg_error "Backup retained at ${backup_dir} for recovery"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  if deepdetect_wait_for_health; then
    rm -rf "$backup_dir"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /info probe after update; rolling back"
  if deepdetect_rollback_and_probe "$backup_dir" "$var_dir"; then
    rm -rf "$backup_dir"
  else
    msg_error "Backup retained at ${backup_dir} for recovery"
  fi
  exit 1
}

start
build_container
description

# Scheme-less dashboard line on purpose (the service binds loopback plain HTTP).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s DeepDetect HTTP facade (plain HTTP on the container address; the service has no TLS listener):%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s%s%s:%s%s\n' \
  "${_cs_footer}" "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "18144" "${CL_RESET}"
printf -v _cs_footer '%s%s%s The service binds loopback 127.0.0.1:18144 by default (DEEPDETECT_HOST/DEEPDETECT_PORT in /opt/deepdetect/deepdetect.env, mode 0600). Front the port with your own TLS reverse proxy for LAN or public use; the API has no authentication. Do not expose the plain-HTTP bind raw to the internet.%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s The runtime is the official deepdetect-cpu 0.30.2 Python wheel + PyTorch CPU in a Python 3.12 venv under /opt/deepdetect/var/deepdetect (deepdetect CLI, deepdetect-setup, and a loopback HTTP facade over the embedded runtime). Upstream C++ dede remains Docker-only. Models and datasets are operator-supplied on local disk (convenience directory /opt/deepdetect/models); nothing is bundled and there is no database.%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s Updates via /usr/bin/update back up the Python runtime, refresh via deepdetect-setup --repair, restart the service, and gate on the /info probe with rollback on failure.%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
