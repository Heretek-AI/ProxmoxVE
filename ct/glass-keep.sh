#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/nikunjsingh93/react-glass-keep

APP="Glass Keep"
var_tags="${var_tags:-notes;productivity;selfhosted}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_glass_keep_host="${var_glass_keep_host:-}"
export var_glass_keep_port="${var_glass_keep_port:-}"

header_info "$APP"
variables
NSAPP="glass-keep"
var_install="${NSAPP}-install"
color
catch_errors

GLASS_KEEP_DIR="/opt/glass-keep"
GLASS_KEEP_RELEASES_DIR="${GLASS_KEEP_DIR}/releases"
GLASS_KEEP_CURRENT_LINK="${GLASS_KEEP_DIR}/current"
GLASS_KEEP_ENV_FILE="${GLASS_KEEP_DIR}/glass-keep.env"
GLASS_KEEP_VERSION_FILE="${GLASS_KEEP_DIR}/.installed_version"

glass_keep_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GLASS_KEEP_ENV_FILE" 2>/dev/null | tail -n 1
}

glass_keep_config_host() {
  local host=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    host="$(glass_keep_env_value API_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

glass_keep_config_port() {
  local port=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    port="$(glass_keep_env_value API_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18065" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18065"
  fi
  printf '%s\n' "$port"
}

glass_keep_probe_host() {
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

glass_keep_health_once() {
  local probe_scheme="$1" probe_url="$2" probe code body
  probe="$(curl --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"ok"'* && "$body" == *'true'* ]]
}

glass_keep_wait_for_health() {
  local probe_host port deadline probe_url probe_scheme
  probe_host="$(glass_keep_probe_host "$(glass_keep_config_host)")"
  port="$(glass_keep_config_port)"
  probe_scheme="${GLASS_KEEP_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid GLASS_KEEP_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="${probe_scheme}://127.0.0.1:${port}/api/health"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/api/health"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if glass_keep_health_once "$probe_scheme" "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

glass_keep_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$GLASS_KEEP_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart glass-keep; then
    msg_error "Glass Keep rollback failed to restart the previous release"
    return 1
  fi
  if ! glass_keep_wait_for_health; then
    msg_error "Glass Keep rollback restarted but failed the /api/health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$GLASS_KEEP_DIR" || ! -e "$GLASS_KEEP_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${GLASS_KEEP_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${GLASS_KEEP_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$GLASS_KEEP_ENV_FILE" ]]; then
    msg_error "Existing ${GLASS_KEEP_ENV_FILE} not found; refusing to update without preserved secrets."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp=""
  if [[ -s "$GLASS_KEEP_VERSION_FILE" ]]; then
    installed_version="$(cat "$GLASS_KEEP_VERSION_FILE")"
  fi

  msg_info "Checking upstream Glass Keep release"
  if [[ -n "${GLASS_KEEP_VERSION:-}" && "${GLASS_KEEP_VERSION}" != "latest" ]]; then
    release_tag="v${GLASS_KEEP_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/nikunjsingh93/react-glass-keep/releases/latest")" || {
      msg_error "Failed to query upstream nikunjsingh93/react-glass-keep release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${GLASS_KEEP_CURRENT_LINK}/server/index.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/nikunjsingh93/react-glass-keep/archive/refs/tags/${release_tag}.tar.gz" || {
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
    export npm_config_cache="${build_tmp}/npm-cache"
    cd "${build_tmp}/src"
    $STD npm ci --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
    $STD npm run build
    $STD npm prune --omit=dev
    node - "${build_tmp}/src/server/index.js" <<'NODEPATCH'
const fs = require("fs");
const p = process.argv[2];
let src = fs.readFileSync(p, "utf8");
src = src.replace(
  "const PORT = Number(process.env.API_PORT || process.env.PORT || 8080);",
  "const PORT = Number(process.env.API_PORT || process.env.PORT || 8080);\nconst HOST = process.env.API_HOST || \"127.0.0.1\";"
);
src = src.replace(
  'const JWT_SECRET = process.env.JWT_SECRET || "dev-secret-please-change";',
  'const JWT_SECRET = process.env.JWT_SECRET;\nif (!JWT_SECRET || JWT_SECRET === "dev-secret-please-change") {\n  throw new Error("JWT_SECRET is required and must not be the upstream development default.");\n}'
);
src = src.replace('app.listen(PORT, "0.0.0.0", () => {', "app.listen(PORT, HOST, () => {");
fs.writeFileSync(p, src, "utf8");
NODEPATCH
    node --check "${build_tmp}/src/server/index.js"
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  release_dir="${GLASS_KEEP_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging"
  cp -a "${build_tmp}/src/dist" "${build_tmp}/src/server" "${build_tmp}/src/package.json" "${build_tmp}/src/package-lock.json" "${build_tmp}/src/node_modules" "${release_dir}.staging/"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$GLASS_KEEP_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$GLASS_KEEP_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart glass-keep; then
    msg_error "Service restart failed on updated release; rolling back"
    glass_keep_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if glass_keep_wait_for_health; then
    printf '%s\n' "$target_version" >"$GLASS_KEEP_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$GLASS_KEEP_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /api/health probe on the updated release; rolling back"
  glass_keep_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Glass Keep notes server (plain HTTP on the container loopback/configured bind):%s\n%s%s Service env and secrets: /opt/glass-keep/glass-keep.env (mode 0600, preserved across updates; operator credentials at /root/glass-keep-credentials.txt).%s\n%s%s Loopback bind 127.0.0.1:18065 by default; front with a TLS reverse proxy and set TRUST_PROXY to your proxy hop count for public use.%s\n%s%s Updates via /usr/bin/update build the latest nikunjsingh93/react-glass-keep release before restarting, gate on /api/health, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
