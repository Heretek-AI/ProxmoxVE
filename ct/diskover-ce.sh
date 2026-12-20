#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/diskoverdata/diskover-community

APP="Diskover CE"
var_tags="${var_tags:-search;indexing;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="diskover-ce"
var_install="${NSAPP}-install"
color
catch_errors

DISKOVER_CE_DEFAULT_HOST="127.0.0.1"
DISKOVER_CE_DEFAULT_PORT="18140"
DISKOVER_CE_DEFAULT_VERSION="2.3.5"
DISKOVER_CE_ENV_FILE="/opt/diskover-ce/diskover-ce.env"
DISKOVER_CE_ROOT="/opt/diskover-ce"
DISKOVER_CE_GITHUB_REPO="diskoverdata/diskover-community"

# Accept valid IPv4 literals or RFC-1123 hostnames without whitespace or
# path characters (matching formula host validation).
diskover_host_valid() {
  local host="$1"
  [[ -n "$host" && "$host" != [[:space:]]* && "$host" != *[[:space:]]* ]] || return 1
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
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

# Strip optional leading zeros, reject values > 5 digits or outside 1..65535.
diskover_port_normalize() {
  local port="$1"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
  local val=$((10#$port))
  (( val >= 1 && val <= 65535 )) || return 1
  printf '%s\n' "$val"
}

diskover_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

diskover_ce_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$DISKOVER_CE_ENV_FILE" ]] || return 1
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
  done < "$DISKOVER_CE_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

diskover_ce_config_host() {
  local val
  val="$(diskover_ce_env_value "DISKOVER_CE_HOST" || true)"
  if [[ -n "$val" ]] && diskover_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "$DISKOVER_CE_DEFAULT_HOST"
  fi
}

diskover_ce_config_port() {
  local val norm
  val="$(diskover_ce_env_value "DISKOVER_CE_PORT" || true)"
  if norm="$(diskover_port_normalize "$val" 2>/dev/null)"; then
    printf '%s\n' "$norm"
  else
    printf '%s\n' "$DISKOVER_CE_DEFAULT_PORT"
  fi
}

diskover_ce_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

diskover_ce_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi "diskover ce" <<< "${body%$'\n'*}"
}

diskover_ce_wait_for_site() {
  local host port probe_host probe_url deadline
  host="$(diskover_ce_config_host)"
  port="$(diskover_ce_config_port)"
  probe_host="$(diskover_ce_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/login.php"
  else
    probe_url="${probe_host}:${port}/login.php"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if diskover_ce_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

diskover_ce_resolve_version() {
  local requested="${1:-}"
  if [[ -n "$requested" ]]; then
    if ! diskover_version_valid "$requested"; then
      msg_error "Invalid DISKOVER_VERSION '${requested}'"
      return 1
    fi
    printf '%s\n' "${requested#v}"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/${DISKOVER_CE_GITHUB_REPO}/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  tag="${tag#v}"
  if [[ -n "$tag" ]] && diskover_version_valid "$tag"; then
    printf '%s\n' "$tag"
  else
    printf '%s\n' "$DISKOVER_CE_DEFAULT_VERSION"
  fi
}

diskover_ce_patch_python312() {
  local app_dir="$1"
  local f
  for f in "${app_dir}/diskover/diskover_db.py" "${app_dir}/diskover/diskover_elasticsearch.py"; do
    [[ -f "$f" ]] || continue
    if grep -q "from distutils.util import strtobool" "$f"; then
      sed -i 's/from distutils.util import strtobool/def strtobool(v): return str(v).strip().lower() in ("y", "yes", "t", "true", "on", "1")/' "$f"
    fi
  done
}

diskover_ce_stage_release() {
  local version="$1"
  local app_next="${DISKOVER_CE_ROOT}/app.next"
  local venv_next="${DISKOVER_CE_ROOT}/.venv.next"
  local tmp_tar tmp_extract
  tmp_tar="$(mktemp /tmp/diskover-ce.XXXXXX.tar.gz)"
  tmp_extract="$(mktemp -d /tmp/diskover-ce-src.XXXXXX)"

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${DISKOVER_CE_GITHUB_REPO}/archive/refs/tags/v${version}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${DISKOVER_CE_GITHUB_REPO}/archive/refs/tags/${version}.tar.gz" -o "$tmp_tar"; then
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

  diskover_ce_patch_python312 "$app_next"

  if [[ ! -f "${app_next}/diskover/requirements.txt" ]]; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi

  if ! uv venv --python 3.12 "$venv_next" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi

  if ! uv pip install --python "${venv_next}/bin/python" -r "${app_next}/diskover/requirements.txt" >/dev/null 2>&1; then
    rm -rf "$app_next" "$venv_next"
    return 1
  fi
  return 0
}

diskover_ce_rollback_and_probe() {
  local app_dir="${DISKOVER_CE_ROOT}/app"
  local app_prev="${DISKOVER_CE_ROOT}/app.previous"
  local venv_dir="${DISKOVER_CE_ROOT}/.venv"
  local venv_prev="${DISKOVER_CE_ROOT}/.venv.previous"

  if [[ ! -d "$app_prev" || ! -d "$venv_prev" ]]; then
    msg_error "Backup release directories missing; rollback failed; check journalctl -u diskover-ce"
    return 1
  fi

  systemctl stop diskover-ce 2>/dev/null || true
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  [[ -e "$app_dir" ]] && mv "$app_dir" "${app_dir}.failed"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "${venv_dir}.failed"
  mv "$app_prev" "$app_dir"
  mv "$venv_prev" "$venv_dir"

  if ! systemctl start diskover-ce; then
    msg_error "Rollback failed; check journalctl -u diskover-ce"
    return 1
  fi
  if ! diskover_ce_wait_for_site; then
    msg_error "Rollback restarted service, but login page probe still failed; check journalctl -u diskover-ce"
    return 1
  fi
  rm -rf "${app_dir}.failed" "${venv_dir}.failed"
  msg_ok "Rolled back ${APP} and verified login page"
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/diskover-ce ]]; then
    msg_error "No ${APP} installation found"
    exit
  fi

  local launcher_target=""
  launcher_target="$(readlink -f /usr/local/bin/diskover-ce 2>/dev/null || true)"
  if [[ "$launcher_target" == *"/current/"* || "$launcher_target" == *"/versions/"* || "$launcher_target" == *"/libexec/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.12" setup_uv
  fi

  local version=""
  version="$(diskover_ce_resolve_version "${DISKOVER_VERSION:-}")" || exit 1

  local current_version=""
  if [[ -f "${DISKOVER_CE_ROOT}/version.txt" ]]; then
    current_version="$(cat "${DISKOVER_CE_ROOT}/version.txt")"
  fi

  if [[ -n "$current_version" && "$current_version" == "$version" && -z "${DISKOVER_FORCE_UPDATE:-}" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  msg_info "Staging ${APP} ${version} before stopping service"
  if ! diskover_ce_stage_release "$version"; then
    msg_error "Failed to stage ${APP} ${version}; existing installation untouched"
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  local app_dir="${DISKOVER_CE_ROOT}/app"
  local app_next="${DISKOVER_CE_ROOT}/app.next"
  local app_prev="${DISKOVER_CE_ROOT}/app.previous"
  local venv_dir="${DISKOVER_CE_ROOT}/.venv"
  local venv_next="${DISKOVER_CE_ROOT}/.venv.next"
  local venv_prev="${DISKOVER_CE_ROOT}/.venv.previous"

  msg_info "Stopping ${APP} service"
  systemctl stop diskover-ce 2>/dev/null || true

  rm -rf "$app_prev" "$venv_prev"
  [[ -e "$app_dir" ]] && mv "$app_dir" "$app_prev"
  [[ -e "$venv_dir" ]] && mv "$venv_dir" "$venv_prev"
  if ! mv "$app_next" "$app_dir"; then
    msg_error "Failed to move staged app into place; restoring previous release"
    [[ -e "$app_prev" ]] && mv "$app_prev" "$app_dir"
    [[ -e "$venv_prev" ]] && mv "$venv_prev" "$venv_dir"
    systemctl start diskover-ce 2>/dev/null || true
    exit 1
  fi
  if ! mv "$venv_next" "$venv_dir"; then
    msg_error "Failed to move staged venv into place; restoring previous release"
    [[ -e "$app_dir" ]] && mv "$app_dir" "$app_next"
    [[ -e "$app_prev" ]] && mv "$app_prev" "$app_dir"
    [[ -e "$venv_prev" ]] && mv "$venv_prev" "$venv_dir"
    systemctl start diskover-ce 2>/dev/null || true
    exit 1
  fi

  msg_info "Starting ${APP}"
  if ! systemctl start diskover-ce; then
    msg_error "Service start failed after swap, rolling back"
    diskover_ce_rollback_and_probe || true
    exit 1
  fi

  msg_info "Verifying ${APP} web UI"
  if ! diskover_ce_wait_for_site; then
    msg_error "Login page probe failed after swap, rolling back"
    diskover_ce_rollback_and_probe || true
    exit 1
  fi

  printf '%s\n' "$version" > "${DISKOVER_CE_ROOT}/version.txt"
  rm -rf "$app_prev" "$venv_prev"
  msg_ok "Updated ${APP} to ${version}"
  exit
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  DISKOVER_HOST="${DISKOVER_HOST:-${var_diskover_ce_host:-$DISKOVER_CE_DEFAULT_HOST}}"
  DISKOVER_PORT="${DISKOVER_PORT:-${var_diskover_ce_port:-$DISKOVER_CE_DEFAULT_PORT}}"

  if ! diskover_host_valid "$DISKOVER_HOST"; then
    msg_error "Invalid DISKOVER_HOST '${DISKOVER_HOST}' (must be an IPv4 literal or hostname without whitespace)"
    exit 1
  fi
  if ! DISKOVER_PORT="$(diskover_port_normalize "$DISKOVER_PORT")"; then
    msg_error "Invalid DISKOVER_PORT '${DISKOVER_PORT}' (must be 1..65535)"
    exit 1
  fi
  if [[ -n "${DISKOVER_VERSION:-}" ]] && ! diskover_version_valid "$DISKOVER_VERSION"; then
    msg_error "Invalid DISKOVER_VERSION '${DISKOVER_VERSION}'"
    exit 1
  fi

  export var_diskover_ce_host="$DISKOVER_HOST"
  export var_diskover_ce_port="$DISKOVER_PORT"

  start
  build_container
  description

  msg_ok "Completed successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} Access it inside the container or via an authenticated reverse proxy:${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://${DISKOVER_HOST}:${DISKOVER_PORT}/login.php${CL}"
fi
