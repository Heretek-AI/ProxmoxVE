#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/immich-power-tools/immich-power-tools

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Immich Power Tools (immich-power-tools/immich-power-tools) is a Next.js
# companion UI built natively from GitHub release source with Bun + Node.js 22.
IMMICH_POWER_TOOLS_VERSION="${IMMICH_POWER_TOOLS_VERSION:-latest}"
IMMICH_POWER_TOOLS_HOST="${IMMICH_POWER_TOOLS_HOST:-${var_immich_power_tools_host:-127.0.0.1}}"
IMMICH_POWER_TOOLS_PORT="${IMMICH_POWER_TOOLS_PORT:-${var_immich_power_tools_port:-18058}}"

IMMICH_POWER_TOOLS_DIR="/opt/immich-power-tools"
IMMICH_POWER_TOOLS_RELEASES_DIR="${IMMICH_POWER_TOOLS_DIR}/releases"
IMMICH_POWER_TOOLS_CURRENT_LINK="${IMMICH_POWER_TOOLS_DIR}/current"
IMMICH_POWER_TOOLS_STATE_DIR="${IMMICH_POWER_TOOLS_DIR}/var/immich-power-tools"
IMMICH_POWER_TOOLS_ENV_FILE="${IMMICH_POWER_TOOLS_DIR}/immich-power-tools.env"
IMMICH_POWER_TOOLS_SAMPLE_FILE="${IMMICH_POWER_TOOLS_DIR}/immich-power-tools.env.sample"
IMMICH_POWER_TOOLS_SAMPLE_SOURCE="${IMMICH_POWER_TOOLS_CURRENT_LINK}/share/immich-power-tools/.env.sample"
IMMICH_POWER_TOOLS_VERSION_FILE="${IMMICH_POWER_TOOLS_DIR}/.installed_version"
IMMICH_POWER_TOOLS_LAUNCHER="/usr/local/bin/immich-power-tools"

immich_power_tools_host_valid() {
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

immich_power_tools_port_valid() {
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

if ! immich_power_tools_port_valid IMMICH_POWER_TOOLS_PORT "$IMMICH_POWER_TOOLS_PORT"; then
  exit 1
fi
if ! immich_power_tools_host_valid "$IMMICH_POWER_TOOLS_HOST"; then
  msg_error "Invalid IMMICH_POWER_TOOLS_HOST value: $IMMICH_POWER_TOOLS_HOST"
  exit 1
fi
if [[ "$IMMICH_POWER_TOOLS_VERSION" != "latest" && (! "$IMMICH_POWER_TOOLS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$IMMICH_POWER_TOOLS_VERSION" == *".."*) ]]; then
  msg_error "Invalid IMMICH_POWER_TOOLS_VERSION value: $IMMICH_POWER_TOOLS_VERSION"
  exit 1
fi

immich_power_tools_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$IMMICH_POWER_TOOLS_ENV_FILE" 2>/dev/null | tail -n 1
}

immich_power_tools_env_host() {
  local host=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    host="$(immich_power_tools_env_value IMMICH_POWER_TOOLS_HOSTNAME)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$IMMICH_POWER_TOOLS_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

immich_power_tools_env_port() {
  local port=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    port="$(immich_power_tools_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$IMMICH_POWER_TOOLS_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$IMMICH_POWER_TOOLS_PORT"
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
  probe_host="$(immich_power_tools_probe_host "$(immich_power_tools_env_host)")"
  port="$(immich_power_tools_env_port)"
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

immich_power_tools_seed_sample() {
  if [[ -e "$IMMICH_POWER_TOOLS_SAMPLE_FILE" ]]; then
    return 0
  fi
  if [[ -s "$IMMICH_POWER_TOOLS_SAMPLE_SOURCE" ]]; then
    install -m 600 "$IMMICH_POWER_TOOLS_SAMPLE_SOURCE" "$IMMICH_POWER_TOOLS_SAMPLE_FILE"
  fi
}

immich_power_tools_ensure_env() {
  local jwt_secret="$1"
  mkdir -p "$IMMICH_POWER_TOOLS_STATE_DIR"
  chmod 700 "$IMMICH_POWER_TOOLS_STATE_DIR"
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    chmod 600 "$IMMICH_POWER_TOOLS_ENV_FILE"
    return 0
  fi
  if [[ -z "$jwt_secret" ]]; then
    return 1
  fi
  (
    umask 077
    {
      printf '# Immich Power Tools service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart immich-power-tools\n'
      printf 'IMMICH_URL=http://127.0.0.1:2283\n'
      printf 'IMMICH_API_KEY=\n'
      printf 'DB_USERNAME=replace-with-immich-db-username\n'
      printf 'DB_PASSWORD=replace-with-immich-db-password\n'
      printf 'DB_HOST=replace-with-immich-db-host\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_DATABASE_NAME=immich\n'
      printf 'JWT_SECRET=%s\n' "$jwt_secret"
      printf 'IMMICH_POWER_TOOLS_HOSTNAME=%s\n' "$IMMICH_POWER_TOOLS_HOST"
      printf 'PORT=%s\n' "$IMMICH_POWER_TOOLS_PORT"
      printf 'IMMICH_POWER_TOOLS_VAR=%s\n' "${IMMICH_POWER_TOOLS_DIR}/var"
      printf 'APP_DB_PATH=%s\n' "${IMMICH_POWER_TOOLS_STATE_DIR}/app.db"
      printf 'SECURE_COOKIE=false\n'
      printf 'NODE_ENV=production\n'
      printf 'NEXT_TELEMETRY_DISABLED=1\n'
    } >"$IMMICH_POWER_TOOLS_ENV_FILE"
  )
  chmod 600 "$IMMICH_POWER_TOOLS_ENV_FILE"
  return 0
}

immich_power_tools_resolve_tag() {
  if [[ "$IMMICH_POWER_TOOLS_VERSION" != "latest" ]]; then
    printf 'v%s\n' "${IMMICH_POWER_TOOLS_VERSION#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/immich-power-tools/immich-power-tools/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

immich_power_tools_patch_source() {
  local root="$1"
  node - "$root" <<'NODEPATCH'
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
  dbIdx = dbIdx.replace(
    'import * as schema from "./schema";',
    'import { pathToFileURL } from "url";\nimport * as schema from "./schema";'
  );
  dbIdx = dbIdx.replace(
    "createClient({ url: `file:${DB_PATH}` })",
    "createClient({ url: pathToFileURL(DB_PATH).href })"
  );
  fs.writeFileSync(dbIdxPath, dbIdx, "utf8");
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
  python3 \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 22 and Bun"
NODE_VERSION="22" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "22" ]]; then
  msg_error "Immich Power Tools requires Node 22.x (found: ${node_major:-none})"
  exit 1
fi
export BUN_INSTALL="/root/.bun"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash
ln -sf /root/.bun/bin/bun /usr/local/bin/bun
ln -sf /root/.bun/bin/bunx /usr/local/bin/bunx
msg_ok "Installed Node.js 22 and Bun"

msg_info "Resolving Immich Power Tools upstream release"
RELEASE_TAG="$(immich_power_tools_resolve_tag)" || {
  msg_error "Failed to resolve latest immich-power-tools release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved Immich Power Tools (${RELEASE_TAG})"

msg_info "Building Immich Power Tools (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/immich-power-tools/immich-power-tools/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Immich Power Tools archive"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export NEXT_TELEMETRY_DISABLED=1
  export BUN_INSTALL_CACHE_DIR="${BUILD_TMP}/.bun-cache"
  export VERSION="$TARGET_VERSION"
  cd "${BUILD_TMP}/src"
  immich_power_tools_patch_source "${BUILD_TMP}/src"
  $STD bun install --frozen-lockfile
  $STD npm run build
)

if [[ ! -f "${BUILD_TMP}/src/.next/standalone/server.js" ]]; then
  msg_error "Immich Power Tools build did not produce .next/standalone/server.js"
  exit 1
fi

RELEASE_DIR="${IMMICH_POWER_TOOLS_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/app" "${RELEASE_DIR}.staging/share/immich-power-tools"
cp -aL "${BUILD_TMP}/src/.next/standalone/." "${RELEASE_DIR}.staging/app/"
cp -aL "${BUILD_TMP}/src/.next/static" "${RELEASE_DIR}.staging/app/.next/static"
rm -rf "${RELEASE_DIR}.staging/app/.next/cache"
cp -aL "${BUILD_TMP}/src/public" "${RELEASE_DIR}.staging/app/public"
if [[ -d "${BUILD_TMP}/src/node_modules/@libsql" ]]; then
  cp -aL "${BUILD_TMP}/src/node_modules/@libsql" "${RELEASE_DIR}.staging/app/node_modules/@libsql"
fi
if [[ -d "${BUILD_TMP}/src/node_modules/libsql" ]]; then
  cp -aL "${BUILD_TMP}/src/node_modules/libsql" "${RELEASE_DIR}.staging/app/node_modules/libsql"
fi
if [[ -d "${BUILD_TMP}/src/src/db/migrations" ]]; then
  mkdir -p "${RELEASE_DIR}.staging/app/src/db"
  cp -aL "${BUILD_TMP}/src/src/db/migrations" "${RELEASE_DIR}.staging/app/src/db/migrations"
fi
find "${RELEASE_DIR}.staging/app" -name '*musl*' -exec rm -rf {} + 2>/dev/null || true
if [[ -f "${BUILD_TMP}/src/.env.sample" ]]; then
  cp -f "${BUILD_TMP}/src/.env.sample" "${RELEASE_DIR}.staging/share/immich-power-tools/.env.sample"
fi

rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$IMMICH_POWER_TOOLS_CURRENT_LINK"
msg_ok "Built Immich Power Tools (${RELEASE_TAG})"

msg_info "Installing native Immich Power Tools launcher"
_launcher_tmp="$(mktemp "${IMMICH_POWER_TOOLS_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

IMMICH_POWER_TOOLS_DIR="/opt/immich-power-tools"
IMMICH_POWER_TOOLS_CURRENT="${IMMICH_POWER_TOOLS_DIR}/current"
IMMICH_POWER_TOOLS_APP="${IMMICH_POWER_TOOLS_CURRENT}/app"
IMMICH_POWER_TOOLS_NODE="${IMMICH_POWER_TOOLS_NODE:-node}"
IMMICH_POWER_TOOLS_STATE_DEFAULT="${IMMICH_POWER_TOOLS_DIR}/var/immich-power-tools"

case "${1:-}" in
-h | --help)
  printf 'Usage: immich-power-tools [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${IMMICH_POWER_TOOLS_DIR}/.installed_version" ]]; then
    printf 'immich-power-tools %s\n' "$(cat "${IMMICH_POWER_TOOLS_DIR}/.installed_version")"
  else
    printf 'immich-power-tools unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'immich-power-tools: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

if [[ -z "${JWT_SECRET:-}" || "${JWT_SECRET}" == "jwt-secret" ]]; then
  printf 'immich-power-tools: error: non-default JWT_SECRET is required\n' >&2
  exit 1
fi

export APP_DB_PATH="${APP_DB_PATH:-${IMMICH_POWER_TOOLS_STATE_DEFAULT}/app.db}"
mkdir -p "$(dirname -- "$APP_DB_PATH")"
export HOSTNAME="${IMMICH_POWER_TOOLS_HOSTNAME:-127.0.0.1}"
export PORT="${PORT:-18058}"
export NODE_ENV="${NODE_ENV:-production}"
export NEXT_TELEMETRY_DISABLED=1

cd "$IMMICH_POWER_TOOLS_APP"
exec "$IMMICH_POWER_TOOLS_NODE" server.js
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$IMMICH_POWER_TOOLS_LAUNCHER"
msg_ok "Installed native Immich Power Tools launcher"

msg_info "Seeding Immich Power Tools environment"
immich_power_tools_seed_sample
if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
  immich_power_tools_ensure_env ""
  msg_info "Existing ${IMMICH_POWER_TOOLS_ENV_FILE} preserved; JWT_SECRET not regenerated"
else
  jwt_secret="$(openssl rand -base64 32)"
  immich_power_tools_ensure_env "$jwt_secret"
  unset jwt_secret
  msg_ok "Seeded ${IMMICH_POWER_TOOLS_ENV_FILE} with generated JWT_SECRET (mode 0600, never printed)"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/immich-power-tools.service
[Unit]
Description=Immich Power Tools Web Client (Next.js)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${IMMICH_POWER_TOOLS_ENV_FILE}
ExecStart=${IMMICH_POWER_TOOLS_LAUNCHER}
WorkingDirectory=${IMMICH_POWER_TOOLS_STATE_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ReadWritePaths=${IMMICH_POWER_TOOLS_STATE_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q immich-power-tools
systemctl restart immich-power-tools
msg_ok "Created Service"

msg_info "Waiting for Immich Power Tools health probe"
if ! immich_power_tools_wait_for_health; then
  msg_error "Immich Power Tools did not pass /api/health on $(immich_power_tools_probe_host "$(immich_power_tools_env_host)"):$(immich_power_tools_env_port)"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$IMMICH_POWER_TOOLS_VERSION_FILE"
msg_ok "Immich Power Tools health probe passed"

motd_ssh
customize
cleanup_lxc
