#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/metabrainz/musicbrainz-server

APP="MusicBrainz Server"
var_tags="${var_tags:-music;metadata;api;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-80}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

export var_musicbrainz_server_host="${var_musicbrainz_server_host:-}"
export var_musicbrainz_server_port="${var_musicbrainz_server_port:-}"
export var_musicbrainz_server_public_host="${var_musicbrainz_server_public_host:-}"

header_info "$APP"
variables
NSAPP="musicbrainz-server"
var_install="${NSAPP}-install"
color
catch_errors

MUSICBRAINZ_SERVER_BASE_DIR="/opt/musicbrainz-server"
MUSICBRAINZ_SERVER_RELEASES_DIR="${MUSICBRAINZ_SERVER_BASE_DIR}/releases"
MUSICBRAINZ_SERVER_CURRENT_LINK="${MUSICBRAINZ_SERVER_BASE_DIR}/current"
MUSICBRAINZ_SERVER_VAR_DIR="${MUSICBRAINZ_SERVER_BASE_DIR}/var"
MUSICBRAINZ_SERVER_ENV_FILE="${MUSICBRAINZ_SERVER_BASE_DIR}/musicbrainz-server.env"
MUSICBRAINZ_SERVER_VERSION_FILE="${MUSICBRAINZ_SERVER_BASE_DIR}/.installed_version"

musicbrainz_server_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MUSICBRAINZ_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

musicbrainz_server_config_host() {
  local host="" o1 o2 o3 o4 octet
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    host="$(musicbrainz_server_env_value MUSICBRAINZ_BIND_HOST)"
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
        printf '%s\n' "127.0.0.1"
        return 0
      fi
    done
    printf '%s\n' "$host"
    return 0
  fi
  printf '%s\n' "127.0.0.1"
}

musicbrainz_server_config_port() {
  local port=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    port="$(musicbrainz_server_env_value MUSICBRAINZ_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18125" ;;
  *) ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18125"
  fi
  printf '%s\n' "$((10#$port))"
}

musicbrainz_server_probe_host() {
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

musicbrainz_server_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 10 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *MusicBrainz* ]]
}

musicbrainz_server_wait_for_health() {
  local bind port host deadline probe_url scheme
  bind="$(musicbrainz_server_config_host)"
  port="$(musicbrainz_server_config_port)"
  host="$(musicbrainz_server_probe_host "$bind")"
  scheme="http"
  if [[ "$host" == "127.0.0.1" ]]; then
    probe_url="${scheme}://127.0.0.1:${port}/"
  else
    probe_url="${host}:${port}/"
  fi
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    if musicbrainz_server_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Reclaim Docker build cache and dangling images left by earlier builds.
# This never removes live images, running or stopped containers, or named
# volumes (the sample database and Solr index live in named volumes).
musicbrainz_server_reclaim_disk() {
  if ! command -v docker >/dev/null 2>&1; then
    return 0
  fi
  docker builder prune -af >/dev/null 2>&1 || true
  docker image prune -f >/dev/null 2>&1 || true
}

musicbrainz_server_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$MUSICBRAINZ_SERVER_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart musicbrainz-server; then
    msg_error "MusicBrainz Server rollback failed to restart the previous release"
    return 1
  fi
  if ! musicbrainz_server_wait_for_health; then
    msg_error "MusicBrainz Server rollback restarted but failed the root page probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_resources
  if [[ ! -d "$MUSICBRAINZ_SERVER_BASE_DIR" || ! -e "$MUSICBRAINZ_SERVER_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${MUSICBRAINZ_SERVER_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${MUSICBRAINZ_SERVER_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    msg_error "Existing ${MUSICBRAINZ_SERVER_ENV_FILE} not found; refusing to update without preserved secrets."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "Docker Compose v2 is required to update ${APP}."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp="" stack_dir=""
  if [[ -s "$MUSICBRAINZ_SERVER_VERSION_FILE" ]]; then
    installed_version="$(cat "$MUSICBRAINZ_SERVER_VERSION_FILE")"
  fi

  msg_info "Checking upstream MusicBrainz Docker release"
  if [[ -n "${MUSICBRAINZ_SERVER_VERSION:-}" && "${MUSICBRAINZ_SERVER_VERSION}" != "latest" ]]; then
    local raw="${MUSICBRAINZ_SERVER_VERSION#v-}"
    release_tag="v-${raw#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/metabrainz/musicbrainz-docker/releases/latest")" || {
      msg_error "Failed to query upstream metabrainz/musicbrainz-docker release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v-}"
  target_version="${target_version#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${MUSICBRAINZ_SERVER_CURRENT_LINK}/share/musicbrainz-server/docker-stack/docker-compose.yml" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  musicbrainz_server_reclaim_disk
  check_container_storage

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/metabrainz/musicbrainz-docker/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive (${release_tag})"
    exit 1
  }
  release_dir="${MUSICBRAINZ_SERVER_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  stack_dir="${release_dir}.staging/share/musicbrainz-server/docker-stack"
  mkdir -p "$stack_dir"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "$stack_dir"
  rm -rf "$build_tmp"

  if [[ ! -f "${stack_dir}/docker-compose.yml" ]]; then
    rm -rf "${release_dir}.staging"
    msg_error "Archive missing docker-compose.yml; live service was not touched"
    exit 1
  fi

  cat <<'YAML' >"${stack_dir}/docker-compose.override.yml"
services:
  db:
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-musicbrainz}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in musicbrainz-server.env}
  musicbrainz:
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-musicbrainz}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in musicbrainz-server.env}
  indexer:
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-musicbrainz}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in musicbrainz-server.env}
YAML
  printf '%s\n' "$release_tag" >"${release_dir}.staging/.release_tag"

  if ! MUSICBRAINZ_SERVER_STACK="$stack_dir" MUSICBRAINZ_SERVER_VAR="$MUSICBRAINZ_SERVER_VAR_DIR" \
    MUSICBRAINZ_SERVER_ENV_FILE="$MUSICBRAINZ_SERVER_ENV_FILE" /usr/local/bin/musicbrainz-server bootstrap; then
    rm -rf "${release_dir}.staging"
    musicbrainz_server_reclaim_disk
    msg_error "Building images for ${release_tag} failed; live service was not touched"
    exit 1
  fi
  # The rebuild duplicated layer cache while the live stack kept running;
  # reclaim it now so the old and new image sets can coexist on disk.
  musicbrainz_server_reclaim_disk

  previous_target="$(readlink -f "$MUSICBRAINZ_SERVER_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$MUSICBRAINZ_SERVER_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart musicbrainz-server; then
    msg_error "Service restart failed on updated release; rolling back"
    musicbrainz_server_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if musicbrainz_server_wait_for_health; then
    printf '%s\n' "$target_version" >"$MUSICBRAINZ_SERVER_VERSION_FILE"
    musicbrainz_server_reclaim_disk
    docker image prune -f >/dev/null 2>&1 || true
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$MUSICBRAINZ_SERVER_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the root page probe on the updated release; rolling back"
  musicbrainz_server_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access MusicBrainz Server (plain HTTP on the container loopback/configured address):%s\n%s%s Service env and database password: /opt/musicbrainz-server/musicbrainz-server.env (mode 0600, preserved across updates; operator copy at /root/musicbrainz-server-credentials.txt).%s\n%s%s Standalone sample mode is active by default (127.0.0.1:18125); put a TLS reverse proxy in front and update MUSICBRAINZ_PUBLIC_HOST before public use.%s\n%s%s Updates via /usr/bin/update build the latest metabrainz/musicbrainz-docker release before restarting the stack, gate on the bounded root page probe, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
