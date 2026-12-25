#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/immich-power-tools/immich-power-tools

APP="Immich Power Tools"
var_tags="${var_tags:-immich;photos;media;ai}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_immich_power_tools_host="${var_immich_power_tools_host:-}"
export var_immich_power_tools_port="${var_immich_power_tools_port:-}"

header_info "$APP"
variables
NSAPP="immich-power-tools"
var_install="${NSAPP}-install"
color
catch_errors

IMMICH_POWER_TOOLS_DIR="/opt/immich-power-tools"
IMMICH_POWER_TOOLS_RELEASES_DIR="${IMMICH_POWER_TOOLS_DIR}/releases"
IMMICH_POWER_TOOLS_CURRENT_LINK="${IMMICH_POWER_TOOLS_DIR}/current"
IMMICH_POWER_TOOLS_ENV_FILE="${IMMICH_POWER_TOOLS_DIR}/immich-power-tools.env"
IMMICH_POWER_TOOLS_VERSION_FILE="${IMMICH_POWER_TOOLS_DIR}/.installed_version"

immich_power_tools_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$IMMICH_POWER_TOOLS_ENV_FILE" 2>/dev/null | tail -n 1
}

immich_power_tools_config_host() {
  local host=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    host="$(immich_power_tools_env_value IMMICH_POWER_TOOLS_HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

immich_power_tools_config_port() {
  local port=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    port="$(immich_power_tools_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18058" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18058"
  fi
  printf '%s\n' "$port"
}

immich_power_tools_probe_host() {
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

immich_power_tools_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"healthy"'* ]]
}

immich_power_tools_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(immich_power_tools_probe_host "$(immich_power_tools_config_host)")"
  port="$(immich_power_tools_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/health"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/api/health"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if immich_power_tools_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

immich_power_tools_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$IMMICH_POWER_TOOLS_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart immich-power-tools; then
    msg_error "Immich Power Tools rollback failed to restart the previous release"
    return 1
  fi
  if ! immich_power_tools_wait_for_health; then
    msg_error "Immich Power Tools rollback restarted but failed the /api/health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$IMMICH_POWER_TOOLS_DIR" || ! -e "$IMMICH_POWER_TOOLS_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${IMMICH_POWER_TOOLS_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${IMMICH_POWER_TOOLS_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    msg_error "Required ${IMMICH_POWER_TOOLS_ENV_FILE} missing; refusing to update."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp=""
  if [[ -s "$IMMICH_POWER_TOOLS_VERSION_FILE" ]]; then
    installed_version="$(cat "$IMMICH_POWER_TOOLS_VERSION_FILE")"
  fi

  msg_info "Checking upstream Immich Power Tools release"
  if [[ -n "${IMMICH_POWER_TOOLS_VERSION:-}" && "${IMMICH_POWER_TOOLS_VERSION}" != "latest" ]]; then
    release_tag="v${IMMICH_POWER_TOOLS_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/immich-power-tools/immich-power-tools/releases/latest")" || {
      msg_error "Failed to query upstream release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${IMMICH_POWER_TOOLS_CURRENT_LINK}/app/server.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="22" setup_nodejs
  fi
  if ! command -v bun >/dev/null 2>&1; then
    export BUN_INSTALL="/root/.bun"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash
    ln -sf /root/.bun/bin/bun /usr/local/bin/bun
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/immich-power-tools/immich-power-tools/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive"
    exit 1
  }
  mkdir -p "${build_tmp}/src"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    export NEXT_TELEMETRY_DISABLED=1
    export BUN_INSTALL_CACHE_DIR="${build_tmp}/.bun-cache"
    export VERSION="$target_version"
    cd "${build_tmp}/src"
    node - "${build_tmp}/src" <<'NODEPATCH'
const fs = require("fs");
const path = require("path");
const root = process.argv[2];
const nextCfgPath = path.join(root, "next.config.mjs");
let nextCfg = fs.readFileSync(nextCfgPath, "utf8");
nextCfg = nextCfg.replace(
  "output: 'standalone',",
  `output: 'standalone',\n  outputFileTracingRoot: ${JSON.stringify(root)},`
);
fs.writeFileSync(nextCfgPath, nextCfg, "utf8");
const dbIdxPath = path.join(root, "src/db/index.ts");
let dbIdx = fs.readFileSync(dbIdxPath, "utf8");
if (!dbIdx.includes("pathToFileURL")) {
  dbIdx = dbIdx.replace('import * as schema from "./schema";', 'import { pathToFileURL } from "url";\nimport * as schema from "./schema";');
  dbIdx = dbIdx.replace("createClient({ url: `file:${DB_PATH}` })", "createClient({ url: pathToFileURL(DB_PATH).href })");
  fs.writeFileSync(dbIdxPath, dbIdx, "utf8");
}
NODEPATCH
    $STD bun install --frozen-lockfile
    $STD npm run build
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  if [[ ! -f "${build_tmp}/src/.next/standalone/server.js" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build missing server.js; live service was not touched"
    exit 1
  fi

  release_dir="${IMMICH_POWER_TOOLS_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/app" "${release_dir}.staging/share/immich-power-tools"
  cp -aL "${build_tmp}/src/.next/standalone/." "${release_dir}.staging/app/"
  cp -aL "${build_tmp}/src/.next/static" "${release_dir}.staging/app/.next/static"
  rm -rf "${release_dir}.staging/app/.next/cache"
  cp -aL "${build_tmp}/src/public" "${release_dir}.staging/app/public"
  if [[ -d "${build_tmp}/src/node_modules/@libsql" ]]; then
    cp -aL "${build_tmp}/src/node_modules/@libsql" "${release_dir}.staging/app/node_modules/@libsql"
  fi
  if [[ -d "${build_tmp}/src/node_modules/libsql" ]]; then
    cp -aL "${build_tmp}/src/node_modules/libsql" "${release_dir}.staging/app/node_modules/libsql"
  fi
  if [[ -d "${build_tmp}/src/src/db/migrations" ]]; then
    mkdir -p "${release_dir}.staging/app/src/db"
    cp -aL "${build_tmp}/src/src/db/migrations" "${release_dir}.staging/app/src/db/migrations"
  fi
  find "${release_dir}.staging/app" -name '*musl*' -exec rm -rf {} + 2>/dev/null || true
  if [[ -f "${build_tmp}/src/.env.sample" ]]; then
    cp -f "${build_tmp}/src/.env.sample" "${release_dir}.staging/share/immich-power-tools/.env.sample"
  fi
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$IMMICH_POWER_TOOLS_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$IMMICH_POWER_TOOLS_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart immich-power-tools; then
    msg_error "Service restart failed on updated release; rolling back"
    immich_power_tools_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if immich_power_tools_wait_for_health; then
    printf '%s\n' "$target_version" >"$IMMICH_POWER_TOOLS_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$IMMICH_POWER_TOOLS_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass /api/health on the updated release; rolling back"
  immich_power_tools_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Immich Power Tools web client (plain HTTP on loopback/configured address):%s\n%s%s Service env and secrets: /opt/immich-power-tools/immich-power-tools.env (mode 0600, preserved across updates).%s\n%s%s Replace IMMICH_URL and DB_* placeholders with your Immich 3.0+ server and PostgreSQL details, then front with a TLS reverse proxy.%s\n%s%s Updates via /usr/bin/update build the latest immich-power-tools release before restarting, gate on /api/health, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
