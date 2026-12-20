#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MODSetter/SurfSense

APP="SurfSense"
var_tags="${var_tags:-ai;research;rag;notebook}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="surfsense"
var_install="${NSAPP}-install"
color
catch_errors

SURFSENSE_DEFAULT_HOST="127.0.0.1"
SURFSENSE_DEFAULT_PORT="18142"
SURFSENSE_DEFAULT_VERSION="2.4.0"
SURFSENSE_ROOT="/opt/surfsense"
SURFSENSE_ENV_FILE="${SURFSENSE_ROOT}/surfsense.env"
SURFSENSE_GITHUB_REPO="MODSetter/SurfSense"

surfsense_host_valid() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  case "$host" in
    localhost|0.0.0.0) return 0 ;;
    *) ;;
  esac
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

surfsense_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

surfsense_allowed_hosts_valid() {
  local val="$1"
  [[ -z "$val" ]] && return 0
  [[ ! "$val" =~ [[:space:]\;\/\$] && "$val" != *",,"* ]] || return 1
  local IFS=','
  local -a items
  read -ra items <<< "$val"
  local item host port
  for item in "${items[@]}"; do
    [[ -n "$item" ]] || return 1
    if [[ "$item" == *:* ]]; then
      host="${item%:*}"
      port="${item##*:}"
      [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
    else
      host="$item"
    fi
    [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  done
  return 0
}

surfsense_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

surfsense_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$SURFSENSE_ENV_FILE" ]] || return 1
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
  done < "$SURFSENSE_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

surfsense_config_host() {
  local val
  val="$(surfsense_env_value "SURFSENSE_HOST" || true)"
  if [[ -n "$val" ]] && surfsense_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$SURFSENSE_DEFAULT_HOST"
  fi
}

surfsense_config_port() {
  local val
  val="$(surfsense_env_value "SURFSENSE_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$SURFSENSE_DEFAULT_PORT"
  fi
}

surfsense_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

surfsense_health_once() {
  local probe_url="$1"
  local response code body
  response="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${response##*$'\n'}"
  body="${response%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

surfsense_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(surfsense_config_host)"
  port="$(surfsense_config_port)"
  probe_host="$(surfsense_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/health"
  else
    probe_url="${probe_host}:${port}/api/health"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if surfsense_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

surfsense_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! surfsense_version_valid "$requested"; then
      msg_error "Invalid SURFSENSE_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${SURFSENSE_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && surfsense_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$SURFSENSE_DEFAULT_VERSION"
  fi
}

surfsense_stage_release() {
  local version="$1"
  local app_next="${SURFSENSE_ROOT}/app.next"
  local tmp_tar tmp_deb tmp_extract tmp_deb_dir deb_url=""
  tmp_tar="$(mktemp /tmp/surfsense.XXXXXX.tar.gz)"
  tmp_deb="$(mktemp /tmp/surfsense.XXXXXX.deb)"
  tmp_extract="$(mktemp -d /tmp/surfsense-src.XXXXXX)"
  tmp_deb_dir="$(mktemp -d /tmp/surfsense-deb.XXXXXX)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${SURFSENSE_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar"; then
    rm -rf "$tmp_tar" "$tmp_deb" "$tmp_extract" "$tmp_deb_dir"
    return 1
  fi
  if ! tar -xzf "$tmp_tar" -C "$tmp_extract" --strip-components=1; then
    rm -rf "$tmp_tar" "$tmp_deb" "$tmp_extract" "$tmp_deb_dir"
    return 1
  fi
  rm -f "$tmp_tar"

  deb_url="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${SURFSENSE_GITHUB_REPO}/releases/tags/v${version}" 2>/dev/null |
    jq -r '.assets[]?.browser_download_url | select(endswith(".deb"))' | head -n1 || true)"
  [[ -n "$deb_url" ]] || deb_url="https://github.com/${SURFSENSE_GITHUB_REPO}/releases/download/v${version}/SurfSense.deb"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 180 \
    "$deb_url" -o "$tmp_deb"; then
    rm -rf "$tmp_deb" "$tmp_extract" "$tmp_deb_dir"
    return 1
  fi
  if ! dpkg-deb -x "$tmp_deb" "$tmp_deb_dir"; then
    rm -rf "$tmp_deb" "$tmp_extract" "$tmp_deb_dir"
    return 1
  fi
  rm -f "$tmp_deb"

  rm -rf "$app_next"
  mkdir -p "$app_next"
  for d in backend frontend models llamacpp sdcpp audiocpp opencode; do
    [[ -e "${tmp_deb_dir}/opt/SurfSense/resources/${d}" ]] && cp -a "${tmp_deb_dir}/opt/SurfSense/resources/${d}" "${app_next}/"
  done
  [[ -d "${tmp_extract}/surfsense_local/headless" ]] && cp -a "${tmp_extract}/surfsense_local/headless" "${app_next}/"
  [[ -d "${tmp_extract}/surfsense_local/sidecars" ]] && cp -a "${tmp_extract}/surfsense_local/sidecars" "${app_next}/"
  [[ -d "${tmp_extract}/docker/surfsense/caddy" ]] && cp -a "${tmp_extract}/docker/surfsense/caddy" "${app_next}/"

  if [[ -f "${app_next}/headless/context-from-env.ts" ]]; then
    sed -i 's/packaged:[[:space:]]*false/packaged: true/g' "${app_next}/headless/context-from-env.ts"
  fi
  rm -rf "$tmp_extract" "$tmp_deb_dir"
  return 0
}

surfsense_rollback_and_probe() {
  local app_dir="${SURFSENSE_ROOT}/app"
  local app_prev="${SURFSENSE_ROOT}/app.previous"

  if [[ ! -d "$app_prev" ]]; then
    msg_error "Backup SurfSense directory missing; rollback failed"
    return 1
  fi

  systemctl stop surfsense 2>/dev/null || true
  rm -rf "${app_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  mv "$app_prev" "$app_dir"

  if ! systemctl restart surfsense; then
    msg_error "Rollback failed to restart surfsense"
    return 1
  fi
  if ! surfsense_wait_for_health; then
    msg_error "Rolled back SurfSense, but /api/health probe still failed"
    return 1
  fi
  rm -rf "${app_dir}.failed"
  msg_ok "Rolled back ${APP} and verified /api/health"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/surfsense ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  local version=""
  version="$(surfsense_resolve_version "${SURFSENSE_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${SURFSENSE_ROOT}/version.txt" ]]; then
    current_version="$(cat "${SURFSENSE_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${SURFSENSE_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! surfsense_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${SURFSENSE_ROOT}/app"
  local app_next="${SURFSENSE_ROOT}/app.next"
  local app_prev="${SURFSENSE_ROOT}/app.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop surfsense 2>/dev/null || true

  rm -rf "$app_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  mv "$app_next" "$app_dir"

  msg_info "Restarting ${APP}"
  if ! systemctl restart surfsense; then
    msg_error "Service restart failed after swap, rolling back"
    surfsense_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} /api/health"
  if ! surfsense_wait_for_health; then
    msg_error "/api/health probe failed after swap, rolling back"
    surfsense_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${SURFSENSE_ROOT}/version.txt"
  rm -rf "$app_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  SURFSENSE_HOST="${SURFSENSE_HOST:-$SURFSENSE_DEFAULT_HOST}"
  SURFSENSE_PORT="${SURFSENSE_PORT:-$SURFSENSE_DEFAULT_PORT}"
  SURFSENSE_ALLOWED_HOSTS="${SURFSENSE_ALLOWED_HOSTS:-}"

  if ! surfsense_host_valid "$SURFSENSE_HOST"; then
    msg_error "Invalid SURFSENSE_HOST '${SURFSENSE_HOST}'"
    exit 1
  fi
  surfsense_port_valid "SURFSENSE_PORT" "$SURFSENSE_PORT" || exit 1
  if ! surfsense_allowed_hosts_valid "$SURFSENSE_ALLOWED_HOSTS"; then
    msg_error "Invalid SURFSENSE_ALLOWED_HOSTS '${SURFSENSE_ALLOWED_HOSTS}'"
    exit 1
  fi

  export var_surfsense_host="$SURFSENSE_HOST"
  export var_surfsense_port="$SURFSENSE_PORT"
  export var_surfsense_allowed_hosts="$SURFSENSE_ALLOWED_HOSTS"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated TLS reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${SURFSENSE_HOST}:${SURFSENSE_PORT}${CL}"
fi
