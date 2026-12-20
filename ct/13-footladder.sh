#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wasi-master/13ft

APP="13 Foot Ladder"
var_tags="${var_tags:-proxy;reader;articles}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="13-footladder"
var_install="${NSAPP}-install"
color
catch_errors

THIRTEEN_FOOTLADDER_DEFAULT_HOST="127.0.0.1"
THIRTEEN_FOOTLADDER_DEFAULT_PORT="18156"
THIRTEEN_FOOTLADDER_DEFAULT_VERSION="0.5.0"
THIRTEEN_FOOTLADDER_ROOT="/opt/thirteen-footladder"
THIRTEEN_FOOTLADDER_ENV_FILE="${THIRTEEN_FOOTLADDER_ROOT}/thirteen-footladder.env"
THIRTEEN_FOOTLADDER_GITHUB_REPO="wasi-master/13ft"

thirteen_footladder_host_valid() {
  local host="$1"
  [[ -n "$host" && ! "$host" =~ [[:space:]] && ! "$host" =~ [/\\] ]]
}

thirteen_footladder_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

thirteen_footladder_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

thirteen_footladder_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$THIRTEEN_FOOTLADDER_ENV_FILE" ]] || return 1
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
  done < "$THIRTEEN_FOOTLADDER_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

thirteen_footladder_config_host() {
  local val
  val="$(thirteen_footladder_env_value "THIRTEEN_FOOTLADDER_HOST" || true)"
  if [[ -n "$val" ]] && thirteen_footladder_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$THIRTEEN_FOOTLADDER_DEFAULT_HOST"
  fi
}

thirteen_footladder_config_port() {
  local val
  val="$(thirteen_footladder_env_value "THIRTEEN_FOOTLADDER_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$THIRTEEN_FOOTLADDER_DEFAULT_PORT"
  fi
}

thirteen_footladder_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|""|::) printf '127.0.0.1\n' ;;
    \[*\]) printf '%s\n' "$host" ;;
    *:*) printf '[%s]\n' "$host" ;;
    *) printf '%s\n' "$host" ;;
  esac
}

thirteen_footladder_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi "13ft" <<< "${body%$'\n'*}"
}

thirteen_footladder_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(thirteen_footladder_config_host)"
  port="$(thirteen_footladder_config_port)"
  probe_host="$(thirteen_footladder_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if thirteen_footladder_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

thirteen_footladder_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! thirteen_footladder_version_valid "$requested"; then
      msg_error "Invalid THIRTEEN_FOOTLADDER_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${THIRTEEN_FOOTLADDER_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && thirteen_footladder_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$THIRTEEN_FOOTLADDER_DEFAULT_VERSION"
  fi
}

thirteen_footladder_stage_release() {
  local version="$1"
  local app_next="${THIRTEEN_FOOTLADDER_ROOT}/app.next"
  local venv_next="${THIRTEEN_FOOTLADDER_ROOT}/.venv.next"
  local tmp_tar tmp_extract
  tmp_tar="$(mktemp /tmp/13ft.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/13ft-src.XXXXXX)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${THIRTEEN_FOOTLADDER_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${THIRTEEN_FOOTLADDER_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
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

  if ! uv venv --python 3.13 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  if ! uv pip install --python "${venv_next}/bin/python" -r "${app_next}/requirements.txt" gunicorn >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  return 0
}

thirteen_footladder_rollback_and_probe() {
  local app_dir="${THIRTEEN_FOOTLADDER_ROOT}/app"
  local app_prev="${THIRTEEN_FOOTLADDER_ROOT}/app.previous"
  local venv_dir="${THIRTEEN_FOOTLADDER_ROOT}/.venv"
  local venv_prev="${THIRTEEN_FOOTLADDER_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup 13ft directories missing; rollback failed"
    return 1
  fi

  systemctl stop thirteen-footladder 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart thirteen-footladder; then
    msg_error "Rollback failed to restart thirteen-footladder"
    return 1
  fi
  if ! thirteen_footladder_wait_for_health; then
    msg_error "Rolled back 13ft, but GET / probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified GET /"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/thirteen-footladder ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.13" setup_uv
  fi

  local version=""
  version="$(thirteen_footladder_resolve_version "${THIRTEEN_FOOTLADDER_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${THIRTEEN_FOOTLADDER_ROOT}/version.txt" ]]; then
    current_version="$(cat "${THIRTEEN_FOOTLADDER_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${THIRTEEN_FOOTLADDER_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! thirteen_footladder_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${THIRTEEN_FOOTLADDER_ROOT}/app"
  local app_next="${THIRTEEN_FOOTLADDER_ROOT}/app.next"
  local app_prev="${THIRTEEN_FOOTLADDER_ROOT}/app.previous"
  local venv_dir="${THIRTEEN_FOOTLADDER_ROOT}/.venv"
  local venv_next="${THIRTEEN_FOOTLADDER_ROOT}/.venv.next"
  local venv_prev="${THIRTEEN_FOOTLADDER_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop thirteen-footladder 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  if ! mv "$app_next" "$app_dir"; then
    msg_error "Failed to move staged app into place; restoring previous app"
    [[ -e "$app_prev" ]] && mv "$app_prev" "$app_dir"
    [[ -e "$venv_prev" ]] && mv "$venv_prev" "$venv_dir"
    systemctl start thirteen-footladder 2>/dev/null || true
    exit 1
  fi
  if ! mv "$venv_next" "$venv_dir"; then
    msg_error "Failed to move staged venv into place; restoring previous installation"
    [[ -e "$app_dir" ]] && mv "$app_dir" "$app_next"
    [[ -e "$app_prev" ]] && mv "$app_prev" "$app_dir"
    [[ -e "$venv_prev" ]] && mv "$venv_prev" "$venv_dir"
    systemctl start thirteen-footladder 2>/dev/null || true
    exit 1
  fi

  msg_info "Restarting ${APP}"
  if ! systemctl restart thirteen-footladder; then
    msg_error "Service restart failed after swap, rolling back"
    thirteen_footladder_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} web UI"
  if ! thirteen_footladder_wait_for_health; then
    msg_error "GET / probe failed after swap, rolling back"
    thirteen_footladder_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${THIRTEEN_FOOTLADDER_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  THIRTEEN_FOOTLADDER_HOST="${THIRTEEN_FOOTLADDER_HOST:-$THIRTEEN_FOOTLADDER_DEFAULT_HOST}"
  THIRTEEN_FOOTLADDER_PORT="${THIRTEEN_FOOTLADDER_PORT:-$THIRTEEN_FOOTLADDER_DEFAULT_PORT}"

  if ! thirteen_footladder_host_valid "$THIRTEEN_FOOTLADDER_HOST"; then
    msg_error "Invalid THIRTEEN_FOOTLADDER_HOST '${THIRTEEN_FOOTLADDER_HOST}'"
    exit 1
  fi
  thirteen_footladder_port_valid "THIRTEEN_FOOTLADDER_PORT" "$THIRTEEN_FOOTLADDER_PORT" || exit 1

  export var_thirteen_footladder_host="$THIRTEEN_FOOTLADDER_HOST"
  export var_thirteen_footladder_port="$THIRTEEN_FOOTLADDER_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${THIRTEEN_FOOTLADDER_HOST}:${THIRTEEN_FOOTLADDER_PORT}${CL}"
fi
