#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lklynet/hypermind

APP="Hypermind"
var_tags="${var_tags:-p2p;fun;social}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_hypermind_host="${var_hypermind_host:-}"
export var_hypermind_port="${var_hypermind_port:-}"

header_info "$APP"
variables
NSAPP="hypermind"
var_install="${NSAPP}-install"
color
catch_errors

HYPERMIND_DIR="/opt/hypermind"
HYPERMIND_RELEASES_DIR="${HYPERMIND_DIR}/releases"
HYPERMIND_CURRENT_LINK="${HYPERMIND_DIR}/current"
HYPERMIND_ENV_FILE="${HYPERMIND_DIR}/hypermind.env"
HYPERMIND_VERSION_FILE="${HYPERMIND_DIR}/.installed_version"

hypermind_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HYPERMIND_ENV_FILE" 2>/dev/null | tail -n 1
}

hypermind_config_host() {
  local host=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    host="$(hypermind_env_value HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

hypermind_config_port() {
  local port=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    port="$(hypermind_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18137" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18137"
  fi
  printf '%s\n' "$port"
}

hypermind_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

hypermind_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"count"'* && "$body" == *'"totalUnique"'* ]]
}

hypermind_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(hypermind_probe_host "$(hypermind_config_host)")"
  port="$(hypermind_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/stats"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/api/stats"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if hypermind_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

hypermind_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$HYPERMIND_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart hypermind; then
    msg_error "Hypermind rollback failed to restart the previous release"
    return 1
  fi
  if ! hypermind_wait_for_health; then
    msg_error "Hypermind rollback restarted but failed the /api/stats probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$HYPERMIND_DIR" || ! -e "$HYPERMIND_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${HYPERMIND_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${HYPERMIND_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$HYPERMIND_ENV_FILE" ]]; then
    msg_error "Required ${HYPERMIND_ENV_FILE} missing; refusing to update."
    exit 1
  fi
  local lock_fd=""
  exec {lock_fd}>"${HYPERMIND_DIR}/.update.lock" || {
    msg_error "Failed to open ${HYPERMIND_DIR}/.update.lock"
    exit 1
  }
  if ! flock -n "$lock_fd"; then
    msg_error "Another ${APP} update is already running; refusing concurrent run"
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp=""
  if [[ -s "$HYPERMIND_VERSION_FILE" ]]; then
    installed_version="$(cat "$HYPERMIND_VERSION_FILE")"
  fi

  msg_info "Checking upstream Hypermind release"
  if [[ -n "${HYPERMIND_VERSION:-}" && "${HYPERMIND_VERSION}" != "latest" ]]; then
    release_tag="v${HYPERMIND_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/lklynet/hypermind/releases/latest")" || {
      msg_error "Failed to query upstream lklynet/hypermind release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${HYPERMIND_CURRENT_LINK}/server.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  msg_info "Downloading and installing ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/lklynet/hypermind/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive (${release_tag})"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    export HOME="${build_tmp}/home" || exit 1
    mkdir -p "$HOME" || exit 1
    : >"${HOME}/.npmrc" || exit 1
    export npm_config_cache="${build_tmp}/npm-cache" || exit 1
    export NODE_ENV=production || exit 1
    cd "${build_tmp}/src" || exit 1
    $STD npm ci --omit=dev --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000 || exit 1
    node - "${build_tmp}/src/src/web/server.js" <<'NODEPATCH' || exit 1
const fs = require("fs");
const p = process.argv[2];
let src = fs.readFileSync(p, "utf8");
const target = "app.listen(PORT, () => {";
if (!src.includes(target)) {
  throw new Error("unexpected upstream src/web/server.js (app.listen(PORT) call missing)");
}
src = src.replace(target, 'app.listen(PORT, process.env.HOST || "127.0.0.1", () => {');
fs.writeFileSync(p, src, "utf8");
NODEPATCH
    node --check "${build_tmp}/src/src/web/server.js" || exit 1
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  release_dir="${HYPERMIND_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging"
  for entry in package.json package-lock.json server.js LICENSE src public node_modules; do
    if [[ -e "${build_tmp}/src/${entry}" ]]; then
      cp -a "${build_tmp}/src/${entry}" "${release_dir}.staging/"
    fi
  done
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$HYPERMIND_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$HYPERMIND_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart hypermind; then
    msg_error "Service restart failed on updated release; rolling back"
    hypermind_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if hypermind_wait_for_health; then
    printf '%s\n' "$target_version" >"$HYPERMIND_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$HYPERMIND_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /api/stats probe on the updated release; rolling back"
  hypermind_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Hypermind dashboard (plain HTTP on the container loopback/configured bind):%s\n%s%s Service env: /opt/hypermind/hypermind.env (mode 0600, preserved across updates).%s\n%s%s Loopback bind 127.0.0.1:18137 by default; front with a TLS reverse proxy for LAN or public use.%s\n%s%s Updates via /usr/bin/update install the latest lklynet/hypermind release before restarting, gate on /api/stats, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
