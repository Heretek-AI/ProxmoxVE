#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/VERT-sh/VERT

APP="Vert"
var_tags="${var_tags:-converter;files;media;productivity}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_vert_host="${var_vert_host:-}"
export var_vert_port="${var_vert_port:-}"

header_info "$APP"
variables
NSAPP="vert"
var_install="${NSAPP}-install"
color
catch_errors

readonly VERT_ENV_FILE="/opt/vert/vert.env"
readonly VERT_DEFAULT_HOST="127.0.0.1"
readonly VERT_DEFAULT_PORT="18127"
readonly VERT_BASE_DIR="/opt/vert"
readonly VERT_RELEASES_DIR="${VERT_BASE_DIR}/releases"
readonly VERT_CURRENT_LINK="${VERT_BASE_DIR}/current"
readonly VERT_VERSION_FILE="${VERT_BASE_DIR}/.installed_version"

vert_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$VERT_ENV_FILE" 2>/dev/null | tail -n 1
}

vert_config_host() {
  local host=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    host="$(vert_env_value VERT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$VERT_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

vert_config_port() {
  local port=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    port="$(vert_env_value VERT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$VERT_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$VERT_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

vert_probe_host() {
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

vert_wait_for_site() {
  local probe_host port deadline code probe_url
  local probe_scheme="http"
  probe_host="$(vert_probe_host "$(vert_config_host)")"
  port="$(vert_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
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

vert_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$VERT_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart vert; then
    msg_error "Vert rollback failed to restart the previous release"
    return 1
  fi
  if ! vert_wait_for_site; then
    msg_error "Vert rollback restarted but failed the HTTP health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$VERT_BASE_DIR" || ! -e "$VERT_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${VERT_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${VERT_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$VERT_ENV_FILE" ]]; then
    msg_error "Required ${VERT_ENV_FILE} is missing or empty; refusing to update."
    exit 1
  fi

  local ref="${VERT_REF:-main}" target_version="" installed_version=""
  local commit_json="" previous_target="" release_dir="" build_tmp=""
  if [[ -s "$VERT_VERSION_FILE" ]]; then
    installed_version="$(cat "$VERT_VERSION_FILE")"
  fi

  msg_info "Checking upstream Vert commit (${ref})"
  if [[ -n "${VERT_VERSION:-}" && "${VERT_VERSION}" != "latest" ]]; then
    target_version="${VERT_VERSION}"
  else
    commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/VERT-sh/VERT/commits/${ref}")" || {
      msg_error "Failed to query upstream Vert commit on ${ref}"
      exit 1
    }
    target_version="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  fi
  if [[ ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target version: ${target_version}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${VERT_CURRENT_LINK}/site/index.html" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v bun >/dev/null 2>&1; then
    export BUN_INSTALL="/root/.bun"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash
    ln -sf /root/.bun/bin/bun /usr/local/bin/bun
  fi

  msg_info "Downloading and building ${APP} (${target_version})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/VERT-sh/VERT/archive/${target_version}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} source archive (${target_version})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    export CI=true
    export PUB_ENV=production
    export PUB_HOSTNAME=localhost
    export PUB_PLAUSIBLE_URL=""
    export PUB_VERTD_URL="https://vertd.vert.sh"
    export PUB_DISABLE_ALL_EXTERNAL_REQUESTS=false
    export PUB_DISABLE_FAILURE_BLOCKS=true
    export PUB_DONATION_URL=""
    export PUB_STRIPE_KEY=""
    export SOURCE_COMMIT="${target_version:0:7}"
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    cd "${build_tmp}/src"
    $STD bun install --frozen-lockfile
    $STD bun run build
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${target_version}); live service was not touched"
    exit 1
  fi

  if [[ ! -f "${build_tmp}/src/build/index.html" ]] || [[ ! -f "${build_tmp}/src/build/sw.js" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build output missing build/index.html or build/sw.js; live service was not touched"
    exit 1
  fi

  release_dir="${VERT_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/site"
  cp -a "${build_tmp}/src/build/." "${release_dir}.staging/site/"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$VERT_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$VERT_CURRENT_LINK"
  msg_ok "Staged ${APP} (${target_version})"

  msg_info "Restarting Service"
  if ! systemctl restart vert; then
    msg_error "Service restart failed on updated release; rolling back"
    vert_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if vert_wait_for_site; then
    printf '%s\n' "$target_version" >"$VERT_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$VERT_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the HTTP probe on the updated release; rolling back"
  vert_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL (plain HTTP):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:$(vert_config_port)${CL}"
