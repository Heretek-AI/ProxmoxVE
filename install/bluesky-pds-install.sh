#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bluesky-social/pds

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Bluesky PDS (bluesky-social/pds) runs natively on Node.js 24 (matching
# the better-sqlite3 native addon ABI) with pnpm --production --frozen-lockfile.
BLUESKY_PDS_VERSION="${BLUESKY_PDS_VERSION:-latest}"
BLUESKY_PDS_PORT="${BLUESKY_PDS_PORT:-18017}"
BLUESKY_PDS_HOSTNAME="${BLUESKY_PDS_HOSTNAME:-${var_bluesky_pds_hostname:-bluesky-pds.local}}"

BLUESKY_PDS_BASE_DIR="/opt/bluesky-pds"
BLUESKY_PDS_RELEASES_DIR="${BLUESKY_PDS_BASE_DIR}/releases"
BLUESKY_PDS_CURRENT_LINK="${BLUESKY_PDS_BASE_DIR}/current"
BLUESKY_PDS_DATA_DIR="${BLUESKY_PDS_BASE_DIR}/var/bluesky-pds"
BLUESKY_PDS_ENV_FILE="${BLUESKY_PDS_BASE_DIR}/bluesky-pds.env"
BLUESKY_PDS_CREDS_FILE="/root/bluesky-pds-credentials.txt"
BLUESKY_PDS_VERSION_FILE="${BLUESKY_PDS_BASE_DIR}/.installed_version"
BLUESKY_PDS_LAUNCHER="/usr/local/bin/bluesky-pds"

case "$BLUESKY_PDS_PORT" in
*[!0-9]* | '')
  msg_error "Invalid BLUESKY_PDS_PORT value: $BLUESKY_PDS_PORT"
  exit 1
  ;;
*)
  ;;
esac
if ((BLUESKY_PDS_PORT < 1 || BLUESKY_PDS_PORT > 65535)); then
  msg_error "BLUESKY_PDS_PORT out of range (1-65535): $BLUESKY_PDS_PORT"
  exit 1
fi
if [[ ! "$BLUESKY_PDS_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
  msg_error "Invalid BLUESKY_PDS_HOSTNAME value: $BLUESKY_PDS_HOSTNAME (expected a bare public domain such as pds.example.com, no scheme or path)"
  exit 1
fi
if [[ "$BLUESKY_PDS_VERSION" != "latest" && (! "$BLUESKY_PDS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$BLUESKY_PDS_VERSION" == *".."*) ]]; then
  msg_error "Invalid BLUESKY_PDS_VERSION value: $BLUESKY_PDS_VERSION"
  exit 1
fi

bluesky_pds_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BLUESKY_PDS_ENV_FILE" 2>/dev/null | tail -n 1
}

bluesky_pds_env_port() {
  local port=""
  if [[ -s "$BLUESKY_PDS_ENV_FILE" ]]; then
    port="$(bluesky_pds_env_value PDS_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$BLUESKY_PDS_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$BLUESKY_PDS_PORT"
  fi
  printf '%s\n' "$port"
}

bluesky_pds_wait_for_health() {
  local port deadline code
  port="$(bluesky_pds_env_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/xrpc/_health" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

bluesky_pds_resolve_tag() {
  if [[ "$BLUESKY_PDS_VERSION" != "latest" ]]; then
    printf 'v%s\n' "${BLUESKY_PDS_VERSION#v}"
    return 0
  fi
  local tags_json tag
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/bluesky-social/pds/tags?per_page=1")" || return 1
  tag="$(printf '%s\n' "$tags_json" | jq -r '.[0].name // empty')"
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

msg_info "Installing Node.js 24 and pnpm"
NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Bluesky PDS requires Node 24.x (found: ${node_major:-none})"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Resolving Bluesky PDS upstream release"
RELEASE_TAG="$(bluesky_pds_resolve_tag)" || {
  msg_error "Failed to resolve latest bluesky-social/pds release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v}"
msg_ok "Resolved Bluesky PDS (${RELEASE_TAG})"

msg_info "Building Bluesky PDS (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/bluesky-social/pds/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Bluesky PDS archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  cd "${BUILD_TMP}/src/service"
  $STD pnpm install --production --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
)

if [[ ! -f "${BUILD_TMP}/src/service/index.ts" ]]; then
  msg_error "Bluesky PDS source tree missing service/index.ts"
  exit 1
fi

RELEASE_DIR="${BLUESKY_PDS_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/service"
cp -a "${BUILD_TMP}/src/service/." "${RELEASE_DIR}.staging/service/"
if [[ -f "${BUILD_TMP}/src/sample.env" ]]; then
  cp -f "${BUILD_TMP}/src/sample.env" "${RELEASE_DIR}.staging/sample.env"
fi
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$BLUESKY_PDS_CURRENT_LINK"
msg_ok "Built Bluesky PDS (${RELEASE_TAG})"

msg_info "Installing native Bluesky PDS launcher"
_launcher_tmp="$(mktemp "${BLUESKY_PDS_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

BLUESKY_PDS_BASE_DIR="/opt/bluesky-pds"
BLUESKY_PDS_CURRENT="${BLUESKY_PDS_BASE_DIR}/current"
BLUESKY_PDS_NODE="${BLUESKY_PDS_NODE:-node}"
BLUESKY_PDS_NODE_MAJOR="24"
BLUESKY_PDS_VAR_DEFAULT="${BLUESKY_PDS_BASE_DIR}/var/bluesky-pds"

case "${1:-}" in
-h | --help)
  printf 'Usage: bluesky-pds [--version]\n'
  exit 0
  ;;
--version)
  if [[ -s "${BLUESKY_PDS_BASE_DIR}/.installed_version" ]]; then
    printf 'bluesky-pds %s\n' "$(cat "${BLUESKY_PDS_BASE_DIR}/.installed_version")"
  else
    printf 'bluesky-pds unknown\n'
  fi
  exit 0
  ;;
"")
  ;;
*)
  printf 'bluesky-pds: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

node_ver="$("$BLUESKY_PDS_NODE" --version 2>/dev/null || true)"
if [[ "$node_ver" != v"${BLUESKY_PDS_NODE_MAJOR}".* ]]; then
  printf 'bluesky-pds: error: requires Node %s.x; found %s\n' "$BLUESKY_PDS_NODE_MAJOR" "${node_ver:-none}" >&2
  exit 1
fi

umask 077
export PDS_DATA_DIRECTORY="${PDS_DATA_DIRECTORY:-$BLUESKY_PDS_VAR_DEFAULT}"
if [[ -z "${PDS_BLOBSTORE_S3_BUCKET:-}" ]]; then
  export PDS_BLOBSTORE_DISK_LOCATION="${PDS_BLOBSTORE_DISK_LOCATION:-$PDS_DATA_DIRECTORY/blocks}"
fi
export PDS_PORT="${PDS_PORT:-18017}"
export NODE_ENV="${NODE_ENV:-production}"

cd "${BLUESKY_PDS_CURRENT}/service"
exec "$BLUESKY_PDS_NODE" --enable-source-maps index.ts
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$BLUESKY_PDS_LAUNCHER"
msg_ok "Installed native Bluesky PDS launcher"

msg_info "Creating Bluesky PDS data directory"
mkdir -p "${BLUESKY_PDS_DATA_DIR}/blocks"
chmod 700 "$BLUESKY_PDS_DATA_DIR" "${BLUESKY_PDS_DATA_DIR}/blocks"
msg_ok "Created data directory"

msg_info "Seeding Bluesky PDS service environment"
if [[ -s "$BLUESKY_PDS_ENV_FILE" ]]; then
  msg_info "Existing ${BLUESKY_PDS_ENV_FILE} preserved; secrets not regenerated"
else
  jwt_secret="$(openssl rand -hex 32)"
  plc_key="$(openssl rand -hex 32)"
  admin_password="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf 'PDS_HOSTNAME=%s\n' "$BLUESKY_PDS_HOSTNAME"
      printf 'PDS_JWT_SECRET=%s\n' "$jwt_secret"
      printf 'PDS_ADMIN_PASSWORD=%s\n' "$admin_password"
      printf 'PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX=%s\n' "$plc_key"
      printf 'PDS_DATA_DIRECTORY=%s\n' "$BLUESKY_PDS_DATA_DIR"
      printf 'PDS_BLOBSTORE_DISK_LOCATION=%s\n' "${BLUESKY_PDS_DATA_DIR}/blocks"
      printf 'PDS_PORT=%s\n' "$BLUESKY_PDS_PORT"
    } >"$BLUESKY_PDS_ENV_FILE"
  )
  unset jwt_secret plc_key admin_password
  msg_ok "Generated Bluesky PDS secrets into ${BLUESKY_PDS_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$BLUESKY_PDS_ENV_FILE"

if [[ ! -s "$BLUESKY_PDS_CREDS_FILE" ]]; then
  ops_hostname="$(bluesky_pds_env_value PDS_HOSTNAME)"
  ops_admin_password="$(bluesky_pds_env_value PDS_ADMIN_PASSWORD)"
  ops_jwt_secret="$(bluesky_pds_env_value PDS_JWT_SECRET)"
  ops_plc_key="$(bluesky_pds_env_value PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX)"
  (
    umask 077
    {
      printf '# Bluesky PDS operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this PDS.\n'
      printf 'PDS_HOSTNAME=%s\n' "$ops_hostname"
      printf 'PDS_ADMIN_PASSWORD=%s\n' "$ops_admin_password"
      printf 'PDS_JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf 'PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX=%s\n' "$ops_plc_key"
    } >"$BLUESKY_PDS_CREDS_FILE"
  )
  unset ops_hostname ops_admin_password ops_jwt_secret ops_plc_key
  msg_ok "Wrote operator credentials to ${BLUESKY_PDS_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$BLUESKY_PDS_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/bluesky-pds.service
[Unit]
Description=Bluesky Personal Data Server (@atproto/pds)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${BLUESKY_PDS_ENV_FILE}
ExecStart=${BLUESKY_PDS_LAUNCHER}
WorkingDirectory=${BLUESKY_PDS_DATA_DIR}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${BLUESKY_PDS_DATA_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q bluesky-pds
systemctl restart bluesky-pds
msg_ok "Created Service"

msg_info "Waiting for Bluesky PDS health probe"
if ! bluesky_pds_wait_for_health; then
  msg_error "Bluesky PDS did not become healthy on port $(bluesky_pds_env_port) within 120 seconds"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$BLUESKY_PDS_VERSION_FILE"
msg_ok "Bluesky PDS health probe passed"

motd_ssh
customize
cleanup_lxc
