#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.com/esaqa/psono/psono-server

APP="Psono"
var_tags="${var_tags:-security;password-manager;vault}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="psono"
var_install="${NSAPP}-install"
color
catch_errors

PSONO_DEFAULT_HOST="127.0.0.1"
PSONO_DEFAULT_PORT="18115"
PSONO_DEFAULT_VERSION="7.5.16"
PSONO_ROOT="/opt/psono"
PSONO_ENV_FILE="${PSONO_ROOT}/psono.env"
PSONO_GITLAB_PROJECT="esaqa%2Fpsono%2Fpsono-server"

psono_host_valid() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  if [[ "$host" == "localhost" || "$host" == "0.0.0.0" ]]; then
    return 0
  fi
  if [[ "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    local IFS='.'
    local -a octets
    read -ra octets <<< "$host"
    local o
    for o in "${octets[@]}"; do
      [[ "$o" =~ ^[0-9]+$ ]] && (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
  fi
  return 1
}

psono_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

psono_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

psono_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$PSONO_ENV_FILE" ]] || return 1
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
  done < "$PSONO_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

psono_env_host() {
  local val
  val="$(psono_env_value "PSONO_HOST" || true)"
  if [[ -n "$val" && ! "$val" =~ [[:space:]] ]]; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$PSONO_DEFAULT_HOST"
  fi
}

psono_env_port() {
  local val
  val="$(psono_env_value "PSONO_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$PSONO_DEFAULT_PORT"
  fi
}

psono_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    ::1) printf '[::1]\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

psono_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qiE '"db_read".*true|"healthy".*true' <<< "${body%$'\n'*}"
}

psono_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(psono_env_host)"
  port="$(psono_env_port)"
  probe_host="$(psono_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" || "$probe_host" == "[::1]" ]]; then
    probe_url="http://${probe_host}:${port}/healthcheck/"
  else
    probe_url="${probe_host}:${port}/healthcheck/"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if psono_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

psono_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! psono_version_valid "$requested"; then
      msg_error "Invalid PSONO_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://gitlab.com/api/v4/projects/${PSONO_GITLAB_PROJECT}/releases" 2>/dev/null |
    jq -r '.[0].tag_name // empty' 2>/dev/null || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && psono_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$PSONO_DEFAULT_VERSION"
  fi
}

psono_stage_release() {
  local version="$1"
  local app_next="${PSONO_ROOT}/app.next"
  local venv_next="${PSONO_ROOT}/.venv.next"
  local tmp_tar tmp_extract
  tmp_tar="$(mktemp /tmp/psono.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/psono-src.XXXXXX)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://gitlab.com/esaqa/psono/psono-server/-/archive/v${version}/psono-server-v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://gitlab.com/esaqa/psono/psono-server/-/archive/${version}/psono-server-${version}.tar.gz" -o "$tmp_tar"; then
      rm -rf "$tmp_tar" "$tmp_extract"
      return 1
    fi
  fi

  if ! tar -xzf "$tmp_tar" -C "$tmp_extract" --strip-components=1; then
    rm -rf "$tmp_tar" "$tmp_extract"
    return 1
  fi
  rm -f "$tmp_tar"

  rm -rf "$app_next" "$venv_next"
  mkdir -p "$app_next"
  cp -a "${tmp_extract}/." "${app_next}/"
  rm -rf "$tmp_extract"

  local req_args=("-r" "${app_next}/requirements.txt")
  [[ -f "${app_next}/requirements-amd64.txt" ]] && req_args+=("-r" "${app_next}/requirements-amd64.txt")

  if ! uv venv --python 3.14 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  if ! uv pip install --python "${venv_next}/bin/python" "${req_args[@]}" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  return 0
}

psono_rollback_and_probe() {
  local app_dir="${PSONO_ROOT}/app"
  local app_prev="${PSONO_ROOT}/app.previous"
  local venv_dir="${PSONO_ROOT}/.venv"
  local venv_prev="${PSONO_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup Psono directories missing; rollback failed"
    return 1
  fi

  systemctl stop psono 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart psono; then
    msg_error "Rollback failed to restart psono"
    return 1
  fi
  if ! psono_wait_for_health; then
    msg_error "Rolled back Psono, but /healthcheck/ probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified /healthcheck/"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/psono ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.14" setup_uv
  fi

  local version=""
  version="$(psono_resolve_version "${PSONO_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${PSONO_ROOT}/version.txt" ]]; then
    current_version="$(cat "${PSONO_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${PSONO_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! psono_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${PSONO_ROOT}/app"
  local app_next="${PSONO_ROOT}/app.next"
  local app_prev="${PSONO_ROOT}/app.previous"
  local venv_dir="${PSONO_ROOT}/.venv"
  local venv_next="${PSONO_ROOT}/.venv.next"
  local venv_prev="${PSONO_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop psono 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  mv "$app_next" "$app_dir"
  mv "$venv_next" "$venv_dir"
  for _venv_script in "${venv_dir}/bin"/*; do
    [[ -f "$_venv_script" && ! -L "$_venv_script" ]] || continue
    if IFS= read -r _shebang_line < "$_venv_script" && [[ "$_shebang_line" == '#!'*python* ]]; then
      sed -i "1s|.*|#!${venv_dir}/bin/python|" "$_venv_script"
    fi
  done

  msg_info "Running Psono database migrations"
  if ! /usr/local/bin/psono migrate; then
    msg_error "Database migration failed after swap, rolling back"
    psono_rollback_and_probe || true
    exit 1
  fi

  msg_info "Restarting ${APP}"
  if ! systemctl restart psono; then
    msg_error "Service restart failed after swap, rolling back"
    psono_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} /healthcheck/"
  if ! psono_wait_for_health; then
    msg_error "/healthcheck/ probe failed after swap, rolling back"
    psono_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${PSONO_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  PSONO_HOST="${PSONO_HOST:-$PSONO_DEFAULT_HOST}"
  PSONO_PORT="${PSONO_PORT:-$PSONO_DEFAULT_PORT}"

  if ! psono_host_valid "$PSONO_HOST"; then
    msg_error "Invalid PSONO_HOST '${PSONO_HOST}' (must be IPv4, 0.0.0.0, or localhost)"
    exit 1
  fi
  psono_port_valid "PSONO_PORT" "$PSONO_PORT" || exit 1

  export var_psono_host="$PSONO_HOST"
  export var_psono_port="$PSONO_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container (plain HTTP) or via an authenticated TLS reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}${PSONO_HOST}:${PSONO_PORT}${CL}"
fi
