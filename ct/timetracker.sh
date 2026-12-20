#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DRYTRIX/TimeTracker

APP="TimeTracker"
var_tags="${var_tags:-time-tracking;invoicing;productivity}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="timetracker"
var_install="${NSAPP}-install"
color
catch_errors

TIMETRACKER_DEFAULT_HOST="127.0.0.1"
TIMETRACKER_DEFAULT_PORT="18060"
TIMETRACKER_DEFAULT_VERSION="5.24.0"
TIMETRACKER_ROOT="/opt/timetracker"
TIMETRACKER_ENV_FILE="${TIMETRACKER_ROOT}/timetracker.env"
TIMETRACKER_GITHUB_REPO="DRYTRIX/TimeTracker"

timetracker_host_valid() {
  case "$1" in
    127.0.0.1|localhost) return 0 ;;
    *) return 1 ;;
  esac
}

timetracker_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

timetracker_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

timetracker_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$TIMETRACKER_ENV_FILE" ]] || return 1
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
  done < "$TIMETRACKER_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

timetracker_config_port() {
  local val
  val="$(timetracker_env_value "PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$TIMETRACKER_DEFAULT_PORT"
  fi
}

timetracker_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

timetracker_wait_for_health() {
  local port deadline probe_url
  port="$(timetracker_config_port)"
  probe_url="http://127.0.0.1:${port}/_ready"
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if timetracker_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

timetracker_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! timetracker_version_valid "$requested"; then
      msg_error "Invalid TIMETRACKER_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${TIMETRACKER_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && timetracker_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$TIMETRACKER_DEFAULT_VERSION"
  fi
}

timetracker_patch_start() {
  local app_dir="$1"
  local run_dir="${2:-$app_dir}"
  local venv_dir="${3:-${TIMETRACKER_ROOT}/.venv}"
  local target=""
  if [[ -f "${app_dir}/docker/start-fixed.py" ]]; then
    target="${app_dir}/docker/start-fixed.py"
  elif [[ -f "${app_dir}/start.py" ]]; then
    target="${app_dir}/start.py"
  fi
  if [[ -n "$target" ]]; then
    sed -i \
      -e "s|0\.0\.0\.0|127.0.0.1|g" \
      -e "s|/usr/local/bin/gunicorn|${venv_dir}/bin/gunicorn|g" \
      -e "s|/app|${run_dir}|g" \
      "$target"
  fi
}

timetracker_stage_release() {
  local version="$1"
  local app_next="${TIMETRACKER_ROOT}/app.next"
  local venv_next="${TIMETRACKER_ROOT}/.venv.next"
  local tmp_tar tmp_extract req_tmp
  tmp_tar="$(mktemp /tmp/timetracker.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/timetracker-src.XXXXXX)"
  req_tmp="$(mktemp /tmp/timetracker-req.XXXXXX.txt)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${TIMETRACKER_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${TIMETRACKER_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
      rm -rf "$tmp_tar" "$tmp_extract" "$req_tmp"
      return 1
    fi
  fi

  if ! tar -xzf "$tmp_tar" -C "$tmp_extract" --strip-components=1; then
    rm -rf "$tmp_tar" "$tmp_extract" "$req_tmp"
    return 1
  fi
  rm -f "$tmp_tar"

  rm -rf "$app_next" "$venv_next"
  mkdir -p "$app_next"
  cp -a "${tmp_extract}/." "${app_next}/"
  rm -rf "$tmp_extract"

  if [[ -f "${app_next}/package.json" ]]; then
    if ! (cd "$app_next" && npm ci --ignore-scripts --no-audit --no-fund >/dev/null 2>&1 && npm run build:docker >/dev/null 2>&1); then
      rm -rf "$app_next" "$venv_next" "$req_tmp"
      return 1
    fi
  fi

  if [[ ! -f "${app_next}/requirements.txt" ]]; then
    rm -rf "$app_next" "$venv_next" "$req_tmp"
    return 1
  fi
  grep -vi '^psycogreen==' "${app_next}/requirements.txt" >"$req_tmp"

  if ! uv venv --python 3.13 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next" "$req_tmp"
    return 1
  fi
  if ! uv pip install --python "${venv_next}/bin/python" -r "$req_tmp" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next" "$req_tmp"
    return 1
  fi
  rm -f "$req_tmp"
  if [[ -d "${app_next}/translations" ]]; then
    (cd "$app_next" && "${venv_next}/bin/pybabel" compile -d translations >/dev/null 2>&1) || true
  fi
  timetracker_patch_start "$app_next" "${TIMETRACKER_ROOT}/app" "${TIMETRACKER_ROOT}/.venv"
  return 0
}

timetracker_rollback_and_probe() {
  local app_dir="${TIMETRACKER_ROOT}/app"
  local app_prev="${TIMETRACKER_ROOT}/app.previous"
  local venv_dir="${TIMETRACKER_ROOT}/.venv"
  local venv_prev="${TIMETRACKER_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup TimeTracker directories missing; rollback failed"
    return 1
  fi

  systemctl stop timetracker 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart timetracker; then
    msg_error "Rollback failed to restart timetracker"
    return 1
  fi
  if ! timetracker_wait_for_health; then
    msg_error "Rolled back TimeTracker, but /_ready probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified /_ready"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/timetracker ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="22" setup_nodejs
  fi
  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.13" setup_uv
  fi

  local version=""
  version="$(timetracker_resolve_version "${TIMETRACKER_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${TIMETRACKER_ROOT}/version.txt" ]]; then
    current_version="$(cat "${TIMETRACKER_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${TIMETRACKER_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! timetracker_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${TIMETRACKER_ROOT}/app"
  local app_next="${TIMETRACKER_ROOT}/app.next"
  local app_prev="${TIMETRACKER_ROOT}/app.previous"
  local venv_dir="${TIMETRACKER_ROOT}/.venv"
  local venv_next="${TIMETRACKER_ROOT}/.venv.next"
  local venv_prev="${TIMETRACKER_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop timetracker 2>/dev/null || true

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

  msg_info "Restarting ${APP}"
  if ! systemctl restart timetracker; then
    msg_error "Service restart failed after swap, rolling back"
    timetracker_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} /_ready"
  if ! timetracker_wait_for_health; then
    msg_error "/_ready probe failed after swap, rolling back"
    timetracker_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${TIMETRACKER_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  TIMETRACKER_HOST="${TIMETRACKER_HOST:-$TIMETRACKER_DEFAULT_HOST}"
  TIMETRACKER_PORT="${TIMETRACKER_PORT:-$TIMETRACKER_DEFAULT_PORT}"

  if ! timetracker_host_valid "$TIMETRACKER_HOST"; then
    msg_error "Invalid TIMETRACKER_HOST '${TIMETRACKER_HOST}' (must be 127.0.0.1 or localhost)"
    exit 1
  fi
  timetracker_port_valid "TIMETRACKER_PORT" "$TIMETRACKER_PORT" || exit 1

  export var_timetracker_host="$TIMETRACKER_HOST"
  export var_timetracker_port="$TIMETRACKER_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container (plain HTTP) or via an authenticated TLS reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}${TIMETRACKER_HOST}:${TIMETRACKER_PORT}${CL}"
fi
