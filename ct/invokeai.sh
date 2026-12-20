#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/invoke-ai/InvokeAI

APP="InvokeAI"
var_tags="${var_tags:-ai;image-generation;diffusion}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="invokeai"
var_install="${NSAPP}-install"
color
catch_errors

INVOKEAI_DEFAULT_HOST="127.0.0.1"
INVOKEAI_DEFAULT_PORT="18122"
INVOKEAI_DEFAULT_BACKEND="cpu"
INVOKEAI_DEFAULT_VERSION="7.0.0"
INVOKEAI_ROOT_DIR="/opt/invokeai"
INVOKEAI_ENV_FILE="/opt/invokeai/invokeai.env"
INVOKEAI_VAR_DIR="/opt/invokeai/var/invokeai"

invokeai_host_valid() {
  local host="$1"
  [[ -n "$host" && ! "$host" =~ [[:space:]] && ! "$host" =~ [/\\] ]]
}

invokeai_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

invokeai_backend_valid() {
  case "$1" in
    cpu|cu130|xpu|rocm7.2) return 0 ;;
    *) return 1 ;;
  esac
}

invokeai_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

invokeai_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$INVOKEAI_ENV_FILE" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    local lhs="${line%%=*}"
    lhs="${lhs%"${lhs##*[![:space:]]}"}"
    [[ "$lhs" == "$key" ]] || continue
    local val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    found="$val"
  done < "$INVOKEAI_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

invokeai_config_host() {
  local val
  val="$(invokeai_env_value "INVOKEAI_HOST" || true)"
  if [[ -n "$val" ]] && invokeai_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$INVOKEAI_DEFAULT_HOST"
  fi
}

invokeai_config_port() {
  local val
  val="$(invokeai_env_value "INVOKEAI_PORT" || true)"
  if [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$INVOKEAI_DEFAULT_PORT"
  fi
}

invokeai_config_backend() {
  local val
  val="$(invokeai_env_value "INVOKEAI_TORCH_BACKEND" || true)"
  if invokeai_backend_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$INVOKEAI_DEFAULT_BACKEND"
  fi
}

invokeai_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    ::) printf '::1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

invokeai_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -q '"version"' <<< "${body%$'\n'*}"
}

invokeai_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(invokeai_config_host)"
  port="$(invokeai_config_port)"
  probe_host="$(invokeai_probe_host "$host")"
  if [[ "$probe_host" == *:* ]]; then
    probe_url="http://[${probe_host}]:${port}/api/v1/app/version"
  elif [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/v1/app/version"
  else
    probe_url="${probe_host}:${port}/api/v1/app/version"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if invokeai_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

invokeai_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! invokeai_version_valid "$requested"; then
      msg_error "Invalid INVOKEAI_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "$requested"
    return 0
  fi

  local ver=""
  ver="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://pypi.org/pypi/invokeai/json" 2>/dev/null |
    jq -r '.info.version // empty' 2>/dev/null || true)"
  if [[ -n "$ver" ]] && invokeai_version_valid "$ver"; then
    printf '%s\n' "$ver"
  else
    printf '%s\n' "$INVOKEAI_DEFAULT_VERSION"
  fi
}

invokeai_stage_venv() {
  local version="$1"
  local backend="$2"
  local var_dir venv_next
  var_dir="$(invokeai_env_value "INVOKEAI_VAR" || true)"
  var_dir="${var_dir:-$INVOKEAI_VAR_DIR}"
  venv_next="${var_dir}/${backend}/venv.next"

  rm -rf "$venv_next"
  mkdir -p "$(dirname "$venv_next")"

  if ! uv venv --python 3.12 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$venv_next"
    return 1
  fi

  if ! uv pip install --python "${venv_next}/bin/python" --torch-backend="$backend" "invokeai==${version}" >/dev/null 2>&1; then
    rm -rf "$venv_next"
    return 1
  fi
  return 0
}

invokeai_run_setup() {
  if [[ ! -x /usr/local/bin/invokeai-setup ]]; then
    return 1
  fi
  /usr/local/bin/invokeai-setup --quiet
}

invokeai_rollback_and_probe() {
  local backend="$1"
  local var_dir venv_dir venv_prev
  var_dir="$(invokeai_env_value "INVOKEAI_VAR" || true)"
  var_dir="${var_dir:-$INVOKEAI_VAR_DIR}"
  venv_dir="${var_dir}/${backend}/venv"
  venv_prev="${var_dir}/${backend}/venv.previous"

  if [[ ! -d "$venv_prev" ]]; then
    msg_error "Backup InvokeAI venv missing; rollback failed"
    return 1
  fi

  systemctl stop invokeai 2>/dev/null || true
  rm -rf "${venv_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$venv_prev" "$venv_dir"

  local setup_failed=0
  if ! invokeai_run_setup; then
    msg_error "Rollback setup failed; attempting service restart anyway"
    setup_failed=1
  fi
  if ! systemctl restart invokeai; then
    msg_error "Rollback service restart failed; check journalctl -u invokeai"
    return 1
  fi
  if ! invokeai_wait_for_health; then
    msg_error "Rollback restarted InvokeAI, but /api/v1/app/version probe still failed"
    return 1
  fi
  rm -rf "${venv_dir}.failed"
  if ((setup_failed == 1)); then
    msg_error "Rolled back ${APP} and restarted, but setup command failed; check journalctl -u invokeai"
    return 1
  fi
  msg_ok "Rolled back ${APP} and verified health probe"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/invokeai-web ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.12" setup_uv
  fi

  local version="" backend=""
  version="$(invokeai_resolve_version "${INVOKEAI_VERSION:-}")" || exit 1
  backend="$(invokeai_config_backend)"

  local current_version=""
  if [[ -f "${INVOKEAI_ROOT_DIR}/version.txt" ]]; then
    current_version="$(cat "${INVOKEAI_ROOT_DIR}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${INVOKEAI_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local var_dir venv_dir venv_next venv_prev
  var_dir="$(invokeai_env_value "INVOKEAI_VAR" || true)"
  var_dir="${var_dir:-$INVOKEAI_VAR_DIR}"
  venv_dir="${var_dir}/${backend}/venv"
  venv_next="${var_dir}/${backend}/venv.next"
  venv_prev="${var_dir}/${backend}/venv.previous"

  msg_info "Staging ${APP} ${version} (${backend}) before stopping service"
  if ! invokeai_stage_venv "$version" "$backend"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP} service"
  systemctl stop invokeai 2>/dev/null || true

  rm -rf "$venv_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  mv "$venv_next" "$venv_dir"
  for _venv_script in "${venv_dir}/bin"/*; do
    [[ -f "$_venv_script" && ! -L "$_venv_script" ]] || continue
    if IFS= read -r _shebang_line < "$_venv_script" && [[ "$_shebang_line" == '#!'*python* ]]; then
      sed -i "1s|.*|#!${venv_dir}/bin/python|" "$_venv_script"
    fi
  done

  if ! invokeai_run_setup; then
    msg_error "invokeai-setup failed after swap, rolling back"
    invokeai_rollback_and_probe "$backend" || true
    exit 1
  fi

  msg_info "Starting ${APP}"
  if ! systemctl restart invokeai; then
    msg_error "Service start failed after swap, rolling back"
    invokeai_rollback_and_probe "$backend" || true
    exit 1
  fi

  msg_info "Verifying ${APP} API health"
  if ! invokeai_wait_for_health; then
    msg_error "API version probe failed after swap, rolling back"
    invokeai_rollback_and_probe "$backend" || true
    exit 1
  fi

  printf '%s\n' "$version" > "${INVOKEAI_ROOT_DIR}/version.txt"
  rm -rf "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  INVOKEAI_HOST="${INVOKEAI_HOST:-${var_invokeai_host:-$INVOKEAI_DEFAULT_HOST}}"
  INVOKEAI_PORT="${INVOKEAI_PORT:-${var_invokeai_port:-$INVOKEAI_DEFAULT_PORT}}"
  INVOKEAI_TORCH_BACKEND="${INVOKEAI_TORCH_BACKEND:-${var_invokeai_torch_backend:-$INVOKEAI_DEFAULT_BACKEND}}"

  if ! invokeai_host_valid "$INVOKEAI_HOST"; then
    msg_error "Invalid INVOKEAI_HOST '${INVOKEAI_HOST}'"
    exit 1
  fi
  invokeai_port_valid "INVOKEAI_PORT" "$INVOKEAI_PORT" || exit 1
  if ! invokeai_backend_valid "$INVOKEAI_TORCH_BACKEND"; then
    msg_error "Invalid INVOKEAI_TORCH_BACKEND '${INVOKEAI_TORCH_BACKEND}' (expected cpu, cu130, xpu, or rocm7.2)"
    exit 1
  fi

  export var_invokeai_host="$INVOKEAI_HOST"
  export var_invokeai_port="$INVOKEAI_PORT"
  export var_invokeai_torch_backend="$INVOKEAI_TORCH_BACKEND"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container (plain HTTP) or via an authenticated TLS reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}${INVOKEAI_HOST}:${INVOKEAI_PORT}${CL}"
fi
