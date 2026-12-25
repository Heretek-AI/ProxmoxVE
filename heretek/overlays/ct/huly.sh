#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hcengineering/huly-selfhost

APP="Huly"
var_tags="${var_tags:-project-management;chat;collaboration;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

export var_huly_host="${var_huly_host:-}"
export var_huly_port="${var_huly_port:-}"
export var_huly_host_address="${var_huly_host_address:-}"

header_info "$APP"
variables
NSAPP="huly"
var_install="${NSAPP}-install"
color
catch_errors

HULY_STATE_DIR="/opt/huly"
HULY_RELEASES_DIR="${HULY_STATE_DIR}/releases"
HULY_CURRENT_LINK="${HULY_STATE_DIR}/current"
HULY_ENV_FILE="${HULY_STATE_DIR}/huly.env"
HULY_VERSION_FILE="${HULY_STATE_DIR}/.installed_version"
HULY_DEFAULT_PORT="18119"

huly_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HULY_ENV_FILE" 2>/dev/null | tail -n 1
}

huly_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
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
        return 1
      fi
    done
    return 0
  fi
  return 1
}

huly_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

huly_config_host() {
  local host=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    host="$(huly_env_value HTTP_BIND)"
  fi
  if ! huly_host_valid "$host"; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

huly_config_port() {
  local port=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    port="$(huly_env_value HTTP_PORT)"
  fi
  if ! huly_port_valid HTTP_PORT "$port" 2>/dev/null; then
    port="$HULY_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

huly_probe_host() {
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

huly_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' \
    --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' \
    "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2[0-9][0-9] | 3[0-9][0-9])
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

huly_wait_for_health() {
  local host port probe_host deadline probe_url
  local probe_scheme="http"
  host="$(huly_config_host)"
  port="$(huly_config_port)"
  probe_host="$(huly_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if huly_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

huly_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$HULY_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart huly; then
    msg_error "Huly rollback failed to restart the previous release"
    return 1
  fi
  if ! huly_wait_for_health; then
    msg_error "Huly rollback restarted but failed the HTTP health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$HULY_STATE_DIR" || ! -e "$HULY_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${HULY_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${HULY_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$HULY_ENV_FILE" ]]; then
    msg_error "Existing ${HULY_ENV_FILE} not found; refusing to update without preserved secrets."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "Docker Compose v2 is required to update ${APP}."
    exit 1
  fi

  local image_tag="" target_version="" installed_version=""
  local rel_json="" previous_target="" release_dir="" build_tmp=""
  if [[ -s "$HULY_VERSION_FILE" ]]; then
    installed_version="$(cat "$HULY_VERSION_FILE")"
  fi

  msg_info "Checking upstream Huly release"
  if [[ -n "${HULY_VERSION:-}" && "${HULY_VERSION}" != "latest" ]]; then
    image_tag="v${HULY_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/hcengineering/huly-selfhost/tags?per_page=1")" || {
      msg_error "Failed to query upstream Huly tags"
      exit 1
    }
    image_tag="$(printf '%s\n' "$rel_json" | jq -r '.[0].name // empty')"
  fi
  target_version="${image_tag#v}"
  if [[ -z "$image_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${image_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${HULY_CURRENT_LINK}/share/huly/compose.yml" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  msg_info "Downloading and staging ${APP} (${image_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/hcengineering/huly-selfhost/archive/refs/tags/${image_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} release archive (${image_tag})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if [[ ! -f "${build_tmp}/src/compose.yml" ]] || [[ ! -f "${build_tmp}/src/.huly.nginx" ]]; then
    rm -rf "$build_tmp"
    msg_error "Release archive missing compose.yml or .huly.nginx; live service was not touched"
    exit 1
  fi

  if ! HULY_VERSION="$image_tag" docker compose --env-file "$HULY_ENV_FILE" -f "${build_tmp}/src/compose.yml" pull; then
    rm -rf "$build_tmp"
    msg_error "Failed to pull container images for ${image_tag}; live service was not touched"
    exit 1
  fi

  release_dir="${HULY_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/share/huly"
  cp -f "${build_tmp}/src/compose.yml" "${build_tmp}/src/.huly.nginx" "${release_dir}.staging/share/huly/"
  for opt_file in .template.huly.conf example-huly.conf setup.sh nginx.sh README.md MIGRATION.md LICENSE; do
    if [[ -f "${build_tmp}/src/${opt_file}" ]]; then
      cp -f "${build_tmp}/src/${opt_file}" "${release_dir}.staging/share/huly/"
    fi
  done
  printf '%s\n' "$image_tag" >"${release_dir}.staging/.image_tag"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$HULY_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$HULY_CURRENT_LINK"
  msg_ok "Staged ${APP} (${image_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart huly; then
    msg_error "Service restart failed on updated release; rolling back"
    huly_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if huly_wait_for_health; then
    printf '%s\n' "$target_version" >"$HULY_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$HULY_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the HTTP health probe on the updated release; rolling back"
  huly_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access Huly (plain HTTP on the container loopback/configured address):%s\n%s%s Service env and secrets: /opt/huly/huly.env (mode 0600, preserved across updates; operator copy at /root/huly-credentials.txt).%s\n%s%s Loopback bind 127.0.0.1:18119 by default; put a TLS reverse proxy in front and set HOST_ADDRESS and SECURE=true for public access.%s\n%s%s Updates via /usr/bin/update stage upstream release files and pull images before restarting huly, gate on the bounded HTTP probe, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
