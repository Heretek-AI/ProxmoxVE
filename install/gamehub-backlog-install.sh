#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/goncalojbsousa/gamehub-backlog

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# GameHub Backlog (goncalojbsousa/gamehub-backlog) is a Next.js 15 + Prisma
# game backlog tracker built natively from upstream GitHub source on Node.js 24
# with local PostgreSQL 16.
GAMEHUB_BACKLOG_VERSION="${GAMEHUB_BACKLOG_VERSION:-latest}"
GAMEHUB_BACKLOG_REF="${GAMEHUB_BACKLOG_REF:-main}"
GAMEHUB_BACKLOG_HOST="${GAMEHUB_BACKLOG_HOST:-${var_gamehub_backlog_host:-127.0.0.1}}"
GAMEHUB_BACKLOG_PORT="${GAMEHUB_BACKLOG_PORT:-${var_gamehub_backlog_port:-18048}}"
GAMEHUB_BACKLOG_URL="${GAMEHUB_BACKLOG_URL:-${var_gamehub_backlog_url:-}}"

GAMEHUB_BACKLOG_DIR="/opt/gamehub-backlog"
GAMEHUB_BACKLOG_RELEASES_DIR="${GAMEHUB_BACKLOG_DIR}/releases"
GAMEHUB_BACKLOG_CURRENT_LINK="${GAMEHUB_BACKLOG_DIR}/current"
GAMEHUB_BACKLOG_ENV_FILE="${GAMEHUB_BACKLOG_DIR}/gamehub-backlog.env"
GAMEHUB_BACKLOG_CREDS_FILE="/root/gamehub-backlog-credentials.txt"
GAMEHUB_BACKLOG_VERSION_FILE="${GAMEHUB_BACKLOG_DIR}/.installed_version"
GAMEHUB_BACKLOG_LAUNCHER="/usr/local/bin/gamehub-backlog"

gamehub_backlog_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

gamehub_backlog_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! gamehub_backlog_port_valid GAMEHUB_BACKLOG_PORT "$GAMEHUB_BACKLOG_PORT"; then
  exit 1
fi
if ! gamehub_backlog_host_valid "$GAMEHUB_BACKLOG_HOST"; then
  msg_error "Invalid GAMEHUB_BACKLOG_HOST value: $GAMEHUB_BACKLOG_HOST"
  exit 1
fi
if [[ "$GAMEHUB_BACKLOG_VERSION" != "latest" && (! "$GAMEHUB_BACKLOG_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GAMEHUB_BACKLOG_VERSION" == *".."*) ]]; then
  msg_error "Invalid GAMEHUB_BACKLOG_VERSION value: $GAMEHUB_BACKLOG_VERSION"
  exit 1
fi

if [[ -z "$GAMEHUB_BACKLOG_URL" ]]; then
  GAMEHUB_BACKLOG_URL="http://127.0.0.1:${GAMEHUB_BACKLOG_PORT}"
fi
if [[ ! "$GAMEHUB_BACKLOG_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid GAMEHUB_BACKLOG_URL value: $GAMEHUB_BACKLOG_URL (expected bare http(s) origin)"
  exit 1
fi

gamehub_backlog_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GAMEHUB_BACKLOG_ENV_FILE" 2>/dev/null | tail -n 1
}

gamehub_backlog_env_host() {
  local host=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    host="$(gamehub_backlog_env_value HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GAMEHUB_BACKLOG_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

gamehub_backlog_env_port() {
  local port=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    port="$(gamehub_backlog_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GAMEHUB_BACKLOG_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GAMEHUB_BACKLOG_PORT"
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
  probe_host="$(gamehub_backlog_probe_host "$(gamehub_backlog_env_host)")"
  port="$(gamehub_backlog_env_port)"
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
  [[ -s "$prisma_cli" ]] || {
    msg_error "Prisma CLI not found at ${prisma_cli}"
    return 1
  }
  [[ -s "$schema" ]] || {
    msg_error "Prisma schema not found at ${schema}"
    return 1
  }
  database_url="$(gamehub_backlog_env_value DATABASE_URL)"
  [[ -n "$database_url" ]] || {
    msg_error "DATABASE_URL is missing from ${GAMEHUB_BACKLOG_ENV_FILE}"
    return 1
  }
  DATABASE_URL="$database_url" node "$prisma_cli" migrate deploy --schema "$schema"
}

gamehub_backlog_seed_env() {
  local db_password auth_secret auth_salt database_url
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    msg_info "Existing ${GAMEHUB_BACKLOG_ENV_FILE} preserved; secrets not regenerated"
  else
    mkdir -p "$(dirname "$GAMEHUB_BACKLOG_ENV_FILE")"
    db_password="$(openssl rand -hex 32)"
    auth_secret="$(openssl rand -base64 32)"
    auth_salt="$(openssl rand -hex 16)"
    (
      umask 077
      : >"$GAMEHUB_BACKLOG_CREDS_FILE"
    )
    PG_DB_NAME="gamehub" PG_DB_USER="gamehub" PG_DB_PASS="$db_password" PG_DB_CREDS_FILE="$GAMEHUB_BACKLOG_CREDS_FILE" setup_postgresql_db
    chmod 600 "$GAMEHUB_BACKLOG_CREDS_FILE"
    database_url="postgresql://gamehub:${db_password}@127.0.0.1:5432/gamehub?schema=public"
    (
      umask 077
      {
        printf '# GameHub Backlog service environment (systemd EnvironmentFile, mode 0600).\n'
        printf 'DATABASE_URL=%s\n' "$database_url"
        printf 'AUTH_SECRET=%s\n' "$auth_secret"
        printf 'AUTH_SALT=%s\n' "$auth_salt"
        printf 'NEXTAUTH_URL=%s\n' "$GAMEHUB_BACKLOG_URL"
        printf '# Replace placeholders with real Steam/Google/Discord/IGDB credentials before use:\n'
        printf 'NEXTAUTH_STEAM_SECRET=replace-with-steam-provider-secret\n'
        printf 'IGDB_API_URL=https://api.igdb.com/\n'
        printf 'IGDB_CLIENT=replace-with-twitch-client-id\n'
        printf 'IGDB_CLIENT_SECRET=replace-with-twitch-client-secret\n'
        printf 'HOSTNAME=%s\n' "$GAMEHUB_BACKLOG_HOST"
        printf 'PORT=%s\n' "$GAMEHUB_BACKLOG_PORT"
        printf 'NODE_ENV=production\n'
      } >"$GAMEHUB_BACKLOG_ENV_FILE"
    )
    unset db_password auth_secret auth_salt database_url
    msg_ok "Generated GameHub Backlog secrets into ${GAMEHUB_BACKLOG_ENV_FILE} (mode 0600, never printed)"
  fi
  chmod 600 "$GAMEHUB_BACKLOG_ENV_FILE"
}

gamehub_backlog_write_creds() {
  if [[ ! -s "$GAMEHUB_BACKLOG_CREDS_FILE" ]]; then
    (
      umask 077
      : >"$GAMEHUB_BACKLOG_CREDS_FILE"
    )
  fi
  if ! grep -q '^AUTH_SECRET=' "$GAMEHUB_BACKLOG_CREDS_FILE" 2>/dev/null; then
    local ops_auth_secret ops_auth_salt ops_nextauth_url
    ops_auth_secret="$(gamehub_backlog_env_value AUTH_SECRET)"
    ops_auth_salt="$(gamehub_backlog_env_value AUTH_SALT)"
    ops_nextauth_url="$(gamehub_backlog_env_value NEXTAUTH_URL)"
    (
      umask 077
      {
        printf 'NEXTAUTH_URL=%s\n' "$ops_nextauth_url"
        printf 'AUTH_SECRET=%s\n' "$ops_auth_secret"
        printf 'AUTH_SALT=%s\n' "$ops_auth_salt"
      } >>"$GAMEHUB_BACKLOG_CREDS_FILE"
    )
    unset ops_auth_secret ops_auth_salt ops_nextauth_url
  fi
  chmod 600 "$GAMEHUB_BACKLOG_CREDS_FILE"
}

gamehub_backlog_resolve_commit() {
  if [[ "$GAMEHUB_BACKLOG_VERSION" != "latest" ]]; then
    printf '%s\n' "$GAMEHUB_BACKLOG_VERSION"
    return 0
  fi
  local commit_json sha
  commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/goncalojbsousa/gamehub-backlog/commits/${GAMEHUB_BACKLOG_REF}")" || return 1
  sha="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s\n' "$sha"
}

gamehub_backlog_patch_source() {
  local src_dir="$1"
  node - "$src_dir" <<'NODEPATCH'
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
  authSrc = authSrc.replace(
    imp,
    `${imp}\nconst steamConfigured = Boolean(process.env.NEXTAUTH_STEAM_SECRET);`
  );
  authSrc = authSrc.replace(
    /([ \t]*)\/\/\s*Steam provider \(authjs-steam-provider\)\r?\n([ \t]*)SteamProvider\(([^]*?\}\),)/m,
    (_m, _cInd, ind, inner) =>
      `${ind}...(steamConfigured ? [SteamProvider(${inner.replace(/\}\),$/, "})] : []),")}`
  );
  fs.writeFileSync(authPath, authSrc, "utf8");
}
NODEPATCH
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "GameHub Backlog requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving GameHub Backlog upstream source"
TARGET_VERSION="$(gamehub_backlog_resolve_commit)" || {
  msg_error "Failed to resolve GameHub Backlog commit from GitHub"
  exit 1
}
msg_ok "Resolved GameHub Backlog (${TARGET_VERSION})"

msg_info "Building GameHub Backlog (${TARGET_VERSION})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/goncalojbsousa/gamehub-backlog/archive/${TARGET_VERSION}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download GameHub Backlog archive"
  exit 1
}
mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/staged-deps"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

cat <<'EOF' >"${BUILD_TMP}/staged-deps/package.json"
{
  "name": "gamehub-backlog-staged-deps",
  "version": "0.1.0",
  "private": true,
  "dependencies": {
    "nodemailer": "^7.0.7"
  }
}
EOF

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export npm_config_cache="${BUILD_TMP}/npm-cache"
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

  cd "${BUILD_TMP}/src"
  gamehub_backlog_patch_source "${BUILD_TMP}/src"
  $STD npm ci --no-audit --no-fund --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD npm install --no-audit --no-fund --prefix "${BUILD_TMP}/staged-deps" --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD npm run build
)

server_js="$(find "${BUILD_TMP}/src/.next/standalone" -name 'server.js' -type f | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
if [[ -z "$server_js" || ! -f "$server_js" ]]; then
  msg_error "GameHub Backlog build did not produce Next.js standalone server.js"
  exit 1
fi
standalone_root="$(cd "$(dirname -- "$server_js")" && pwd -P)"

RELEASE_DIR="${GAMEHUB_BACKLOG_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/app" "${RELEASE_DIR}.staging/share/gamehub-backlog/prisma"
cp -aL "${standalone_root}/." "${RELEASE_DIR}.staging/app/"
cp -aL "${BUILD_TMP}/src/.next/static" "${RELEASE_DIR}.staging/app/.next/static"
cp -aL "${BUILD_TMP}/src/public" "${RELEASE_DIR}.staging/app/public"
rm -rf "${RELEASE_DIR}.staging/app/.next/cache"
mkdir -p "${RELEASE_DIR}.staging/app/node_modules"
for mod in "${BUILD_TMP}/staged-deps/node_modules"/*; do
  [[ -e "$mod" ]] || continue
  base="$(basename -- "$mod")"
  if [[ ! -e "${RELEASE_DIR}.staging/app/node_modules/${base}" ]]; then
    cp -aL "$mod" "${RELEASE_DIR}.staging/app/node_modules/${base}"
  fi
done
if [[ -d "${BUILD_TMP}/src/node_modules/prisma" ]]; then
  cp -aL "${BUILD_TMP}/src/node_modules/prisma" "${RELEASE_DIR}.staging/app/node_modules/prisma"
fi
mkdir -p "${RELEASE_DIR}.staging/app/node_modules/@prisma"
for entry in "${BUILD_TMP}/src/node_modules/@prisma"/*; do
  [[ -e "$entry" ]] || continue
  case "$(basename -- "$entry")" in
  client) continue ;;
  *) cp -aL "$entry" "${RELEASE_DIR}.staging/app/node_modules/@prisma/" ;;
  esac
done
cp -f "${BUILD_TMP}/src/prisma/schema.prisma" "${RELEASE_DIR}.staging/share/gamehub-backlog/prisma/schema.prisma"
cp -aL "${BUILD_TMP}/src/prisma/migrations" "${RELEASE_DIR}.staging/share/gamehub-backlog/prisma/migrations"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$GAMEHUB_BACKLOG_CURRENT_LINK"
msg_ok "Built GameHub Backlog (${TARGET_VERSION})"

msg_info "Installing native GameHub Backlog launcher"
_launcher_tmp="$(mktemp "${GAMEHUB_BACKLOG_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

GAMEHUB_BACKLOG_DIR="/opt/gamehub-backlog"
GAMEHUB_BACKLOG_CURRENT="${GAMEHUB_BACKLOG_DIR}/current"
GAMEHUB_BACKLOG_NODE="${GAMEHUB_BACKLOG_NODE:-node}"

case "${1:-}" in
-h | --help)
  printf 'Usage: gamehub-backlog [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${GAMEHUB_BACKLOG_DIR}/.installed_version" ]]; then
    printf 'gamehub-backlog %s\n' "$(cat "${GAMEHUB_BACKLOG_DIR}/.installed_version")"
  else
    printf 'gamehub-backlog unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'gamehub-backlog: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

for var in DATABASE_URL AUTH_SECRET AUTH_SALT IGDB_CLIENT IGDB_CLIENT_SECRET; do
  if [[ -z "${!var:-}" ]]; then
    printf 'gamehub-backlog: error: %s is required\n' "$var" >&2
    exit 1
  fi
done

export HOSTNAME="${HOSTNAME:-127.0.0.1}"
export PORT="${PORT:-18048}"
export NODE_ENV="${NODE_ENV:-production}"
export IGDB_API_URL="${IGDB_API_URL:-https://api.igdb.com/}"

cd "${GAMEHUB_BACKLOG_CURRENT}/app"
exec "$GAMEHUB_BACKLOG_NODE" server.js
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$GAMEHUB_BACKLOG_LAUNCHER"
msg_ok "Installed native GameHub Backlog launcher"

msg_info "Seeding GameHub Backlog service environment and PostgreSQL database"
gamehub_backlog_seed_env
gamehub_backlog_write_creds

msg_info "Running GameHub Backlog Prisma migrations"
if ! gamehub_backlog_run_migrate; then
  msg_error "GameHub Backlog prisma migrate deploy failed"
  exit 1
fi
msg_ok "Applied GameHub Backlog Prisma migrations"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/gamehub-backlog.service
[Unit]
Description=GameHub Backlog Tracker (Next.js)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${GAMEHUB_BACKLOG_ENV_FILE}
ExecStart=${GAMEHUB_BACKLOG_LAUNCHER}
WorkingDirectory=${GAMEHUB_BACKLOG_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${GAMEHUB_BACKLOG_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q gamehub-backlog
systemctl restart gamehub-backlog
msg_ok "Created Service"

msg_info "Waiting for GameHub Backlog health probe"
if ! gamehub_backlog_wait_for_health; then
  msg_error "GameHub Backlog did not pass health probe on $(gamehub_backlog_probe_host "$(gamehub_backlog_env_host)"):$(gamehub_backlog_env_port)"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$GAMEHUB_BACKLOG_VERSION_FILE"
msg_ok "GameHub Backlog health probe passed"

motd_ssh
customize
cleanup_lxc
