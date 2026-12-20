#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bluesky-social/pds

APP="Bluesky PDS"
var_tags="${var_tags:-social;atproto;fediverse}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_bluesky_pds_hostname="${var_bluesky_pds_hostname:-}"

header_info "$APP"
variables
NSAPP="bluesky-pds"
var_install="${NSAPP}-install"
color
catch_errors

BLUESKY_PDS_BASE_DIR="/opt/bluesky-pds"
BLUESKY_PDS_RELEASES_DIR="${BLUESKY_PDS_BASE_DIR}/releases"
BLUESKY_PDS_CURRENT_LINK="${BLUESKY_PDS_BASE_DIR}/current"
BLUESKY_PDS_ENV_FILE="${BLUESKY_PDS_BASE_DIR}/bluesky-pds.env"
BLUESKY_PDS_VERSION_FILE="${BLUESKY_PDS_BASE_DIR}/.installed_version"

bluesky_pds_health_port() {
  local port=""
  if [[ -s "$BLUESKY_PDS_ENV_FILE" ]]; then
    port="$(sed -n 's/^PDS_PORT=//p' "$BLUESKY_PDS_ENV_FILE" | tail -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18017" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18017"
  fi
  printf '%s\n' "$port"
}

bluesky_pds_wait_for_health() {
  local port deadline code
  port="$(bluesky_pds_health_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/xrpc/_health" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

bluesky_pds_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$BLUESKY_PDS_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart bluesky-pds; then
    msg_error "Bluesky PDS rollback failed to restart the previous release"
    return 1
  fi
  if ! bluesky_pds_wait_for_health; then
    msg_error "Bluesky PDS rollback restarted but failed the /xrpc/_health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$BLUESKY_PDS_BASE_DIR" || ! -e "$BLUESKY_PDS_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${BLUESKY_PDS_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${BLUESKY_PDS_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$BLUESKY_PDS_ENV_FILE" ]]; then
    msg_error "Required ${BLUESKY_PDS_ENV_FILE} missing; refusing to update."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp=""
  if [[ -s "$BLUESKY_PDS_VERSION_FILE" ]]; then
    installed_version="$(cat "$BLUESKY_PDS_VERSION_FILE")"
  fi

  msg_info "Checking upstream Bluesky PDS release"
  if [[ -n "${BLUESKY_PDS_VERSION:-}" && "${BLUESKY_PDS_VERSION}" != "latest" ]]; then
    release_tag="v${BLUESKY_PDS_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/bluesky-social/pds/tags?per_page=1")" || {
      msg_error "Failed to query upstream bluesky-social/pds tags"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.[0].name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${BLUESKY_PDS_CURRENT_LINK}/service/index.ts" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1 || ! command -v pnpm >/dev/null 2>&1; then
    NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/bluesky-social/pds/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive (${release_tag})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    cd "${build_tmp}/src/service"
    $STD pnpm install --production --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  if [[ ! -f "${build_tmp}/src/service/index.ts" ]]; then
    rm -rf "$build_tmp"
    msg_error "Release missing service/index.ts; live service was not touched"
    exit 1
  fi

  release_dir="${BLUESKY_PDS_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/service"
  cp -a "${build_tmp}/src/service/." "${release_dir}.staging/service/"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$BLUESKY_PDS_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$BLUESKY_PDS_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart bluesky-pds; then
    msg_error "Service restart failed on updated release; rolling back"
    bluesky_pds_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if bluesky_pds_wait_for_health; then
    printf '%s\n' "$target_version" >"$BLUESKY_PDS_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$BLUESKY_PDS_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /xrpc/_health probe on the updated release; rolling back"
  bluesky_pds_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it via HTTPS reverse proxy (port %s):%s\n%s%s Service env and secrets: /opt/bluesky-pds/bluesky-pds.env (mode 0600, preserved across updates; operator copy at /root/bluesky-pds-credentials.txt).%s\n%s%s Set PDS_HOSTNAME to your public domain and front port %s with your TLS reverse proxy.%s\n%s%s Updates via /usr/bin/update build the latest bluesky-social/pds release before restarting, gate on /xrpc/_health, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$(bluesky_pds_health_port)" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$(bluesky_pds_health_port)" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
