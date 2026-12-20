#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mrusse/soularr

APP="Soularr"
var_tags="${var_tags:-music;lidarr;soulseek}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="soularr"
var_install="${NSAPP}-install"
color
catch_errors

SOULARR_DEFAULT_HOST="127.0.0.1"
SOULARR_DEFAULT_PORT="18047"
SOULARR_DEFAULT_VERSION="1.2.3"
SOULARR_ROOT="/opt/soularr"
SOULARR_ENV_FILE="${SOULARR_ROOT}/soularr.env"
SOULARR_GITHUB_REPO="mrusse/soularr"

soularr_host_valid() {
  local host="$1"
  case "$host" in
    localhost|::1|"[::1]") return 0 ;;
    *) ;;
  esac
  if [[ "$host" =~ ^127\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local IFS='.'
    local -a octets
    read -ra octets <<< "$host"
    local o
    for o in "${octets[@]}"; do
      [[ "$o" =~ ^(0|[1-9][0-9]*)$ ]] && (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
  fi
  return 1
}

soularr_port_valid() {
  local port="$1"
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 ))
}

soularr_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" != .* && "$version" != *..* ]] || return 1
  [[ "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

soularr_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$SOULARR_ENV_FILE" ]] || return 1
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
  done < "$SOULARR_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

soularr_config_host() {
  local val
  val="$(soularr_env_value "SOULARR_HOST" || true)"
  if [[ -n "$val" ]] && soularr_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$SOULARR_DEFAULT_HOST"
  fi
}

soularr_config_port() {
  local val
  val="$(soularr_env_value "SOULARR_PORT" || true)"
  if [[ -n "$val" ]] && soularr_port_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$SOULARR_DEFAULT_PORT"
  fi
}

soularr_probe_host() {
  local host="$1"
  case "$host" in
    localhost|"") printf '127.0.0.1\n' ;;
    ::1|"[::1]") printf '[::1]\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

soularr_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

soularr_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(soularr_config_host)"
  port="$(soularr_config_port)"
  probe_host="$(soularr_probe_host "$host")"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if soularr_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

soularr_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! soularr_version_valid "$requested"; then
      msg_error "Invalid SOULARR_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${SOULARR_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && soularr_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$SOULARR_DEFAULT_VERSION"
  fi
}

soularr_stage_release() {
  local version="$1"
  local app_next="${SOULARR_ROOT}/app.next"
  local venv_next="${SOULARR_ROOT}/.venv.next"
  local tmp_tar tmp_extract
  tmp_tar="$(mktemp /tmp/soularr.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/soularr-src.XXXXXX)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${SOULARR_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${SOULARR_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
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

  if [[ ! -f "${app_next}/requirements.txt" ]]; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi

  if ! uv venv --python 3.12 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  if ! uv pip install --python "${venv_next}/bin/python" -r "${app_next}/requirements.txt" flask waitress >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  return 0
}

soularr_rollback_and_probe() {
  local app_dir="${SOULARR_ROOT}/app"
  local app_prev="${SOULARR_ROOT}/app.previous"
  local venv_dir="${SOULARR_ROOT}/.venv"
  local venv_prev="${SOULARR_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup Soularr directories missing; rollback failed"
    return 1
  fi

  systemctl stop soularr 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart soularr; then
    msg_error "Rollback failed to restart soularr"
    return 1
  fi
  if ! soularr_wait_for_health; then
    msg_error "Rolled back Soularr, but WebUI probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified WebUI"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/soularr ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.12" setup_uv
  fi

  local version=""
  version="$(soularr_resolve_version "${SOULARR_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${SOULARR_ROOT}/version.txt" ]]; then
    current_version="$(cat "${SOULARR_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${SOULARR_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! soularr_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${SOULARR_ROOT}/app"
  local app_next="${SOULARR_ROOT}/app.next"
  local app_prev="${SOULARR_ROOT}/app.previous"
  local venv_dir="${SOULARR_ROOT}/.venv"
  local venv_next="${SOULARR_ROOT}/.venv.next"
  local venv_prev="${SOULARR_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop soularr 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  mv "$app_next" "$app_dir"
  mv "$venv_next" "$venv_dir"

  msg_info "Restarting ${APP}"
  if ! systemctl restart soularr; then
    msg_error "Service restart failed after swap, rolling back"
    soularr_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} WebUI"
  if ! soularr_wait_for_health; then
    msg_error "WebUI probe failed after swap, rolling back"
    soularr_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${SOULARR_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  SOULARR_HOST="${SOULARR_HOST:-$SOULARR_DEFAULT_HOST}"
  SOULARR_PORT="${SOULARR_PORT:-$SOULARR_DEFAULT_PORT}"

  if ! soularr_host_valid "$SOULARR_HOST"; then
    msg_error "Invalid SOULARR_HOST '${SOULARR_HOST}' (must be loopback 127.x, localhost, or ::1)"
    exit 1
  fi
  if ! soularr_port_valid "$SOULARR_PORT"; then
    msg_error "Invalid SOULARR_PORT '${SOULARR_PORT}' (must be 1..65535 without leading zeros)"
    exit 1
  fi

  export var_soularr_host="$SOULARR_HOST"
  export var_soularr_port="$SOULARR_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access the loopback WebUI via SSH tunnel or an authenticated TLS reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://$(soularr_probe_host "$SOULARR_HOST"):${SOULARR_PORT}${CL}"
fi
