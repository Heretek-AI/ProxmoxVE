#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/get-iplayer/get_iplayer

APP="Get_iPlayer"
var_tags="${var_tags:-media;pvr;perl}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_get_iplayer_host="${var_get_iplayer_host:-}"
export var_get_iplayer_port="${var_get_iplayer_port:-}"
export var_get_iplayer_base_url="${var_get_iplayer_base_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/get-iplayer-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="get-iplayer"
var_install="${NSAPP}-install"
color
catch_errors

GETIPLAYER_ENV_FILE="/opt/get-iplayer/get-iplayer.env"
GETIPLAYER_VAR_DIR="/opt/get-iplayer/var/get-iplayer"
GETIPLAYER_APP_DIR="/opt/get-iplayer/app"
GETIPLAYER_VERSION_FILE="/opt/get-iplayer/version"
GETIPLAYER_DEFAULT_HOST="127.0.0.1"
GETIPLAYER_DEFAULT_PORT="18051"
GETIPLAYER_REPO="get-iplayer/get_iplayer"

get_iplayer_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GETIPLAYER_ENV_FILE" 2>/dev/null | tail -n 1
}

get_iplayer_env_host() {
  local host=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    host="$(get_iplayer_env_value GETIPLAYER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GETIPLAYER_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

get_iplayer_env_port() {
  local port=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    port="$(get_iplayer_env_value GETIPLAYER_PORT)"
  fi
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    port="$GETIPLAYER_DEFAULT_PORT"
  else
    port=$((10#$port))
    if ((port < 1 || port > 65535)); then
      port="$GETIPLAYER_DEFAULT_PORT"
    fi
  fi
  printf '%s\n' "$port"
}

get_iplayer_probe_url() {
  local host port probe_host
  host="$(get_iplayer_env_host)"
  port="$(get_iplayer_env_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_host="127.0.0.1"
    ;;
  *)
    probe_host="$host"
    ;;
  esac
  case "$probe_host" in
  127.0.0.1)
    printf 'http://127.0.0.1:%s/\n' "$port"
    ;;
  *)
    printf '%s:%s/\n' "$probe_host" "$port"
    ;;
  esac
}

get_iplayer_wait_for_health() {
  local deadline probe_url code
  probe_url="$(get_iplayer_probe_url)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

get_iplayer_rollback_and_probe() {
  local backup_dir="${GETIPLAYER_APP_DIR}.bak"
  rm -rf "${GETIPLAYER_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$GETIPLAYER_APP_DIR"
    mv "$backup_dir" "$GETIPLAYER_APP_DIR" || true
  fi
  systemctl restart get-iplayer || true
  if get_iplayer_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the Web PVR Manager probe; check journalctl -u get-iplayer"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/get-iplayer-web || ! -f "$GETIPLAYER_APP_DIR/get_iplayer" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$GETIPLAYER_ENV_FILE" ]]; then
    msg_error "Get_iPlayer env file ${GETIPLAYER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local release_json release_tag version tarball_url current_version
  msg_info "Checking latest ${APP} release on GitHub"
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${GETIPLAYER_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  version="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
  if [[ -z "$version" || -z "$tarball_url" ]]; then
    msg_error "Failed to resolve latest ${APP} release metadata from GitHub."
    exit 1
  fi
  current_version=""
  [[ -s "$GETIPLAYER_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$GETIPLAYER_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir stage_dir archive
  work_dir="$(mktemp -d)"
  archive="${work_dir}/get-iplayer.tar.gz"
  stage_dir="${GETIPLAYER_APP_DIR}.stage"
  rm -rf "$stage_dir"

  msg_info "Downloading and staging ${APP} ${version}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
    rm -rf "$work_dir"
    msg_error "Failed to download ${APP} ${version} archive."
    exit 1
  fi
  mkdir -p "$stage_dir"
  if ! tar -xzf "$archive" -C "$stage_dir" --strip-components=1; then
    rm -rf "$work_dir" "$stage_dir"
    msg_error "Failed to extract ${APP} ${version} archive."
    exit 1
  fi
  rm -rf "$work_dir"
  if [[ ! -f "${stage_dir}/get_iplayer" || ! -f "${stage_dir}/get_iplayer.cgi" ]]; then
    rm -rf "$stage_dir"
    msg_error "Extracted ${APP} ${version} archive is missing get_iplayer or get_iplayer.cgi."
    exit 1
  fi
  chmod 755 "${stage_dir}/get_iplayer" "${stage_dir}/get_iplayer.cgi"
  chmod -R a+rX "$stage_dir"
  if ! perl "${stage_dir}/get_iplayer" -V >/dev/null 2>&1; then
    rm -rf "$stage_dir"
    msg_error "Staged ${APP} ${version} failed Perl syntax/version check."
    exit 1
  fi
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP} and swapping application tree"
  systemctl stop get-iplayer || true
  rm -rf "${GETIPLAYER_APP_DIR}.bak"
  mv "$GETIPLAYER_APP_DIR" "${GETIPLAYER_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    get_iplayer_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$GETIPLAYER_APP_DIR" || {
    get_iplayer_rollback_and_probe
    exit 1
  }
  msg_ok "Swapped ${APP} application tree"

  msg_info "Restarting Service"
  if ! systemctl restart get-iplayer; then
    msg_error "Failed to restart ${APP} on version ${version}; rolling back"
    get_iplayer_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if get_iplayer_wait_for_health; then
    printf '%s\n' "$version" >"$GETIPLAYER_VERSION_FILE"
    rm -rf "${GETIPLAYER_APP_DIR}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the Web PVR Manager probe on ${version}; rolling back"
  get_iplayer_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Get_iPlayer Web PVR Manager (plain HTTP, NO authentication; upstream warns this is insecure to expose directly):%s\n%s%shttp://127.0.0.1:18051/%s\n%s%s Env file: /opt/get-iplayer/get-iplayer.env (mode 0600). Service profile/history/PVR searches: /opt/get-iplayer/var/get-iplayer/.get_iplayer; recordings directory: /opt/get-iplayer/var/get-iplayer/recordings.%s\n%s%s CLI with the service profile: HOME=/opt/get-iplayer/var/get-iplayer get-iplayer --pvr (runs the saved queue once; schedule with cron/systemd timer if needed).%s\n%s%s The Web PVR Manager binds loopback 127.0.0.1:18051 by default. Never expose port 18051 directly; front it with your own authenticated TLS reverse proxy first and set GETIPLAYER_BASE_URL if needed.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${BGN}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
