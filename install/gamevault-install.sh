#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Phalcode/gamevault-backend

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# GameVault (Phalcode/gamevault-backend) NestJS backend built natively from
# GitHub release source with Node.js 24, pnpm, p7zip-full, and local PostgreSQL 16.
GAMEVAULT_VERSION="${GAMEVAULT_VERSION:-latest}"
GAMEVAULT_PORT="${GAMEVAULT_PORT:-18024}"

GAMEVAULT_BASE_DIR="/opt/gamevault"
GAMEVAULT_RELEASES_DIR="${GAMEVAULT_BASE_DIR}/releases"
GAMEVAULT_CURRENT_LINK="${GAMEVAULT_BASE_DIR}/current"
GAMEVAULT_VAR_DIR="${GAMEVAULT_BASE_DIR}/var/gamevault"
GAMEVAULT_ENV_FILE="${GAMEVAULT_BASE_DIR}/gamevault.env"
GAMEVAULT_DB_CREDS_FILE="/root/gamevault-db-credentials.txt"
GAMEVAULT_VERSION_FILE="${GAMEVAULT_BASE_DIR}/.installed_version"
GAMEVAULT_LAUNCHER="/usr/local/bin/gamevault"

case "$GAMEVAULT_PORT" in
*[!0-9]* | '')
  msg_error "Invalid GAMEVAULT_PORT value: $GAMEVAULT_PORT"
  exit 1
  ;;
*)
  ;;
esac
if ((GAMEVAULT_PORT < 1 || GAMEVAULT_PORT > 65535)); then
  msg_error "GAMEVAULT_PORT out of range (1-65535): $GAMEVAULT_PORT"
  exit 1
fi
if [[ "$GAMEVAULT_VERSION" != "latest" && (! "$GAMEVAULT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GAMEVAULT_VERSION" == *".."*) ]]; then
  msg_error "Invalid GAMEVAULT_VERSION value: $GAMEVAULT_VERSION"
  exit 1
fi

gamevault_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GAMEVAULT_ENV_FILE" 2>/dev/null | tail -n 1
}

gamevault_env_port() {
  local port=""
  if [[ -s "$GAMEVAULT_ENV_FILE" ]]; then
    port="$(gamevault_env_value SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GAMEVAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GAMEVAULT_PORT"
  fi
  printf '%s\n' "$port"
}

gamevault_wait_for_health() {
  local port deadline code
  port="$(gamevault_env_port)"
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

gamevault_resolve_tag() {
  if [[ "$GAMEVAULT_VERSION" != "latest" ]]; then
    printf '%s\n' "$GAMEVAULT_VERSION"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/Phalcode/gamevault-backend/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  openssl \
  p7zip-full \
  python3
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Node.js 24 and pnpm"
NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "GameVault requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving GameVault upstream release"
RELEASE_TAG="$(gamevault_resolve_tag)" || {
  msg_error "Failed to resolve latest Phalcode/gamevault-backend release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved GameVault (${RELEASE_TAG})"

msg_info "Building GameVault (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/Phalcode/gamevault-backend/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download GameVault archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/prod"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  cd "${BUILD_TMP}/src"
  $STD pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
  $STD pnpm run build
  cp -f package.json pnpm-lock.yaml "${BUILD_TMP}/prod/"
  if [[ -f pnpm-workspace.yaml ]]; then
    cp -f pnpm-workspace.yaml "${BUILD_TMP}/prod/"
  fi
  cd "${BUILD_TMP}/prod"
  $STD pnpm install --prod --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
)

if [[ ! -f "${BUILD_TMP}/src/dist/src/main.js" ]]; then
  msg_error "GameVault build did not produce dist/src/main.js"
  exit 1
fi

RELEASE_DIR="${GAMEVAULT_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging"
cp -a "${BUILD_TMP}/src/dist" "${BUILD_TMP}/src/package.json" "${BUILD_TMP}/prod/node_modules" "${RELEASE_DIR}.staging/"
if [[ -f "${RELEASE_DIR}.staging/dist/src/modules/database/database.service.js" ]]; then
  node - "${RELEASE_DIR}.staging/dist/src/modules/database/database.service.js" <<'NODEPATCH'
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
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$GAMEVAULT_CURRENT_LINK"
msg_ok "Built GameVault (${RELEASE_TAG})"

msg_info "Installing native GameVault launcher"
_launcher_tmp="$(mktemp "${GAMEVAULT_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

GAMEVAULT_BASE_DIR="/opt/gamevault"
GAMEVAULT_CURRENT="${GAMEVAULT_BASE_DIR}/current"
GAMEVAULT_NODE="${GAMEVAULT_NODE:-node}"
GAMEVAULT_NODE_MAJOR="24"
GAMEVAULT_VAR_DEFAULT="${GAMEVAULT_BASE_DIR}/var/gamevault"

case "${1:-}" in
-h | --help)
  printf 'Usage: gamevault [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${GAMEVAULT_BASE_DIR}/.installed_version" ]]; then
    printf 'gamevault %s\n' "$(cat "${GAMEVAULT_BASE_DIR}/.installed_version")"
  else
    printf 'gamevault unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'gamevault: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

node_ver="$("$GAMEVAULT_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${GAMEVAULT_NODE_MAJOR}".* ]]; then
  printf 'gamevault: error: requires Node %s.x; found %s\n' "$GAMEVAULT_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

export DB_SYSTEM="${DB_SYSTEM:-SQLITE}"
export SERVER_PORT="${SERVER_PORT:-18024}"
export NODE_ENV="${NODE_ENV:-production}"
export VOLUMES_CONFIG="${VOLUMES_CONFIG:-${GAMEVAULT_VAR_DEFAULT}/config}"
export VOLUMES_FILES="${VOLUMES_FILES:-${GAMEVAULT_VAR_DEFAULT}/files}"
export VOLUMES_MEDIA="${VOLUMES_MEDIA:-${GAMEVAULT_VAR_DEFAULT}/media}"
export VOLUMES_LOGS="${VOLUMES_LOGS:-${GAMEVAULT_VAR_DEFAULT}/logs}"
export VOLUMES_SQLITEDB="${VOLUMES_SQLITEDB:-${GAMEVAULT_VAR_DEFAULT}/db}"
export VOLUMES_PLUGINS="${VOLUMES_PLUGINS:-${GAMEVAULT_VAR_DEFAULT}/plugins}"
export VOLUMES_SAVEFILES="${VOLUMES_SAVEFILES:-${GAMEVAULT_VAR_DEFAULT}/savefiles}"

cd "$GAMEVAULT_CURRENT"
exec "$GAMEVAULT_NODE" dist/src/main.js
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$GAMEVAULT_LAUNCHER"
msg_ok "Installed native GameVault launcher"

msg_info "Creating GameVault data directory"
mkdir -p "$GAMEVAULT_VAR_DIR"/{config,files,media,logs,db,plugins,savefiles}
chmod 700 "$GAMEVAULT_VAR_DIR" "$GAMEVAULT_VAR_DIR"/{config,files,media,logs,db,plugins,savefiles}
msg_ok "Created data directory"

msg_info "Seeding GameVault service environment"
if [[ -s "$GAMEVAULT_ENV_FILE" ]]; then
  msg_info "Existing ${GAMEVAULT_ENV_FILE} preserved; secrets not regenerated"
else
  gamevault_auth_seed="$(openssl rand -hex 32)"
  gamevault_db_password="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$GAMEVAULT_DB_CREDS_FILE"
  )
  PG_DB_NAME="gamevault" PG_DB_USER="gamevault" PG_DB_PASS="$gamevault_db_password" PG_DB_CREDS_FILE="$GAMEVAULT_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$GAMEVAULT_DB_CREDS_FILE"
  (
    umask 077
    {
      printf 'AUTH_SEED=%s\n' "$gamevault_auth_seed"
      printf 'DB_SYSTEM=POSTGRESQL\n'
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_USERNAME=gamevault\n'
      printf 'DB_PASSWORD=%s\n' "$gamevault_db_password"
      printf 'DB_DATABASE=gamevault\n'
      printf 'SERVER_PORT=%s\n' "$GAMEVAULT_PORT"
      printf 'NODE_ENV=production\n'
      printf 'VOLUMES_CONFIG=%s/config\n' "$GAMEVAULT_VAR_DIR"
      printf 'VOLUMES_FILES=%s/files\n' "$GAMEVAULT_VAR_DIR"
      printf 'VOLUMES_MEDIA=%s/media\n' "$GAMEVAULT_VAR_DIR"
      printf 'VOLUMES_LOGS=%s/logs\n' "$GAMEVAULT_VAR_DIR"
      printf 'VOLUMES_SQLITEDB=%s/db\n' "$GAMEVAULT_VAR_DIR"
      printf 'VOLUMES_PLUGINS=%s/plugins\n' "$GAMEVAULT_VAR_DIR"
      printf 'VOLUMES_SAVEFILES=%s/savefiles\n' "$GAMEVAULT_VAR_DIR"
      printf 'ANALYTICS_ENABLED=false\n'
    } >"$GAMEVAULT_ENV_FILE"
  )
  unset gamevault_auth_seed gamevault_db_password
  msg_ok "Generated GameVault secrets into ${GAMEVAULT_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$GAMEVAULT_ENV_FILE"

if [[ ! -s "$GAMEVAULT_DB_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$GAMEVAULT_DB_CREDS_FILE"
  )
fi
if ! grep -q '^AUTH_SEED=' "$GAMEVAULT_DB_CREDS_FILE" 2>/dev/null; then
  (
    umask 077
    printf 'AUTH_SEED=%s\n' "$(gamevault_env_value AUTH_SEED)" >>"$GAMEVAULT_DB_CREDS_FILE"
  )
fi
chmod 600 "$GAMEVAULT_DB_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/gamevault.service
[Unit]
Description=GameVault self-hosted game library server
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${GAMEVAULT_ENV_FILE}
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/postgresql/16/bin
ExecStart=${GAMEVAULT_LAUNCHER}
WorkingDirectory=${GAMEVAULT_VAR_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${GAMEVAULT_VAR_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q gamevault
systemctl restart gamevault
msg_ok "Created Service"

msg_info "Waiting for GameVault health probe"
if ! gamevault_wait_for_health; then
  msg_error "GameVault did not pass the /api/status probe within 120 seconds on port $(gamevault_env_port)"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$GAMEVAULT_VERSION_FILE"
msg_ok "GameVault health probe passed"

motd_ssh
customize
cleanup_lxc
