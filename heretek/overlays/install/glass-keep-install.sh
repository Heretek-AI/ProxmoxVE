#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/nikunjsingh93/react-glass-keep

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Glass Keep (nikunjsingh93/react-glass-keep) is a self-hosted Google Keep-style
# notes server (Vite/React frontend + Express/better-sqlite3 backend on one port).
# Built natively from GitHub release source on Node.js 24, patched to honour
# API_HOST (loopback 127.0.0.1:18065 default) and fail closed on weak JWT_SECRET.
GLASS_KEEP_VERSION="${GLASS_KEEP_VERSION:-latest}"
GLASS_KEEP_HOST="${GLASS_KEEP_HOST:-${var_glass_keep_host:-127.0.0.1}}"
GLASS_KEEP_PORT="${GLASS_KEEP_PORT:-${var_glass_keep_port:-18065}}"

GLASS_KEEP_DIR="/opt/glass-keep"
GLASS_KEEP_RELEASES_DIR="${GLASS_KEEP_DIR}/releases"
GLASS_KEEP_CURRENT_LINK="${GLASS_KEEP_DIR}/current"
GLASS_KEEP_STATE_DIR="${GLASS_KEEP_DIR}/state"
GLASS_KEEP_ENV_FILE="${GLASS_KEEP_DIR}/glass-keep.env"
GLASS_KEEP_CREDS_FILE="/root/glass-keep-credentials.txt"
GLASS_KEEP_VERSION_FILE="${GLASS_KEEP_DIR}/.installed_version"
GLASS_KEEP_LAUNCHER="/usr/local/bin/glass-keep"

glass_keep_host_valid() {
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

glass_keep_port_valid() {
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

if ! glass_keep_port_valid GLASS_KEEP_PORT "$GLASS_KEEP_PORT"; then
  exit 1
fi
if ! glass_keep_host_valid "$GLASS_KEEP_HOST"; then
  msg_error "Invalid GLASS_KEEP_HOST value: $GLASS_KEEP_HOST"
  exit 1
fi
if [[ "$GLASS_KEEP_VERSION" != "latest" && (! "$GLASS_KEEP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GLASS_KEEP_VERSION" == *".."*) ]]; then
  msg_error "Invalid GLASS_KEEP_VERSION value: $GLASS_KEEP_VERSION"
  exit 1
fi

glass_keep_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GLASS_KEEP_ENV_FILE" 2>/dev/null | tail -n 1
}

glass_keep_env_host() {
  local host=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    host="$(glass_keep_env_value API_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GLASS_KEEP_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

glass_keep_env_port() {
  local port=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    port="$(glass_keep_env_value API_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GLASS_KEEP_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GLASS_KEEP_PORT"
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
  probe_host="$(glass_keep_probe_host "$(glass_keep_env_host)")"
  port="$(glass_keep_env_port)"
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

glass_keep_write_creds_from_env() {
  if [[ -s "$GLASS_KEEP_CREDS_FILE" ]]; then
    chmod 600 "$GLASS_KEEP_CREDS_FILE"
    return 0
  fi
  local jwt_secret admin_username admin_password
  jwt_secret="$(glass_keep_env_value JWT_SECRET)"
  admin_username="$(glass_keep_env_value INITIAL_ADMIN_USERNAME)"
  admin_password="$(glass_keep_env_value INITIAL_ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# Glass Keep operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can sign tokens or administer this instance.\n'
      printf 'JWT_SECRET=%s\n' "$jwt_secret"
      printf 'INITIAL_ADMIN_USERNAME=%s\n' "$admin_username"
      printf 'INITIAL_ADMIN_PASSWORD=%s\n' "$admin_password"
    } >"$GLASS_KEEP_CREDS_FILE"
  )
  chmod 600 "$GLASS_KEEP_CREDS_FILE"
  unset jwt_secret admin_username admin_password
}

glass_keep_seed_env() {
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    chmod 600 "$GLASS_KEEP_ENV_FILE"
    glass_keep_write_creds_from_env
    return 0
  fi
  local jwt_secret admin_password
  jwt_secret="$(openssl rand -hex 32)"
  admin_password="$(openssl rand -hex 16)"
  mkdir -p "$GLASS_KEEP_DIR" "$GLASS_KEEP_STATE_DIR"
  chmod 700 "$GLASS_KEEP_DIR" "$GLASS_KEEP_STATE_DIR"
  (
    umask 077
    {
      printf '# Glass Keep service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart glass-keep\n'
      printf 'JWT_SECRET=%s\n' "$jwt_secret"
      printf 'INITIAL_ADMIN_USERNAME=admin\n'
      printf 'INITIAL_ADMIN_PASSWORD=%s\n' "$admin_password"
      printf 'ALLOW_REGISTRATION=false\n'
      printf 'DB_FILE=%s/notes.db\n' "$GLASS_KEEP_STATE_DIR"
      printf 'AI_CACHE_DIR=%s/ai-models\n' "$GLASS_KEEP_STATE_DIR"
      printf 'API_HOST=%s\n' "$GLASS_KEEP_HOST"
      printf 'API_PORT=%s\n' "$GLASS_KEEP_PORT"
      printf 'NODE_ENV=production\n'
    } >"$GLASS_KEEP_ENV_FILE"
  )
  chmod 600 "$GLASS_KEEP_ENV_FILE"
  unset jwt_secret admin_password
  glass_keep_write_creds_from_env
}

glass_keep_resolve_tag() {
  if [[ "$GLASS_KEEP_VERSION" != "latest" ]]; then
    printf 'v%s\n' "${GLASS_KEEP_VERSION#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/nikunjsingh93/react-glass-keep/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

glass_keep_patch_server() {
  local server_js="$1"
  node - "$server_js" <<'NODEPATCH'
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
  node --check "$server_js"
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

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Glass Keep requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving Glass Keep upstream release"
RELEASE_TAG="$(glass_keep_resolve_tag)" || {
  msg_error "Failed to resolve latest nikunjsingh93/react-glass-keep release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved Glass Keep (${RELEASE_TAG})"

msg_info "Building Glass Keep (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/nikunjsingh93/react-glass-keep/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Glass Keep archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export npm_config_cache="${BUILD_TMP}/npm-cache"
  cd "${BUILD_TMP}/src"
  $STD npm ci --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD npm run build
  $STD npm prune --omit=dev
  glass_keep_patch_server "${BUILD_TMP}/src/server/index.js"
)

if [[ ! -f "${BUILD_TMP}/src/server/index.js" ]] || [[ ! -f "${BUILD_TMP}/src/dist/index.html" ]]; then
  msg_error "Glass Keep build did not produce expected dist/index.html or server/index.js"
  exit 1
fi

RELEASE_DIR="${GLASS_KEEP_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging"
cp -a "${BUILD_TMP}/src/dist" "${BUILD_TMP}/src/server" "${BUILD_TMP}/src/package.json" "${BUILD_TMP}/src/package-lock.json" "${BUILD_TMP}/src/node_modules" "${RELEASE_DIR}.staging/"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$GLASS_KEEP_CURRENT_LINK"
msg_ok "Built Glass Keep (${RELEASE_TAG})"

msg_info "Installing native Glass Keep launcher"
_launcher_tmp="$(mktemp "${GLASS_KEEP_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

GLASS_KEEP_DIR="/opt/glass-keep"
GLASS_KEEP_CURRENT="${GLASS_KEEP_DIR}/current"
GLASS_KEEP_NODE="${GLASS_KEEP_NODE:-node}"
GLASS_KEEP_NODE_MAJOR="24"
GLASS_KEEP_STATE_DEFAULT="${GLASS_KEEP_DIR}/state"

case "${1:-}" in
-h | --help)
  printf 'Usage: glass-keep [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${GLASS_KEEP_DIR}/.installed_version" ]]; then
    printf 'glass-keep %s\n' "$(cat "${GLASS_KEEP_DIR}/.installed_version")"
  else
    printf 'glass-keep unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'glass-keep: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

node_ver="$("$GLASS_KEEP_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${GLASS_KEEP_NODE_MAJOR}".* ]]; then
  printf 'glass-keep: error: requires Node %s.x; found %s\n' "$GLASS_KEEP_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

if [[ -z "${JWT_SECRET:-}" || "${JWT_SECRET}" == "dev-secret-please-change" || ${#JWT_SECRET} -lt 16 ]]; then
  printf 'glass-keep: error: JWT_SECRET must be set (>= 16 chars) and non-default\n' >&2
  exit 1
fi

umask 077
export API_HOST="${API_HOST:-127.0.0.1}"
export API_PORT="${API_PORT:-18065}"
export NODE_ENV="${NODE_ENV:-production}"
export ALLOW_REGISTRATION="${ALLOW_REGISTRATION:-false}"
export DB_FILE="${DB_FILE:-${GLASS_KEEP_STATE_DEFAULT}/notes.db}"
export AI_CACHE_DIR="${AI_CACHE_DIR:-${GLASS_KEEP_STATE_DEFAULT}/ai-models}"
mkdir -p "$(dirname -- "$DB_FILE")" "$AI_CACHE_DIR"

cd "$GLASS_KEEP_CURRENT"
exec "$GLASS_KEEP_NODE" server/index.js
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$GLASS_KEEP_LAUNCHER"
msg_ok "Installed native Glass Keep launcher"

msg_info "Seeding Glass Keep service environment and credentials"
if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
  msg_info "Existing ${GLASS_KEEP_ENV_FILE} preserved; secrets not regenerated"
  glass_keep_seed_env
else
  glass_keep_seed_env
  msg_ok "Generated Glass Keep secrets into ${GLASS_KEEP_ENV_FILE} and ${GLASS_KEEP_CREDS_FILE} (mode 0600, never printed)"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/glass-keep.service
[Unit]
Description=Glass Keep Self-Hosted Notes Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${GLASS_KEEP_ENV_FILE}
ExecStart=${GLASS_KEEP_LAUNCHER}
WorkingDirectory=${GLASS_KEEP_STATE_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${GLASS_KEEP_STATE_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q glass-keep
systemctl restart glass-keep
msg_ok "Created Service"

msg_info "Waiting for Glass Keep health probe"
if ! glass_keep_wait_for_health; then
  msg_error "Glass Keep did not become healthy on $(glass_keep_probe_host "$(glass_keep_env_host)"):$(glass_keep_env_port) within 180 seconds"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$GLASS_KEEP_VERSION_FILE"
msg_ok "Glass Keep health probe passed"

motd_ssh
customize
cleanup_lxc
