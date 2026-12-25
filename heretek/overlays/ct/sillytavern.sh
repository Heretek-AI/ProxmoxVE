#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SillyTavern/SillyTavern

APP="SillyTavern"
var_tags="${var_tags:-ai;chat;roleplay}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_sillytavern_host="${var_sillytavern_host:-}"
export var_sillytavern_port="${var_sillytavern_port:-}"

header_info "$APP"
variables
NSAPP="sillytavern"
var_install="${NSAPP}-install"
color
catch_errors

readonly SILLYTAVERN_ROOT="/opt/sillytavern"
readonly SILLYTAVERN_RELEASES_DIR="${SILLYTAVERN_ROOT}/releases"
readonly SILLYTAVERN_CURRENT_LINK="${SILLYTAVERN_ROOT}/current"
readonly SILLYTAVERN_CONFIG_FILE="${SILLYTAVERN_ROOT}/config/config.yaml"
readonly SILLYTAVERN_ENV_FILE="${SILLYTAVERN_ROOT}/sillytavern.env"
readonly SILLYTAVERN_VERSION_FILE="${SILLYTAVERN_ROOT}/.installed_version"
readonly SILLYTAVERN_DEFAULT_HOST="127.0.0.1"
readonly SILLYTAVERN_DEFAULT_PORT="18134"

sillytavern_config_bind() {
  local bind=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    bind="$(sed -n 's/^[[:space:]]*ipv4:[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$bind" in
  \"*\" | \'*\') bind="${bind:1:${#bind}-2}" ;;
  *) ;;
  esac
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*) bind="$SILLYTAVERN_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$bind"
}

sillytavern_config_port() {
  local port=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^port:[[:space:]]*\([0-9]*\).*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$SILLYTAVERN_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$SILLYTAVERN_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

sillytavern_config_username() {
  local user=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    user="$(sed -n 's/^  username:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  printf '%s\n' "${user:-admin}"
}

sillytavern_config_password() {
  local pass=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    pass="$(sed -n 's/^  password:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  printf '%s\n' "$pass"
}

sillytavern_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

sillytavern_health_once() {
  local probe_url="$1" user pass result code body
  user="$(sillytavern_config_username)"
  pass="$(sillytavern_config_password)"
  if [[ -z "$pass" ]]; then
    return 1
  fi
  case "${user}${pass}" in
  *\"* | *\\* | *$'\n'*)
    return 1
    ;;
  *)
    ;;
  esac
  result="$(printf 'user = "%s:%s"\n' "$user" "$pass" | curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -K - -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${result##*$'\n'}"
  body="${result%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"pkgVersion"'* ]]
}

sillytavern_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(sillytavern_probe_host "$(sillytavern_config_bind)")"
  port="$(sillytavern_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/version"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/version"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if sillytavern_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

sillytavern_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$SILLYTAVERN_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart sillytavern; then
    msg_error "SillyTavern rollback failed to restart the previous release"
    return 1
  fi
  if ! sillytavern_wait_for_health; then
    msg_error "SillyTavern rollback restarted but failed the authenticated /version probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$SILLYTAVERN_ROOT" || ! -e "$SILLYTAVERN_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${SILLYTAVERN_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${SILLYTAVERN_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$SILLYTAVERN_CONFIG_FILE" || ! -s "$SILLYTAVERN_ENV_FILE" ]]; then
    msg_error "Required SillyTavern config or env file missing; refusing to update."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp=""
  if [[ -s "$SILLYTAVERN_VERSION_FILE" ]]; then
    installed_version="$(cat "$SILLYTAVERN_VERSION_FILE")"
  fi

  msg_info "Checking upstream SillyTavern release"
  if [[ -n "${SILLYTAVERN_VERSION:-}" && "${SILLYTAVERN_VERSION}" != "latest" ]]; then
    release_tag="${SILLYTAVERN_VERSION#v}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/SillyTavern/SillyTavern/releases/latest")" || {
      msg_error "Failed to query upstream SillyTavern release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${SILLYTAVERN_CURRENT_LINK}/sillytavern-app/server.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/SillyTavern/SillyTavern/archive/refs/tags/${release_tag}.tar.gz" || {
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
    export NODE_ENV=production
    cd "${build_tmp}/src"
    $STD npm ci --no-audit --no-fund --loglevel=error --no-progress --omit=dev --ignore-scripts \
      --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
    $STD node ./docker/build-lib.js
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  release_dir="${SILLYTAVERN_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/sillytavern-app" "${release_dir}.staging/share/sillytavern"
  for entry in src public default plugins server.js plugins.js webpack.config.js package.json package-lock.json LICENSE README.md index.d.ts jsconfig.json node_modules dist; do
    if [[ -e "${build_tmp}/src/${entry}" ]]; then
      cp -a "${build_tmp}/src/${entry}" "${release_dir}.staging/sillytavern-app/"
    fi
  done
  node - "${release_dir}.staging/sillytavern-app" "${build_tmp}/src" "${release_dir}.staging/share/sillytavern" <<'NODEPATCH'
const fs = require("fs");
const path = require("path");
const appDir = process.argv[2];
const srcDir = process.argv[3];
const shareDir = process.argv[4];
const constPath = path.join(appDir, "src/constants.js");
let constTxt = fs.readFileSync(constPath, "utf8");
if (!constTxt.includes("sillyTavernStateRoot")) {
  constTxt = constTxt
    .replace("export const PUBLIC_DIRECTORIES = {", "import path from 'node:path';\nconst sillyTavernStateRoot = process.env.SILLYTAVERN_VAR;\nexport const PUBLIC_DIRECTORIES = {")
    .replace("backups: 'backups/',", "backups: sillyTavernStateRoot ? path.join(sillyTavernStateRoot, 'backups') : 'backups/',")
    .replace("globalExtensions: 'public/scripts/extensions/third-party',", "globalExtensions: sillyTavernStateRoot ? path.join(sillyTavernStateRoot, 'extensions/third-party') : 'public/scripts/extensions/third-party',");
  fs.writeFileSync(constPath, constTxt, "utf8");
}
const usersPath = path.join(appDir, "src/users.js");
let usersTxt = fs.readFileSync(usersPath, "utf8");
usersTxt = usersTxt.replace(
  "const backupDirectory = path.join(process.cwd(), PUBLIC_DIRECTORIES.backups, '_migration', currentDate);",
  "const backupDirectory = path.resolve(PUBLIC_DIRECTORIES.backups, '_migration', currentDate);"
);
fs.writeFileSync(usersPath, usersTxt, "utf8");
fs.copyFileSync(path.join(srcDir, "default/config.yaml"), path.join(shareDir, "config.yaml"));
NODEPATCH
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$SILLYTAVERN_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$SILLYTAVERN_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart sillytavern; then
    msg_error "Service restart failed on updated release; rolling back"
    sillytavern_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if sillytavern_wait_for_health; then
    printf '%s\n' "$target_version" >"$SILLYTAVERN_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$SILLYTAVERN_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass authenticated GET /version on the updated release; rolling back"
  sillytavern_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s SillyTavern web UI (plain HTTP on loopback/configured address):%s\n%s%s Basic-auth config: /opt/sillytavern/config/config.yaml (mode 0600; operator copy at /root/sillytavern-credentials.txt).%s\n%s%s Loopback bind 127.0.0.1:18134 by default; front with a TLS reverse proxy before LAN or public exposure.%s\n%s%s Updates via /usr/bin/update build the latest SillyTavern release before restarting, gate on /version, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
