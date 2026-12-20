#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/m3ue/m3u-editor

APP="M3U Editor"
var_tags="${var_tags:-media;iptv;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

export var_m3u_editor_host="${var_m3u_editor_host:-}"
export var_m3u_editor_port="${var_m3u_editor_port:-}"
export var_m3u_editor_mode="${var_m3u_editor_mode:-}"

header_info "$APP"
variables
NSAPP="m3u-editor"
var_install="${NSAPP}-install"
color
catch_errors

M3U_EDITOR_BASE_DIR="/opt/m3u-editor"
M3U_EDITOR_RELEASES_DIR="${M3U_EDITOR_BASE_DIR}/releases"
M3U_EDITOR_CURRENT_LINK="${M3U_EDITOR_BASE_DIR}/current"
M3U_EDITOR_STATE_DIR="${M3U_EDITOR_BASE_DIR}/var/m3u-editor"
M3U_EDITOR_ENV_FILE="${M3U_EDITOR_BASE_DIR}/m3u-editor.env"
M3U_EDITOR_VERSION_FILE="${M3U_EDITOR_BASE_DIR}/.installed_version"
M3U_EDITOR_DEFAULT_PORT="18154"
M3U_EDITOR_DEFAULT_HOST="127.0.0.1"

m3u_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$M3U_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

m3u_editor_env_host() {
  local host="" o1 o2 o3 o4 octet
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    host="$(m3u_editor_env_value M3U_EDITOR_BIND_HOST)"
  fi
  case "$host" in
  0.0.0.0 | localhost)
    printf '%s\n' "$host"
    return 0
    ;;
  *)
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        printf '%s\n' "$M3U_EDITOR_DEFAULT_HOST"
        return 0
      fi
    done
    printf '%s\n' "$host"
    return 0
  fi
  printf '%s\n' "$M3U_EDITOR_DEFAULT_HOST"
}

m3u_editor_env_port() {
  local port="" digits=""
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    port="$(m3u_editor_env_value APP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="" ;;
  *) ;;
  esac
  digits="${port#"${port%%[!0]*}"}"
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    printf '%s\n' "$M3U_EDITOR_DEFAULT_PORT"
    return 0
  fi
  printf '%s\n' "$digits"
}

m3u_editor_probe_host() {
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

m3u_editor_wait_for_health() {
  local host port probe_host deadline code probe_url probe_scheme
  host="$(m3u_editor_env_host)"
  port="$(m3u_editor_env_port)"
  probe_host="$(m3u_editor_probe_host "$host")"
  probe_scheme="${M3U_EDITOR_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid M3U_EDITOR_PROBE_SCHEME: ${probe_scheme}"
    return 1
    ;;
  esac
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="${probe_scheme}://127.0.0.1:${port}/up"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/up"
  fi
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

m3u_editor_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$M3U_EDITOR_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart m3u-editor; then
    msg_error "M3U Editor rollback failed to restart the previous release"
    return 1
  fi
  if ! m3u_editor_wait_for_health; then
    msg_error "M3U Editor rollback restarted but failed the /up probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$M3U_EDITOR_BASE_DIR" || ! -e "$M3U_EDITOR_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "$M3U_EDITOR_CURRENT_LINK" 2>/dev/null || true)"
  if [[ "$current_target" != "${M3U_EDITOR_RELEASES_DIR}/"* || ! -f "${M3U_EDITOR_CURRENT_LINK}/compose/proxy.yml" ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$M3U_EDITOR_ENV_FILE" ]]; then
    msg_error "Existing ${M3U_EDITOR_ENV_FILE} not found; refusing to update without preserved secrets."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "Docker Compose v2 is required to update ${APP}."
    exit 1
  fi

  local editor_tag="" proxy_tag="" installed_version="" rel_json="" proxy_json=""
  local previous_target="" release_dir="" mode="proxy" compose_file="" installed_proxy=""
  if [[ -s "$M3U_EDITOR_VERSION_FILE" ]]; then
    installed_version="$(cat "$M3U_EDITOR_VERSION_FILE")"
  fi

  msg_info "Checking upstream M3U Editor release"
  if [[ -n "${M3U_EDITOR_VERSION:-}" && "${M3U_EDITOR_VERSION}" != "latest" ]]; then
    editor_tag="${M3U_EDITOR_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/m3ue/m3u-editor/releases/latest")" || {
      msg_error "Failed to query upstream m3ue/m3u-editor release"
      exit 1
    }
    editor_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
    editor_tag="${editor_tag#v}"
  fi
  if [[ -n "${M3U_PROXY_VERSION:-}" && "${M3U_PROXY_VERSION}" != "latest" ]]; then
    proxy_tag="${M3U_PROXY_VERSION#v}"
  else
    proxy_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/m3ue/m3u-proxy/releases/latest" 2>/dev/null || true)"
    proxy_tag="$(printf '%s\n' "$proxy_json" | jq -r '.tag_name // empty')"
    proxy_tag="${proxy_tag#v}"
    proxy_tag="${proxy_tag:-0.5.3}"
  fi
  if [[ ! "$editor_tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$editor_tag" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${editor_tag}"
    exit 1
  fi
  if [[ ! "$proxy_tag" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$proxy_tag" == *".."* ]]; then
    msg_error "Invalid resolved proxy release: ${proxy_tag}"
    exit 1
  fi

  if [[ -f "${M3U_EDITOR_CURRENT_LINK}/.proxy_version" ]]; then
    installed_proxy="$(cat "${M3U_EDITOR_CURRENT_LINK}/.proxy_version")"
  elif [[ -f "${M3U_EDITOR_CURRENT_LINK}/compose/proxy.yml" ]]; then
    installed_proxy="$(sed -n 's/.*sparkison\/m3u-proxy:\([^[:space:]"'"'"']*\).*/\1/p' "${M3U_EDITOR_CURRENT_LINK}/compose/proxy.yml" | head -n 1)"
  fi
  if [[ "$installed_version" == "$editor_tag" && "$installed_proxy" == "$proxy_tag" && -f "${M3U_EDITOR_CURRENT_LINK}/compose/proxy.yml" ]]; then
    msg_ok "${APP} is already up to date (${installed_version}, proxy ${proxy_tag})"
    exit 0
  fi
  if [[ "$installed_version" == "$editor_tag" && -f "${M3U_EDITOR_CURRENT_LINK}/compose/proxy.yml" ]]; then
    msg_info "Refreshing M3U Proxy version (${installed_proxy:-unknown} -> ${proxy_tag})"
  fi

  msg_info "Staging compose definitions and pulling images (${editor_tag})"
  release_dir="${M3U_EDITOR_RELEASES_DIR}/${editor_tag}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/compose" "${release_dir}.staging/share/m3u-editor"
  sed "s/sparkison\/m3u-editor:[^ ]*/sparkison\/m3u-editor:${editor_tag}/g; s/sparkison\/m3u-proxy:[^ ]*/sparkison\/m3u-proxy:${proxy_tag}/g" \
    "${M3U_EDITOR_CURRENT_LINK}/compose/proxy.yml" >"${release_dir}.staging/compose/proxy.yml"
  sed "s/sparkison\/m3u-editor:[^ ]*/sparkison\/m3u-editor:${editor_tag}/g" \
    "${M3U_EDITOR_CURRENT_LINK}/compose/aio.yml" >"${release_dir}.staging/compose/aio.yml"
  cp -f "${M3U_EDITOR_CURRENT_LINK}/share/m3u-editor/m3u-editor.env.example" "${release_dir}.staging/share/m3u-editor/m3u-editor.env.example"
  printf '%s\n' "$editor_tag" >"${release_dir}.staging/.editor_version"
  printf '%s\n' "$proxy_tag" >"${release_dir}.staging/.proxy_version"

  mode="$(m3u_editor_env_value M3U_EDITOR_MODE)"
  compose_file="${release_dir}.staging/compose/${mode:-proxy}.yml"
  if [[ ! -f "$compose_file" ]]; then
    compose_file="${release_dir}.staging/compose/proxy.yml"
  fi
  if ! docker compose --project-name m3u-editor --project-directory "$M3U_EDITOR_STATE_DIR" \
    --env-file "$M3U_EDITOR_ENV_FILE" -f "$compose_file" pull; then
    rm -rf "${release_dir}.staging"
    msg_error "Pulling images for ${editor_tag} failed; live service was not touched"
    exit 1
  fi

  previous_target="$(readlink -f "$M3U_EDITOR_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$M3U_EDITOR_CURRENT_LINK"
  msg_ok "Staged ${APP} (${editor_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart m3u-editor; then
    msg_error "Service restart failed on updated release; rolling back"
    m3u_editor_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if m3u_editor_wait_for_health; then
    printf '%s\n' "$editor_tag" >"$M3U_EDITOR_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$M3U_EDITOR_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /up probe on the updated release; rolling back"
  m3u_editor_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access M3U Editor (plain HTTP on the container loopback/configured address):%s\n%s%s Default login: admin / admin -- change immediately after signing in.%s\n%s%s Service env and secrets: /opt/m3u-editor/m3u-editor.env (mode 0600, preserved across updates).%s\n%s%s Loopback bind 127.0.0.1:18154 by default; front with a TLS reverse proxy and set APP_URL to your HTTPS origin before LAN/public exposure.%s\n%s%s Updates via /usr/bin/update stage the latest m3ue/m3u-editor release and pull images before restarting, gate on /up, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
