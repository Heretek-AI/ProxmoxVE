#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cheeaun/phanpy

APP="Phanpy"
var_tags="${var_tags:-social;fediverse;mastodon}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_phanpy_host="${var_phanpy_host:-}"
export var_phanpy_port="${var_phanpy_port:-}"

header_info "$APP"
variables
NSAPP="phanpy"
var_install="${NSAPP}-install"
color
catch_errors

readonly PHANPY_DEFAULT_HOST="127.0.0.1"
readonly PHANPY_DEFAULT_PORT="18032"
PHANPY_BASE_DIR="/opt/phanpy"
PHANPY_RELEASES_DIR="${PHANPY_BASE_DIR}/releases"
PHANPY_CURRENT_LINK="${PHANPY_BASE_DIR}/current"
PHANPY_ENV_FILE="${PHANPY_BASE_DIR}/phanpy.env"
PHANPY_VERSION_FILE="${PHANPY_BASE_DIR}/.installed_version"

phanpy_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PHANPY_ENV_FILE" 2>/dev/null | tail -n 1
}

phanpy_config_host() {
  local host=""
  if [[ -s "$PHANPY_ENV_FILE" ]]; then
    host="$(phanpy_env_value PHANPY_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$PHANPY_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

phanpy_config_port() {
  local port=""
  if [[ -s "$PHANPY_ENV_FILE" ]]; then
    port="$(phanpy_env_value PHANPY_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$PHANPY_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PHANPY_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

phanpy_probe_host() {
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

phanpy_wait_for_site() {
  local probe_host port deadline code probe_url
  local probe_scheme="${PHANPY_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PHANPY_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_host="$(phanpy_probe_host "$(phanpy_config_host)")"
  port="$(phanpy_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      ;;
    esac
    sleep 3
  done
  return 1
}

phanpy_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$PHANPY_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart phanpy; then
    msg_error "Phanpy rollback failed to restart the previous release"
    return 1
  fi
  if ! phanpy_wait_for_site; then
    msg_error "Phanpy rollback restarted but failed the HTTP health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$PHANPY_BASE_DIR" || ! -e "$PHANPY_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${PHANPY_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${PHANPY_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$PHANPY_ENV_FILE" ]]; then
    msg_error "Required ${PHANPY_ENV_FILE} is missing or empty; refusing to update."
    exit 1
  fi

  local target_version="" installed_version="" rel_json="" pub_at=""
  local commit_hash="" commit_time="" previous_target="" release_dir="" build_tmp=""
  if [[ -s "$PHANPY_VERSION_FILE" ]]; then
    installed_version="$(cat "$PHANPY_VERSION_FILE")"
  fi

  msg_info "Checking upstream Phanpy release"
  if [[ -n "${PHANPY_VERSION:-}" && "${PHANPY_VERSION}" != "latest" ]]; then
    target_version="${PHANPY_VERSION}"
    commit_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/cheeaun/phanpy/releases/latest")" || {
      msg_error "Failed to query upstream Phanpy release"
      exit 1
    }
    target_version="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
    pub_at="$(printf '%s\n' "$rel_json" | jq -r '.published_at // empty')"
    commit_time="${pub_at:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  fi
  if [[ ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target version: ${target_version}"
    exit 1
  fi
  commit_hash="${target_version##*.}"

  if [[ "$installed_version" == "$target_version" && -f "${PHANPY_CURRENT_LINK}/site/index.html" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${target_version})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/cheeaun/phanpy/archive/refs/tags/${target_version}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} release archive (${target_version})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    unset PHANPY_WEBSITE PHANPY_DEFAULT_INSTANCE PHANPY_DEFAULT_INSTANCE_REGISTRATION_URL \
      PHANPY_PRIVACY_POLICY_URL PHANPY_DEFAULT_LANG PHANPY_REFERRER_POLICY \
      PHANPY_LINGVA_INSTANCES PHANPY_TRANSLANG_INSTANCES PHANPY_IMG_ALT_API_URL \
      PHANPY_GIPHY_API_KEY PHANPY_DISALLOW_ROBOTS PHANPY_APP_ERROR_LOGGING PHANPY_DEV
    export PHANPY_CLIENT_NAME="Phanpy"
    export PHANPY_COMMIT_HASH="$commit_hash"
    export PHANPY_COMMIT_TIME="$commit_time"
    export CI=true
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    cd "${build_tmp}/src"
    $STD npm ci --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
    $STD npm run build
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${target_version}); live service was not touched"
    exit 1
  fi

  if [[ ! -f "${build_tmp}/src/dist/index.html" ]] || [[ ! -f "${build_tmp}/src/dist/compose/index.html" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build output missing dist files; live service was not touched"
    exit 1
  fi

  release_dir="${PHANPY_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/site"
  cp -a "${build_tmp}/src/dist/." "${release_dir}.staging/site/"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$PHANPY_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$PHANPY_CURRENT_LINK"
  msg_ok "Staged ${APP} (${target_version})"

  msg_info "Restarting Service"
  if ! systemctl restart phanpy; then
    msg_error "Service restart failed on updated release; rolling back"
    phanpy_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if phanpy_wait_for_site; then
    printf '%s\n' "$target_version" >"$PHANPY_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$PHANPY_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the HTTP probe on the updated release; rolling back"
  phanpy_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL (plain HTTP):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:$(phanpy_config_port)${CL}"
