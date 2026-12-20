#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/WebODM/WebODM

APP="Web OpenDroneMap"
var_tags="${var_tags:-mapping;drone;gis;photogrammetry}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="web-opendronemap"
var_install="${NSAPP}-install"
color
catch_errors

WEBODM_DEFAULT_HOST="127.0.0.1"
WEBODM_DEFAULT_PORT="18145"
WEBODM_DEFAULT_VERSION="4.1.1"
WEBODM_ROOT="/opt/web-opendronemap"
WEBODM_ENV_FILE="${WEBODM_ROOT}/web-opendronemap.env"
WEBODM_GITHUB_REPO="WebODM/WebODM"

webodm_host_valid() {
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

webodm_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

webodm_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

webodm_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WEBODM_ENV_FILE" ]] || return 1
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
  done < "$WEBODM_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

webodm_config_host() {
  local val
  val="$(webodm_env_value "WEBODM_HOST" || true)"
  if [[ -n "$val" ]] && webodm_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$WEBODM_DEFAULT_HOST"
  fi
}

webodm_config_port() {
  local val
  val="$(webodm_env_value "WEBODM_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "$WEBODM_DEFAULT_PORT"
  fi
}

webodm_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

webodm_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" =~ ^[23][0-9]{2}$ ]]
}

webodm_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(webodm_config_host)"
  port="$(webodm_config_port)"
  probe_host="$(webodm_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if webodm_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

webodm_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! webodm_version_valid "$requested"; then
      msg_error "Invalid WEBODM_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${WEBODM_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && webodm_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$WEBODM_DEFAULT_VERSION"
  fi
}

webodm_stage_release() {
  local version="$1"
  local app_next="${WEBODM_ROOT}/app.next"
  local venv_next="${WEBODM_ROOT}/.venv.next"
  local tmp_tar tmp_extract gdal_ver
  tmp_tar="$(mktemp /tmp/webodm.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/webodm-src.XXXXXX)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
    "https://github.com/${WEBODM_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
      "https://github.com/${WEBODM_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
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

  if [[ -f "${app_next}/package.json" ]]; then
    if ! (
      cd "$app_next" || exit 1
      npm install --no-audit --no-fund >/dev/null 2>&1 &&
        npm install -g webpack@5.89.0 webpack-cli@5.1.4 >/dev/null 2>&1 &&
        webpack --mode production >/dev/null 2>&1
    ); then
      rm -rf "$app_next" "$venv_next"
      return 1
    fi
  fi

  gdal_ver="$(gdal-config --version 2>/dev/null | cut -d. -f1-2 || true)"
  if ! uv venv --python 3.14 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  if ! uv pip install --python "${venv_next}/bin/python" \
    --no-binary rasterio,pyproj \
    -r "${app_next}/requirements.txt" \
    ${gdal_ver:+"gdal[numpy]==${gdal_ver}.*"} >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  return 0
}

webodm_rollback_and_probe() {
  local app_dir="${WEBODM_ROOT}/app"
  local app_prev="${WEBODM_ROOT}/app.previous"
  local venv_dir="${WEBODM_ROOT}/.venv"
  local venv_prev="${WEBODM_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup WebODM directories missing; rollback failed"
    return 1
  fi

  systemctl stop web-opendronemap 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl restart web-opendronemap; then
    msg_error "Rollback failed to restart web-opendronemap"
    return 1
  fi
  if ! webodm_wait_for_health; then
    msg_error "Rolled back WebODM, but GET / probe still failed"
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

  local launcher_target=""
  launcher_target="$(readlink -f /usr/local/bin/web-opendronemap 2>/dev/null || true)"
  if [[ ! -x /usr/local/bin/web-opendronemap || ! -d "${WEBODM_ROOT}/app" || ! -d "${WEBODM_ROOT}/.venv" || "$launcher_target" == *"/current/"* || "$launcher_target" == *"/versions/"* || "$launcher_target" == *"/libexec/"* ]]; then
    msg_error "${APP} uses a legacy tap layout or incomplete native installation; recreate the container with the native installer."
    exit 1
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi
  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.14" setup_uv
  fi

  local version=""
  version="$(webodm_resolve_version "${WEBODM_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${WEBODM_ROOT}/version.txt" ]]; then
    current_version="$(cat "${WEBODM_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${WEBODM_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! webodm_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${WEBODM_ROOT}/app"
  local app_next="${WEBODM_ROOT}/app.next"
  local app_prev="${WEBODM_ROOT}/app.previous"
  local venv_dir="${WEBODM_ROOT}/.venv"
  local venv_next="${WEBODM_ROOT}/.venv.next"
  local venv_prev="${WEBODM_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop web-opendronemap 2>/dev/null || true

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

  msg_info "Running migrations and static collection"
  if ! /usr/local/bin/web-opendronemap migrate; then
    msg_error "Migration failed after swap, rolling back"
    webodm_rollback_and_probe || true
    exit 1
  fi

  msg_info "Restarting ${APP}"
  if ! systemctl restart web-opendronemap; then
    msg_error "Service restart failed after swap, rolling back"
    webodm_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} web UI"
  if ! webodm_wait_for_health; then
    msg_error "GET / probe failed after swap, rolling back"
    webodm_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${WEBODM_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WEBODM_HOST="${WEBODM_HOST:-$WEBODM_DEFAULT_HOST}"
  WEBODM_PORT="${WEBODM_PORT:-$WEBODM_DEFAULT_PORT}"

  if ! webodm_host_valid "$WEBODM_HOST"; then
    msg_error "Invalid WEBODM_HOST '${WEBODM_HOST}'"
    exit 1
  fi
  webodm_port_valid "WEBODM_PORT" "$WEBODM_PORT" || exit 1

  export var_web_opendronemap_host="$WEBODM_HOST"
  export var_web_opendronemap_port="$WEBODM_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${WEBODM_HOST}:${WEBODM_PORT}${CL}"
fi
