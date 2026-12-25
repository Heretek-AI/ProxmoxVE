#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/goncalojbsousa/gamehub-backlog

APP="GameHub Backlog"
var_tags="${var_tags:-gaming;media;nextjs}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_gamehub_backlog_host="${var_gamehub_backlog_host:-}"
export var_gamehub_backlog_port="${var_gamehub_backlog_port:-}"
export var_gamehub_backlog_url="${var_gamehub_backlog_url:-}"

header_info "$APP"
variables
NSAPP="gamehub-backlog"
var_install="${NSAPP}-install"
color
catch_errors

GAMEHUB_BACKLOG_DIR="/opt/gamehub-backlog"
GAMEHUB_BACKLOG_RELEASES_DIR="${GAMEHUB_BACKLOG_DIR}/releases"
GAMEHUB_BACKLOG_CURRENT_LINK="${GAMEHUB_BACKLOG_DIR}/current"
GAMEHUB_BACKLOG_ENV_FILE="${GAMEHUB_BACKLOG_DIR}/gamehub-backlog.env"
GAMEHUB_BACKLOG_VERSION_FILE="${GAMEHUB_BACKLOG_DIR}/.installed_version"

gamehub_backlog_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GAMEHUB_BACKLOG_ENV_FILE" 2>/dev/null | tail -n 1
}

gamehub_backlog_config_host() {
  local host=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    host="$(gamehub_backlog_env_value HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

gamehub_backlog_config_port() {
  local port=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    port="$(gamehub_backlog_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18048" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18048"
  fi
  printf '%s\n' "$port"
}

gamehub_backlog_probe_host() {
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

gamehub_backlog_health_once() {
  local probe_url="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2* | 3*)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

gamehub_backlog_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(gamehub_backlog_probe_host "$(gamehub_backlog_config_host)")"
  port="$(gamehub_backlog_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if gamehub_backlog_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

gamehub_backlog_run_migrate() {
  local prisma_cli="${GAMEHUB_BACKLOG_CURRENT_LINK}/app/node_modules/prisma/build/index.js"
  local schema="${GAMEHUB_BACKLOG_CURRENT_LINK}/share/gamehub-backlog/prisma/schema.prisma"
  local database_url=""
  [[ -s "$prisma_cli" && -s "$schema" ]] || return 1
  database_url="$(gamehub_backlog_env_value DATABASE_URL)"
  [[ -n "$database_url" ]] || return 1
  DATABASE_URL="$database_url" node "$prisma_cli" migrate deploy --schema "$schema"
}

gamehub_backlog_rollback_and_probe() {
  local previous_target="$1" failed_dir="$2"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$GAMEHUB_BACKLOG_CURRENT_LINK"
  fi
  if [[ -n "$failed_dir" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if ! systemctl restart gamehub-backlog; then
    msg_error "GameHub Backlog rollback failed to restart the previous release"
    return 1
  fi
  if ! gamehub_backlog_wait_for_health; then
    msg_error "GameHub Backlog rollback restarted but failed the health probe"
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -d "$GAMEHUB_BACKLOG_DIR" || ! -e "$GAMEHUB_BACKLOG_CURRENT_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  local current_target=""
  current_target="$(readlink -f "${GAMEHUB_BACKLOG_CURRENT_LINK}" 2>/dev/null || true)"
  if [[ "$current_target" != "${GAMEHUB_BACKLOG_RELEASES_DIR}/"* ]]; then
    msg_error "${APP} uses a legacy tap layout that cannot be migrated in place; recreate the container with the native installer."
    exit 1
  fi
  if [[ ! -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    msg_error "Existing ${GAMEHUB_BACKLOG_ENV_FILE} missing; refusing to update."
    exit 1
  fi

  local ref="${GAMEHUB_BACKLOG_REF:-main}" target_version="" installed_version=""
  local commit_json="" previous_target="" release_dir="" build_tmp="" server_js="" standalone_root=""
  if [[ -s "$GAMEHUB_BACKLOG_VERSION_FILE" ]]; then
    installed_version="$(cat "$GAMEHUB_BACKLOG_VERSION_FILE")"
  fi

  msg_info "Checking upstream GameHub Backlog commit (${ref})"
  if [[ -n "${GAMEHUB_BACKLOG_VERSION:-}" && "${GAMEHUB_BACKLOG_VERSION}" != "latest" ]]; then
    target_version="${GAMEHUB_BACKLOG_VERSION}"
  else
    commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
      "https://api.github.com/repos/goncalojbsousa/gamehub-backlog/commits/${ref}")" || {
      msg_error "Failed to query upstream commit"
      exit 1
    }
    target_version="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  fi
  if [[ ! "$target_version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$target_version" == *".."* ]]; then
    msg_error "Invalid resolved target version: ${target_version}"
    exit 1
  fi

  if [[ "$installed_version" == "$target_version" && -f "${GAMEHUB_BACKLOG_CURRENT_LINK}/app/server.js" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  if ! command -v node >/dev/null 2>&1; then
    NODE_VERSION="24" setup_nodejs
  fi

  msg_info "Downloading and building ${APP} (${target_version})"
  build_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/src.tar.gz" "https://github.com/goncalojbsousa/gamehub-backlog/archive/${target_version}.tar.gz" || {
    rm -rf "$build_tmp"
    msg_error "Failed to download ${APP} archive"
    exit 1
  }
  mkdir -p "${build_tmp}/src" "${build_tmp}/staged-deps"
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"
  cat <<'EOF' >"${build_tmp}/staged-deps/package.json"
{
  "name": "gamehub-backlog-staged-deps",
  "version": "0.1.0",
  "private": true,
  "dependencies": {
    "nodemailer": "^7.0.7"
  }
}
EOF

  if ! (
    export HOME="${build_tmp}/home"
    mkdir -p "$HOME"
    : >"${HOME}/.npmrc"
    export npm_config_cache="${build_tmp}/npm-cache"
    export DATABASE_URL="postgresql://user:password@localhost:5432/auth_db"
    export AUTH_SECRET="build-placeholder"
    export AUTH_SALT="build-placeholder"
    export NEXTAUTH_URL="http://127.0.0.1:18048"
    export NEXTAUTH_STEAM_SECRET="build-placeholder"
    export AUTH_GOOGLE_ID="build-placeholder"
    export AUTH_GOOGLE_SECRET="build-placeholder"
    export AUTH_DISCORD_ID="build-placeholder"
    export AUTH_DISCORD_SECRET="build-placeholder"
    export IGDB_API_URL="https://api.igdb.com/"
    export IGDB_CLIENT="build-placeholder"
    export IGDB_CLIENT_SECRET="build-placeholder"
    export EMAIL_SERVER_HOST="localhost"
    export EMAIL_SERVER_PORT="587"
    export EMAIL_SERVER_USER="build-placeholder"
    export EMAIL_SERVER_PASSWORD="build-placeholder"
    export EMAIL_FROM="noreply@example.com"
    export NEXT_TELEMETRY_DISABLED="1"
    cd "${build_tmp}/src"
    node - "${build_tmp}/src" <<'NODEPATCH'
const fs = require("fs");
const path = require("path");
const root = process.argv[2];
const nextCfgPath = path.join(root, "next.config.mjs");
let nextCfg = fs.readFileSync(nextCfgPath, "utf8");
nextCfg = nextCfg.replace(
  "const nextConfig = {",
  `const nextConfig = {\n    output: "standalone",\n    outputFileTracingRoot: ${JSON.stringify(root)},`
);
fs.writeFileSync(nextCfgPath, nextCfg, "utf8");
const authPath = path.join(root, "src/lib/auth/authConfig.ts");
let authSrc = fs.readFileSync(authPath, "utf8");
const imp = 'import SteamProvider from "authjs-steam-provider";';
if (authSrc.includes(imp)) {
  authSrc = authSrc.replace(imp, `${imp}\nconst steamConfigured = Boolean(process.env.NEXTAUTH_STEAM_SECRET);`);
  authSrc = authSrc.replace(
    /([ \t]*)\/\/\s*Steam provider \(authjs-steam-provider\)\r?\n([ \t]*)SteamProvider\(([^]*?\}\),)/m,
    (_m, _cInd, ind, inner) => `${ind}...(steamConfigured ? [SteamProvider(${inner.replace(/\}\),$/, "})] : []),")}`
  );
  fs.writeFileSync(authPath, authSrc, "utf8");
}
NODEPATCH
    $STD npm ci --no-audit --no-fund --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
    $STD npm install --no-audit --no-fund --prefix "${build_tmp}/staged-deps" --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
    $STD npm run build
  ); then
    rm -rf "$build_tmp"
    msg_error "Build failed for ${APP}; live service was not touched"
    exit 1
  fi

  server_js="$(find "${build_tmp}/src/.next/standalone" -name 'server.js' -type f | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
  if [[ -z "$server_js" || ! -f "$server_js" ]]; then
    rm -rf "$build_tmp"
    msg_error "Build missing server.js; live service was not touched"
    exit 1
  fi
  standalone_root="$(cd "$(dirname -- "$server_js")" && pwd -P)"

  release_dir="${GAMEHUB_BACKLOG_RELEASES_DIR}/${target_version}"
  rm -rf "${release_dir}.staging"
  mkdir -p "${release_dir}.staging/app" "${release_dir}.staging/share/gamehub-backlog/prisma"
  cp -aL "${standalone_root}/." "${release_dir}.staging/app/"
  cp -aL "${build_tmp}/src/.next/static" "${release_dir}.staging/app/.next/static"
  cp -aL "${build_tmp}/src/public" "${release_dir}.staging/app/public"
  rm -rf "${release_dir}.staging/app/.next/cache"
  mkdir -p "${release_dir}.staging/app/node_modules"
  for mod in "${build_tmp}/staged-deps/node_modules"/*; do
    [[ -e "$mod" ]] || continue
    base="$(basename -- "$mod")"
    if [[ ! -e "${release_dir}.staging/app/node_modules/${base}" ]]; then
      cp -aL "$mod" "${release_dir}.staging/app/node_modules/${base}"
    fi
  done
  if [[ -d "${build_tmp}/src/node_modules/prisma" ]]; then
    cp -aL "${build_tmp}/src/node_modules/prisma" "${release_dir}.staging/app/node_modules/prisma"
  fi
  mkdir -p "${release_dir}.staging/app/node_modules/@prisma"
  for entry in "${build_tmp}/src/node_modules/@prisma"/*; do
    [[ -e "$entry" ]] || continue
    case "$(basename -- "$entry")" in
    client) continue ;;
    *) cp -aL "$entry" "${release_dir}.staging/app/node_modules/@prisma/" ;;
    esac
  done
  cp -f "${build_tmp}/src/prisma/schema.prisma" "${release_dir}.staging/share/gamehub-backlog/prisma/schema.prisma"
  cp -aL "${build_tmp}/src/prisma/migrations" "${release_dir}.staging/share/gamehub-backlog/prisma/migrations"
  rm -rf "$build_tmp"

  previous_target="$(readlink -f "$GAMEHUB_BACKLOG_CURRENT_LINK" 2>/dev/null || true)"
  systemctl stop gamehub-backlog 2>/dev/null || true
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "${release_dir}.staging" "$release_dir"
  ln -sfn "$release_dir" "$GAMEHUB_BACKLOG_CURRENT_LINK"
  msg_ok "Staged ${APP} (${target_version})"

  msg_info "Running Prisma migrations"
  if ! gamehub_backlog_run_migrate; then
    msg_error "Prisma migrate deploy failed on updated release; rolling back"
    gamehub_backlog_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Applied Prisma migrations"

  msg_info "Starting Service"
  if ! systemctl start gamehub-backlog; then
    msg_error "Service start failed on updated release; rolling back"
    gamehub_backlog_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Started Service"

  if gamehub_backlog_wait_for_health; then
    printf '%s\n' "$target_version" >"$GAMEHUB_BACKLOG_VERSION_FILE"
    if [[ -n "$previous_target" && -d "$previous_target" && "$previous_target" != "$release_dir" ]]; then
      find "$GAMEHUB_BACKLOG_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -path "$release_dir" ! -path "$previous_target" -exec rm -rf {} + 2>/dev/null || true
    fi
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_error "${APP} did not pass the health probe on the updated release; rolling back"
  gamehub_backlog_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s GameHub Backlog tracker (plain HTTP on loopback/configured address):%s\n%s%s Service env and secrets: /opt/gamehub-backlog/gamehub-backlog.env (mode 0600, preserved across updates; operator copy at /root/gamehub-backlog-credentials.txt).%s\n%s%s Replace Steam/IGDB placeholders in /opt/gamehub-backlog/gamehub-backlog.env and front with a TLS reverse proxy before LAN/public exposure.%s\n%s%s Updates via /usr/bin/update build the latest goncalojbsousa/gamehub-backlog commit, run Prisma migrations, gate on the root probe, and roll back automatically on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
