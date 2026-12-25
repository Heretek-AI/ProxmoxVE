#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Phalcode/gamevault-backend

APP="GameVault"
var_tags="${var_tags:-games;media;gaming}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="gamevault"
var_install="${NSAPP}-install"
color
catch_errors

GAMEVAULT_BASE_DIR="/opt/gamevault"
GAMEVAULT_RELEASES_DIR="${GAMEVAULT_BASE_DIR}/releases"
GAMEVAULT_CURRENT_LINK="${GAMEVAULT_BASE_DIR}/current"
GAMEVAULT_ENV_FILE="${GAMEVAULT_BASE_DIR}/gamevault.env"
GAMEVAULT_VERSION_FILE="${GAMEVAULT_BASE_DIR}/.installed_version"

gamevault_health_port() {
  local port=""
  if [[ -s "$GAMEVAULT_ENV_FILE" ]]; then
    port="$(sed -n 's/^SERVER_PORT=//p' "$GAMEVAULT_ENV_FILE" | tail -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18024" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18024"
  fi
  printf '%s\n' "$port"
}

gamevault_wait_for_health() {
  local port deadline code
  port="$(gamevault_health_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/api/status" 2>/dev/null || true)"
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

gamevault_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$GAMEVAULT_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart gamevault; then
    msg_error "GameVault rollback failed to restart the previous release"
    return 1
  fi
  if ! gamevault_wait_for_health; then
    msg_error "GameVault rollback restarted but failed the /api/status probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$GAMEVAULT_BASE_DIR" || ! -e "$GAMEVAULT_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${GAMEVAULT_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${GAMEVAULT_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$GAMEVAULT_ENV_FILE" ]]; then
    msg_error "Required ${GAMEVAULT_ENV_FILE} missing; refusing to update."
    exit 1
  fi

  local release_tag="" target_version="" installed_version="" rel_json=""
  local previous_target="" release_dir="" build_tmp=""
  if [[ -s "$GAMEVAULT_VERSION_FILE" ]]; then
    installed_version="$(cat "$GAMEVAULT_VERSION_FILE")"
  fi

  msg_info "Checking upstream GameVault release"
  if [[ -n "${GAMEVAULT_VERSION:-}" && "${GAMEVAULT_VERSION}" != "latest" ]]; then
    release_tag="${GAMEVAULT_VERSION}"
  else
    rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/Phalcode/gamevault-backend/releases/latest")" || {
      msg_error "Failed to query upstream Phalcode/gamevault-backend release"
      exit 1
    }
    release_tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  fi
  target_version="${release_tag#v}"
  if [[ -z "$release_tag" || ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target release: ${release_tag}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${GAMEVAULT_CURRENT_LINK}/dist/src/main.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1 || ! command -v pnpm >/dev/null 2>&1; then
    NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${release_tag})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/Phalcode/gamevault-backend/archive/refs/tags/${release_tag}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive (${release_tag})"
    exit 1
  }
  mkdir -p "${build_tmp}/src" "${build_tmp}/prod"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"

  if ! (
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    cd "${build_tmp}/src"
    $STD pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
    $STD pnpm run build
    cp -f package.json pnpm-lock.yaml "${build_tmp}/prod/"
    if [[ -f pnpm-workspace.yaml ]]; then
      cp -f pnpm-workspace.yaml "${build_tmp}/prod/"
    fi
    cd "${build_tmp}/prod"
    $STD pnpm install --prod --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP} (${release_tag}); live service was not touched"
    exit 1
  fi

  if [[ ! -f "${build_tmp}/src/dist/src/main.js" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build output missing dist/src/main.js; live service was not touched"
    exit 1
  fi

  release_dir="${GAMEVAULT_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging"
  cp -a "${build_tmp}/src/dist" "${build_tmp}/src/package.json" "${build_tmp}/prod/node_modules" "${release_dir}.staging/"
  if [[ -f "${release_dir}.staging/dist/src/modules/database/database.service.js" ]]; then
    node - "${release_dir}.staging/dist/src/modules/database/database.service.js" <<'NODEPATCH'
const fs = require("fs");
const p = process.argv[2];
let s = fs.readFileSync(p, "utf8");
s = s.replace(
  /env:\s*\{\s*PGPASSWORD:\s*this\.config\.DB\.PASSWORD\s*\}/g,
  'env: { PATH: process.env.PATH ?? "/usr/local/bin:/usr/bin", PGPASSWORD: this.config.DB.PASSWORD }'
);
fs.writeFileSync(p, s, "utf8");
NODEPATCH
  fi
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$GAMEVAULT_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$GAMEVAULT_CURRENT_LINK"
  msg_ok "Staged ${APP} (${release_tag})"

  msg_info "Restarting Service"
  if ! systemctl restart gamevault; then
    msg_error "Service restart failed on updated release; rolling back"
    gamevault_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if gamevault_wait_for_health; then
    printf '%s\n' "$target_version" >"$GAMEVAULT_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$GAMEVAULT_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the /api/status probe on the updated release; rolling back"
  gamevault_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s GameVault server (port %s):%s\n%s%s Service env and secrets: /opt/gamevault/gamevault.env (mode 0600, preserved across updates; operator copy at /root/gamevault-db-credentials.txt).%s\n%s%s Front port %s with your own TLS reverse proxy before exposing beyond localhost.%s\n%s%s Updates via /usr/bin/update build the latest Phalcode/gamevault-backend release before restarting, gate on /api/status, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$(gamevault_health_port)" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "$(gamevault_health_port)" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
