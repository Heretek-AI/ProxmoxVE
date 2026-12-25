#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jellyfin/jellyfin-vue

APP="Jellyfin Vue"
var_tags="${var_tags:-media;streaming;web}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_jellyfin_vue_host="${var_jellyfin_vue_host:-}"
export var_jellyfin_vue_port="${var_jellyfin_vue_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/jellyfin-vue-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="jellyfin-vue"
var_install="${NSAPP}-install"
color
catch_errors

readonly JELLYFIN_VUE_DEFAULT_HOST="127.0.0.1"
readonly JELLYFIN_VUE_DEFAULT_PORT="18114"
JELLYFIN_VUE_BASE_DIR="/opt/jellyfin-vue"
JELLYFIN_VUE_RELEASES_DIR="${JELLYFIN_VUE_BASE_DIR}/releases"
JELLYFIN_VUE_CURRENT_LINK="${JELLYFIN_VUE_BASE_DIR}/current"
JELLYFIN_VUE_ENV_FILE="${JELLYFIN_VUE_BASE_DIR}/jellyfin-vue.env"
JELLYFIN_VUE_CONFIG_FILE="${JELLYFIN_VUE_BASE_DIR}/config.json"
JELLYFIN_VUE_VERSION_FILE="${JELLYFIN_VUE_BASE_DIR}/.installed_version"

jellyfin_vue_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$JELLYFIN_VUE_ENV_FILE" 2>/dev/null | tail -n 1
}

jellyfin_vue_config_host() {
  local host=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    host="$(jellyfin_vue_env_value JELLYFIN_VUE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$JELLYFIN_VUE_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

jellyfin_vue_config_port() {
  local port=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    port="$(jellyfin_vue_env_value JELLYFIN_VUE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$JELLYFIN_VUE_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$JELLYFIN_VUE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

jellyfin_vue_probe_host() {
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

jellyfin_vue_health_once() {
  local probe_url="$1" config_url="$2" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  if [[ "$code" != "200" || "$body" != *"<title>Jellyfin Vue</title>"* ]]; then
    return 1
  fi
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$config_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"routerMode"'* ]]
}

jellyfin_vue_wait_for_health() {
  local probe_host port deadline probe_url config_url
  local probe_scheme="http"
  probe_host="$(jellyfin_vue_probe_host "$(jellyfin_vue_config_host)")"
  port="$(jellyfin_vue_config_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    config_url="http://127.0.0.1:${port}/config.json"
    ;;
  *)
    probe_url="${probe_scheme}://${probe_host}:${port}/"
    config_url="${probe_scheme}://${probe_host}:${port}/config.json"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if jellyfin_vue_health_once "$probe_url" "$config_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

jellyfin_vue_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$JELLYFIN_VUE_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart jellyfin-vue; then
    msg_error "Jellyfin Vue rollback failed to restart the previous release"
    return 1
  fi
  if ! jellyfin_vue_wait_for_health; then
    msg_error "Jellyfin Vue rollback restarted but failed the / and /config.json probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$JELLYFIN_VUE_BASE_DIR" || ! -e "$JELLYFIN_VUE_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${JELLYFIN_VUE_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${JELLYFIN_VUE_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    msg_error "Required ${JELLYFIN_VUE_ENV_FILE} is missing or empty; refusing to update."
    exit 1
  fi
  if [[ ! -s "$JELLYFIN_VUE_CONFIG_FILE" ]]; then
    msg_error "Required ${JELLYFIN_VUE_CONFIG_FILE} is missing or empty; refusing to update."
    exit 1
  fi

  local ref="${JELLYFIN_VUE_REF:-master}" target_version="" installed_version=""
  local commit_json="" previous_target="" release_dir="" build_tmp=""
  if [[ -s "$JELLYFIN_VUE_VERSION_FILE" ]]; then
    installed_version="$(cat "$JELLYFIN_VUE_VERSION_FILE")"
  fi

  msg_info "Checking upstream Jellyfin Vue commit (${ref})"
  if [[ -n "${JELLYFIN_VUE_VERSION:-}" && "${JELLYFIN_VUE_VERSION}" != "latest" ]]; then
    target_version="${JELLYFIN_VUE_VERSION}"
  else
    commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/jellyfin/jellyfin-vue/commits/${ref}")" || {
      msg_error "Failed to query upstream Jellyfin Vue commit on ${ref}"
      exit 1
    }
    target_version="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  fi
  if [[ ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target version: ${target_version}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${JELLYFIN_VUE_CURRENT_LINK}/site/index.html" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1 || ! command -v pnpm >/dev/null 2>&1; then
    NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${target_version})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/jellyfin/jellyfin-vue/archive/${target_version}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} source archive (${target_version})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    export CI=true
    export IS_STABLE=0
    export COMMIT_HASH="$target_version"
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    cd "${build_tmp}/src/packages/frontend"
    $STD pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
    $STD pnpm build
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${target_version}); live service was not touched"
    exit 1
  fi

  if [[ ! -f "${build_tmp}/src/packages/frontend/dist/index.html" ]] || [[ ! -f "${build_tmp}/src/packages/frontend/dist/config.json" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build output missing dist/{index.html,config.json}; live service was not touched"
    exit 1
  fi

  release_dir="${JELLYFIN_VUE_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/site" "${JELLYFIN_VUE_BASE_DIR}/share"
  cp -a "${build_tmp}/src/packages/frontend/dist/." "${release_dir}.staging/site/"
  if ! grep -qi '<base[[:space:]]' "${release_dir}.staging/site/index.html"; then
    local idx_tmp="${build_tmp}/index.html.tmp"
    awk 'BEGIN{done=0} {if(!done && tolower($0) ~ /<head[^>]*>/){sub(/<head[^>]*>/, "&\n    <base href=\"/\">"); done=1} print}' \
      "${release_dir}.staging/site/index.html" >"$idx_tmp"
    mv -f "$idx_tmp" "${release_dir}.staging/site/index.html"
  fi
  cp -f "${build_tmp}/src/packages/frontend/public/config.json" "${JELLYFIN_VUE_BASE_DIR}/share/config.json"
  chmod 0644 "${JELLYFIN_VUE_BASE_DIR}/share/config.json"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$JELLYFIN_VUE_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$JELLYFIN_VUE_CURRENT_LINK"
  msg_ok "Staged ${APP} (${target_version})"

  msg_info "Restarting Service"
  if ! systemctl restart jellyfin-vue; then
    msg_error "Service restart failed on updated release; rolling back"
    jellyfin_vue_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if jellyfin_vue_wait_for_health; then
    printf '%s\n' "$target_version" >"$JELLYFIN_VUE_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$JELLYFIN_VUE_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the / and /config.json probe on the updated release; rolling back"
  jellyfin_vue_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Jellyfin Vue web client (plain HTTP on the container address; nginx has no TLS listener configured):%s\n%s%s Service environment: /opt/jellyfin-vue/jellyfin-vue.env (mode 0600); editable browser config: /opt/jellyfin-vue/config.json (mode 0644, seeded once from upstream sample).%s\n%s%s No server account, database, or server-side state is provisioned and there are no default credentials: open the client in a browser and point it at your own Jellyfin server. Serve the client over HTTPS only with an HTTPS Jellyfin server behind your reverse proxy.%s\n%s%s The installer binds loopback 127.0.0.1:18114 by default. For LAN or public use, set JELLYFIN_VUE_HOST/JELLYFIN_VUE_PORT in /opt/jellyfin-vue/jellyfin-vue.env, put a TLS reverse proxy in front, and restart: systemctl restart jellyfin-vue.%s\n%s%s Updates via /usr/bin/update stage and build the latest master commit before restarting nginx, gate on the bounded / and /config.json probe, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
