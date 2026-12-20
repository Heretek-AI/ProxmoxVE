#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/calcom/cal.com

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Cal.com (calcom/cal.com) scheduling platform built natively from GitHub
# release source using Yarn 4 + Node.js 24 (Next.js standalone) with local
# PostgreSQL 16.
CAL_COM_VERSION="${CAL_COM_VERSION:-latest}"
CAL_COM_PORT="${CAL_COM_PORT:-18020}"
CAL_COM_HOSTNAME="${CAL_COM_HOSTNAME:-${var_cal_com_hostname:-}}"
CAL_COM_WEBAPP_URL="${CAL_COM_WEBAPP_URL:-}"

CAL_COM_BASE_DIR="/opt/cal-com"
CAL_COM_RELEASES_DIR="${CAL_COM_BASE_DIR}/releases"
CAL_COM_CURRENT_LINK="${CAL_COM_BASE_DIR}/current"
CAL_COM_ENV_FILE="${CAL_COM_BASE_DIR}/cal-com.env"
CAL_COM_CREDS_FILE="/root/cal-com-credentials.txt"
CAL_COM_VERSION_FILE="${CAL_COM_BASE_DIR}/.installed_version"
CAL_COM_LAUNCHER="/usr/local/bin/cal-com"

case "$CAL_COM_PORT" in
*[!0-9]* | '')
  msg_error "Invalid CAL_COM_PORT value: $CAL_COM_PORT"
  exit 1
  ;;
*)
  ;;
esac
if ((CAL_COM_PORT < 1 || CAL_COM_PORT > 65535)); then
  msg_error "CAL_COM_PORT out of range (1-65535): $CAL_COM_PORT"
  exit 1
fi
if [[ -n "$CAL_COM_HOSTNAME" && ! "$CAL_COM_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
  msg_error "Invalid CAL_COM_HOSTNAME value: $CAL_COM_HOSTNAME"
  exit 1
fi
if [[ -z "$CAL_COM_WEBAPP_URL" ]]; then
  if [[ -n "$CAL_COM_HOSTNAME" ]]; then
    CAL_COM_WEBAPP_URL="https://${CAL_COM_HOSTNAME}"
  else
    CAL_COM_WEBAPP_URL="http://127.0.0.1:${CAL_COM_PORT}"
  fi
fi
if [[ ! "$CAL_COM_WEBAPP_URL" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid CAL_COM_WEBAPP_URL value: $CAL_COM_WEBAPP_URL"
  exit 1
fi
if [[ "$CAL_COM_VERSION" != "latest" && (! "$CAL_COM_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$CAL_COM_VERSION" == *".."*) ]]; then
  msg_error "Invalid CAL_COM_VERSION value: $CAL_COM_VERSION"
  exit 1
fi

cal_com_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CAL_COM_ENV_FILE" 2>/dev/null | tail -n 1
}

cal_com_env_port() {
  local port=""
  if [[ -s "$CAL_COM_ENV_FILE" ]]; then
    port="$(cal_com_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$CAL_COM_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$CAL_COM_PORT"
  fi
  printf '%s\n' "$port"
}

cal_com_wait_for_login() {
  local port deadline code
  port="$(cal_com_env_port)"
  deadline=$((SECONDS + 240))
  while ((SECONDS < deadline)); do
    code="$(curl -sL --max-redirs 5 -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/auth/login" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

cal_com_run_migrate() {
  local prisma_cli="${CAL_COM_CURRENT_LINK}/app/node_modules/prisma/build/index.js"
  local schema="${CAL_COM_CURRENT_LINK}/share/cal-com/prisma/schema.prisma"
  [[ -s "$prisma_cli" ]] || {
    msg_error "Prisma CLI not found at ${prisma_cli}"
    return 1
  }
  [[ -s "$schema" ]] || {
    msg_error "Prisma schema not found at ${schema}"
    return 1
  }
  (
    set -a
    # shellcheck source=/dev/null
    source "$CAL_COM_ENV_FILE"
    set +a
    node "$prisma_cli" migrate deploy --schema "$schema"
  )
}

cal_com_resolve_tag() {
  if [[ "$CAL_COM_VERSION" != "latest" ]]; then
    printf 'v%s\n' "${CAL_COM_VERSION#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/calcom/cal.com/releases/latest")" || return 1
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
  python3
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Cal.com requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving Cal.com upstream release"
RELEASE_TAG="$(cal_com_resolve_tag)" || {
  msg_error "Failed to resolve latest calcom/cal.com release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved Cal.com (${RELEASE_TAG})"

msg_info "Building Cal.com (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/calcom/cal.com/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Cal.com archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  cd "${BUILD_TMP}/src"
  yarn_release="$(find .yarn/releases -maxdepth 1 -name 'yarn-*.cjs' -type f | head -n 1)"
  [[ -n "$yarn_release" ]] || {
    msg_error "Bundled Yarn release missing under .yarn/releases"
    exit 1
  }
  rm -rf example-apps apps/api/v1 apps/api/package.json apps/api/index.js
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export NEXT_PUBLIC_WEBAPP_URL="http://NEXT_PUBLIC_WEBAPP_URL_PLACEHOLDER"
  export DATABASE_URL="postgresql://postgres:postgres@localhost:5432/calendso"
  export DATABASE_DIRECT_URL="postgresql://postgres:postgres@localhost:5432/calendso"
  export NEXTAUTH_SECRET="secret"
  export CALENDSO_ENCRYPTION_KEY="secret"
  export BUILD_STANDALONE="true"
  export NODE_OPTIONS="--max-old-space-size=6144"
  export CALCOM_TELEMETRY_DISABLED="1"
  export NEXT_TELEMETRY_DISABLED="1"
  export TURBO_TELEMETRY_DISABLED="1"

  $STD node "$yarn_release" config set httpTimeout 1200000
  $STD node "$yarn_release" install --no-immutable
  if [[ -f packages/embeds/embed-core/package.json ]]; then
    sed -i 's|npx rimraf dist|rm -rf dist|g; s|npx shx cp -r ../../../apps/web/public/embed ./dist/|cp -r ../../../apps/web/public/embed ./dist/|g' \
      packages/embeds/embed-core/package.json
  fi
  $STD node "$yarn_release" workspace @calcom/trpc run build
  $STD node "$yarn_release" --cwd packages/embeds/embed-core workspace @calcom/embed-core run build
  $STD node "$yarn_release" --cwd apps/web workspace @calcom/web run copy-app-store-static
  if [[ -f apps/web/next.config.ts ]]; then
    node -e 'const fs=require("fs");const p="apps/web/next.config.ts";const b=process.cwd();let s=fs.readFileSync(p,"utf8");s=s.replace("turbopack: {},",`turbopack: { root: ${JSON.stringify(b)} },`);fs.writeFileSync(p,s,"utf8");'
  fi
  $STD node "$yarn_release" --cwd apps/web workspace @calcom/web run build
)

server_js="$(find "${BUILD_TMP}/src/apps/web/.next/standalone" -path '*/apps/web/server.js' -type f | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
if [[ -z "$server_js" || ! -f "$server_js" ]]; then
  msg_error "Cal.com build did not produce Next.js standalone apps/web/server.js"
  exit 1
fi
standalone_root="$(cd "$(dirname -- "$server_js")/../.." && pwd -P)"

RELEASE_DIR="${CAL_COM_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/app" "${RELEASE_DIR}.staging/share/cal-com/prisma"
cp -aL "${standalone_root}/." "${RELEASE_DIR}.staging/app/"
cp -aL "${BUILD_TMP}/src/apps/web/.next/static" "${RELEASE_DIR}.staging/app/apps/web/.next/static"
cp -aL "${BUILD_TMP}/src/apps/web/public" "${RELEASE_DIR}.staging/app/apps/web/public"
rm -rf "${RELEASE_DIR}.staging/app/apps/web/.next/cache"
if [[ -d "${BUILD_TMP}/src/node_modules/prisma" ]]; then
  cp -aL "${BUILD_TMP}/src/node_modules/prisma" "${RELEASE_DIR}.staging/app/node_modules/prisma"
fi
mkdir -p "${RELEASE_DIR}.staging/app/node_modules/@prisma"
for entry in "${BUILD_TMP}/src/node_modules/@prisma"/*; do
  [[ -e "$entry" ]] || continue
  case "$(basename -- "$entry")" in
  client | adapter-pg | extension-accelerate) continue ;;
  *) cp -aL "$entry" "${RELEASE_DIR}.staging/app/node_modules/@prisma/" ;;
  esac
done
cp -f "${BUILD_TMP}/src/packages/prisma/schema.prisma" "${RELEASE_DIR}.staging/share/cal-com/prisma/schema.prisma"
cp -aL "${BUILD_TMP}/src/packages/prisma/migrations" "${RELEASE_DIR}.staging/share/cal-com/prisma/migrations"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$CAL_COM_CURRENT_LINK"
msg_ok "Built Cal.com (${RELEASE_TAG})"

msg_info "Installing native Cal.com launcher"
_launcher_tmp="$(mktemp "${CAL_COM_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

CAL_COM_BASE_DIR="/opt/cal-com"
CAL_COM_CURRENT="${CAL_COM_BASE_DIR}/current"
CAL_COM_APP="${CAL_COM_CURRENT}/app"
CAL_COM_NODE="${CAL_COM_NODE:-node}"
BUILT_WEBAPP_URL="http://NEXT_PUBLIC_WEBAPP_URL_PLACEHOLDER"

case "${1:-}" in
-h | --help)
  printf 'Usage: cal-com [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${CAL_COM_BASE_DIR}/.installed_version" ]]; then
    printf 'cal-com %s\n' "$(cat "${CAL_COM_BASE_DIR}/.installed_version")"
  else
    printf 'cal-com unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'cal-com: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

missing=0
for var in DATABASE_URL NEXTAUTH_SECRET CALENDSO_ENCRYPTION_KEY; do
  if [[ -z "${!var:-}" ]]; then
    printf 'cal-com: %s is not set\n' "$var" >&2
    missing=1
  fi
done
if ((missing)); then
  exit 1
fi

if ! CALENDSO_ENCRYPTION_KEY="$CALENDSO_ENCRYPTION_KEY" "$CAL_COM_NODE" -e 'process.exitCode = Buffer.from(process.env.CALENDSO_ENCRYPTION_KEY || "", "latin1").length === 32 ? 0 : 1'; then
  printf 'cal-com: CALENDSO_ENCRYPTION_KEY must be exactly 32 bytes (Latin-1)\n' >&2
  exit 1
fi

export DATABASE_DIRECT_URL="${DATABASE_DIRECT_URL:-$DATABASE_URL}"
export NEXT_PUBLIC_WEBAPP_URL="${NEXT_PUBLIC_WEBAPP_URL:-http://127.0.0.1:18020}"
export NEXTAUTH_URL="${NEXTAUTH_URL:-$NEXT_PUBLIC_WEBAPP_URL}"
export HOSTNAME="${HOSTNAME:-127.0.0.1}"
export PORT="${PORT:-18020}"
export NODE_ENV="${NODE_ENV:-production}"

if [[ "$NEXT_PUBLIC_WEBAPP_URL" != "$BUILT_WEBAPP_URL" ]]; then
  sed_replacement="${NEXT_PUBLIC_WEBAPP_URL//&/\\&}"
  while IFS= read -r -d '' file; do
    sed -i -e "s|$BUILT_WEBAPP_URL|$sed_replacement|g" "$file"
  done < <(grep -rlZ -F -- "$BUILT_WEBAPP_URL" \
    "${CAL_COM_APP}/apps/web/.next" \
    "${CAL_COM_APP}/apps/web/public" 2>/dev/null || true)
fi

cd "${CAL_COM_APP}/apps/web"
exec "$CAL_COM_NODE" server.js
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$CAL_COM_LAUNCHER"
msg_ok "Installed native Cal.com launcher"

msg_info "Seeding Cal.com service environment and PostgreSQL database"
if [[ -s "$CAL_COM_ENV_FILE" ]]; then
  msg_info "Existing ${CAL_COM_ENV_FILE} preserved; secrets not regenerated"
else
  cal_com_db_password="$(openssl rand -hex 32)"
  cal_com_nextauth_secret="$(openssl rand -base64 32)"
  cal_com_encryption_key="$(openssl rand -base64 24)"
  if [[ ${#cal_com_encryption_key} -ne 32 ]]; then
    msg_error "Generated CALENDSO_ENCRYPTION_KEY is not 32 characters"
    exit 1
  fi
  (
    umask 077
    : >"$CAL_COM_CREDS_FILE"
  )
  PG_DB_NAME="calcom" PG_DB_USER="calcom" PG_DB_PASS="$cal_com_db_password" PG_DB_CREDS_FILE="$CAL_COM_CREDS_FILE" setup_postgresql_db
  chmod 600 "$CAL_COM_CREDS_FILE"
  cal_com_database_url="postgresql://calcom:${cal_com_db_password}@127.0.0.1:5432/calcom"
  (
    umask 077
    {
      printf 'DATABASE_URL=%s\n' "$cal_com_database_url"
      printf 'DATABASE_DIRECT_URL=%s\n' "$cal_com_database_url"
      printf 'NEXTAUTH_SECRET=%s\n' "$cal_com_nextauth_secret"
      printf 'CALENDSO_ENCRYPTION_KEY=%s\n' "$cal_com_encryption_key"
      printf 'NEXT_PUBLIC_WEBAPP_URL=%s\n' "$CAL_COM_WEBAPP_URL"
      printf 'HOSTNAME=127.0.0.1\n'
      printf 'PORT=%s\n' "$CAL_COM_PORT"
      printf 'NODE_ENV=production\n'
    } >"$CAL_COM_ENV_FILE"
  )
  unset cal_com_db_password cal_com_nextauth_secret cal_com_encryption_key cal_com_database_url
  msg_ok "Generated Cal.com secrets into ${CAL_COM_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CAL_COM_ENV_FILE"

if [[ ! -s "$CAL_COM_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$CAL_COM_CREDS_FILE"
  )
fi
if ! grep -q '^NEXTAUTH_SECRET=' "$CAL_COM_CREDS_FILE" 2>/dev/null; then
  ops_nextauth_secret="$(cal_com_env_value NEXTAUTH_SECRET)"
  ops_encryption_key="$(cal_com_env_value CALENDSO_ENCRYPTION_KEY)"
  ops_webapp_url="$(cal_com_env_value NEXT_PUBLIC_WEBAPP_URL)"
  (
    umask 077
    {
      printf 'NEXT_PUBLIC_WEBAPP_URL=%s\n' "$ops_webapp_url"
      printf 'NEXTAUTH_SECRET=%s\n' "$ops_nextauth_secret"
      printf 'CALENDSO_ENCRYPTION_KEY=%s\n' "$ops_encryption_key"
    } >>"$CAL_COM_CREDS_FILE"
  )
  unset ops_nextauth_secret ops_encryption_key ops_webapp_url
fi
chmod 600 "$CAL_COM_CREDS_FILE"

msg_info "Running Cal.com Prisma migrations"
if ! cal_com_run_migrate; then
  msg_error "Cal.com prisma migrate deploy failed"
  exit 1
fi
msg_ok "Applied Cal.com Prisma migrations"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/cal-com.service
[Unit]
Description=Cal.com Scheduling Platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${CAL_COM_ENV_FILE}
ExecStart=${CAL_COM_LAUNCHER}
WorkingDirectory=${CAL_COM_BASE_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${CAL_COM_BASE_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q cal-com
systemctl restart cal-com
msg_ok "Created Service"

msg_info "Waiting for Cal.com login page probe"
if ! cal_com_wait_for_login; then
  msg_error "Cal.com did not become healthy on port $(cal_com_env_port) within 240 seconds"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$CAL_COM_VERSION_FILE"
msg_ok "Cal.com health probe passed"

motd_ssh
customize
cleanup_lxc
