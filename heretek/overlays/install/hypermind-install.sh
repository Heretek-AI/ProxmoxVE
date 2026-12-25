#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lklynet/hypermind

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Hypermind (lklynet/hypermind) is a stateless decentralized P2P deployment
# counter and ephemeral chat dashboard built natively on Node.js 24 and
# patched to honour HOST (loopback 127.0.0.1:18137 default).
HYPERMIND_VERSION="${HYPERMIND_VERSION:-latest}"
HYPERMIND_HOST="${HYPERMIND_HOST:-${var_hypermind_host:-127.0.0.1}}"
HYPERMIND_PORT="${HYPERMIND_PORT:-${var_hypermind_port:-18137}}"

HYPERMIND_DIR="/opt/hypermind"
HYPERMIND_RELEASES_DIR="${HYPERMIND_DIR}/releases"
HYPERMIND_CURRENT_LINK="${HYPERMIND_DIR}/current"
HYPERMIND_ENV_FILE="${HYPERMIND_DIR}/hypermind.env"
HYPERMIND_VERSION_FILE="${HYPERMIND_DIR}/.installed_version"
HYPERMIND_LAUNCHER="/usr/local/bin/hypermind"

hypermind_host_valid() {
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

hypermind_port_valid() {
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

if ! hypermind_port_valid HYPERMIND_PORT "$HYPERMIND_PORT"; then
  exit 1
fi
if ! hypermind_host_valid "$HYPERMIND_HOST"; then
  msg_error "Invalid HYPERMIND_HOST value: $HYPERMIND_HOST"
  exit 1
fi
if [[ "$HYPERMIND_VERSION" != "latest" && (! "$HYPERMIND_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$HYPERMIND_VERSION" == *".."*) ]]; then
  msg_error "Invalid HYPERMIND_VERSION value: $HYPERMIND_VERSION"
  exit 1
fi

hypermind_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HYPERMIND_ENV_FILE" 2>/dev/null | tail -n 1
}

hypermind_env_host() {
  local host=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    host="$(hypermind_env_value HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$HYPERMIND_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

hypermind_env_port() {
  local port=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    port="$(hypermind_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$HYPERMIND_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$HYPERMIND_PORT"
  fi
  printf '%s\n' "$port"
}

hypermind_probe_host() {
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

hypermind_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"count"'* && "$body" == *'"totalUnique"'* ]]
}

hypermind_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(hypermind_probe_host "$(hypermind_env_host)")"
  port="$(hypermind_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/api/stats"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/api/stats"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if hypermind_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

hypermind_resolve_tag() {
  if [[ "$HYPERMIND_VERSION" != "latest" ]]; then
    printf 'v%s\n' "${HYPERMIND_VERSION#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/lklynet/hypermind/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

hypermind_patch_server() {
  local server_js="$1"
  node - "$server_js" <<'NODEPATCH'
const fs = require("fs");
const p = process.argv[2];
let src = fs.readFileSync(p, "utf8");
const target = "app.listen(PORT, () => {";
if (!src.includes(target)) {
  throw new Error("unexpected upstream src/web/server.js (app.listen(PORT) call missing)");
}
src = src.replace(target, 'app.listen(PORT, process.env.HOST || "127.0.0.1", () => {');
fs.writeFileSync(p, src, "utf8");
NODEPATCH
  node --check "$server_js"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Hypermind requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving Hypermind upstream release"
RELEASE_TAG="$(hypermind_resolve_tag)" || {
  msg_error "Failed to resolve latest lklynet/hypermind release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved Hypermind (${RELEASE_TAG})"

msg_info "Installing Hypermind (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/lklynet/hypermind/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Hypermind archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  export npm_config_cache="${BUILD_TMP}/npm-cache"
  export NODE_ENV=production
  cd "${BUILD_TMP}/src"
  $STD npm ci --omit=dev --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  hypermind_patch_server "${BUILD_TMP}/src/src/web/server.js"
)

if [[ ! -f "${BUILD_TMP}/src/server.js" ]] || [[ ! -f "${BUILD_TMP}/src/src/web/server.js" ]]; then
  msg_error "Hypermind source tree missing server.js or src/web/server.js"
  exit 1
fi

RELEASE_DIR="${HYPERMIND_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging"
for entry in package.json package-lock.json server.js LICENSE src public node_modules; do
  if [[ -e "${BUILD_TMP}/src/${entry}" ]]; then
    cp -a "${BUILD_TMP}/src/${entry}" "${RELEASE_DIR}.staging/"
  fi
done
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$HYPERMIND_CURRENT_LINK"
msg_ok "Installed Hypermind (${RELEASE_TAG})"

msg_info "Installing native Hypermind launcher"
_launcher_tmp="$(mktemp "${HYPERMIND_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

HYPERMIND_DIR="/opt/hypermind"
HYPERMIND_CURRENT="${HYPERMIND_DIR}/current"
HYPERMIND_NODE="${HYPERMIND_NODE:-node}"
HYPERMIND_NODE_MAJOR="24"

case "${1:-}" in
-h | --help)
  printf 'Usage: hypermind [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${HYPERMIND_DIR}/.installed_version" ]]; then
    printf 'hypermind %s\n' "$(cat "${HYPERMIND_DIR}/.installed_version")"
  else
    printf 'hypermind unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'hypermind: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

node_ver="$("$HYPERMIND_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${HYPERMIND_NODE_MAJOR}".* ]]; then
  printf 'hypermind: error: requires Node %s.x; found %s\n' "$HYPERMIND_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

export HOST="${HOST:-127.0.0.1}"
export PORT="${PORT:-18137}"
export NODE_ENV="${NODE_ENV:-production}"

cd "$HYPERMIND_CURRENT"
exec "$HYPERMIND_NODE" server.js
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$HYPERMIND_LAUNCHER"
msg_ok "Installed native Hypermind launcher"

msg_info "Seeding Hypermind service environment"
mkdir -p "$HYPERMIND_DIR"
if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
  msg_info "Existing ${HYPERMIND_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# Hypermind service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart hypermind\n'
      printf 'HOST=%s\n' "$HYPERMIND_HOST"
      printf 'PORT=%s\n' "$HYPERMIND_PORT"
      printf 'NODE_ENV=production\n'
      printf '# Optional flags: ENABLE_CHAT=true ENABLE_MAP=true TOPIC_NAME=hypermind-lklynet-v1\n'
    } >"$HYPERMIND_ENV_FILE"
  )
  msg_ok "Seeded ${HYPERMIND_ENV_FILE} (mode 0600)"
fi
chmod 600 "$HYPERMIND_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/hypermind.service
[Unit]
Description=Hypermind P2P Deployment Counter & Chat Dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${HYPERMIND_ENV_FILE}
ExecStart=${HYPERMIND_LAUNCHER}
WorkingDirectory=${HYPERMIND_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q hypermind
systemctl restart hypermind
msg_ok "Created Service"

msg_info "Waiting for Hypermind health probe"
if ! hypermind_wait_for_health; then
  msg_error "Hypermind did not become healthy on $(hypermind_probe_host "$(hypermind_env_host)"):$(hypermind_env_port) within 120 seconds"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$HYPERMIND_VERSION_FILE"
msg_ok "Hypermind health probe passed"

motd_ssh
customize
cleanup_lxc
