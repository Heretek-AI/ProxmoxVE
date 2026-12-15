#!/usr/bin/env bash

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

# Bluesky PDS settings. All values can be preset for unattended installs.
#   BLUESKY_PDS_VERSION     Tap package version (default: 0.4.5069, the
#                           version pinned by the homebrew-tap formula;
#                           "latest" resolves from the tap manifest)
#   BLUESKY_PDS_HOSTNAME    Public domain for PDS_HOSTNAME (default:
#                           var_bluesky_pds_hostname from the ct script,
#                           else the placeholder bluesky-pds.local).
#                           Only a real public DNS name federates; see
#                           the notes printed at the end of the install.
#   BLUESKY_PDS_PORT        Listen port (default: 18017, the tap
#                           registry port; the standalone launcher
#                           default is the same)
#   TAP_ARCH                Tap package arch (default: linux-x86_64,
#                           the only arch the standalone pipeline
#                           publishes for this package)
#   TAP_RELEASE_BASE        Tap release base override (default: the
#                           per-package bluesky-pds-latest rolling
#                           release, or bluesky-pds-<version> when a
#                           version is pinned)
# The tap package requires Node 24.x on PATH (the packaged
# better-sqlite3 addon ABI; the launcher enforces major 24), provisioned
# below via setup_nodejs. Secrets are generated once into the mode-0600
# per-service env file and never regenerated over an existing data
# directory (a new JWT secret invalidates existing tokens; a new PLC
# rotation key mismatches existing accounts).
BLUESKY_PDS_VERSION="${BLUESKY_PDS_VERSION:-0.4.5069}"
BLUESKY_PDS_HOSTNAME="${BLUESKY_PDS_HOSTNAME:-${var_bluesky_pds_hostname:-bluesky-pds.local}}"
BLUESKY_PDS_PORT="${BLUESKY_PDS_PORT:-18017}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. It keeps the
# formula's var/bluesky-pds layout (/opt/bluesky-pds/var/bluesky-pds)
# while surviving 'current' swaps: the standalone launcher default is
# <package>/var/bluesky-pds inside the version directory, which a tap
# update would orphan. PDS_DATA_DIRECTORY pins the stable path instead.
BLUESKY_PDS_DATA_DIR="/opt/bluesky-pds/var/bluesky-pds"
BLUESKY_PDS_ENV_FILE="/opt/bluesky-pds/bluesky-pds.env"
BLUESKY_PDS_CREDS_FILE="/root/bluesky-pds-credentials.txt"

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
if [[ "$BLUESKY_PDS_VERSION" != "latest" ]]; then
  if [[ ! "$BLUESKY_PDS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$BLUESKY_PDS_VERSION" == *".."* ]]; then
    msg_error "Invalid BLUESKY_PDS_VERSION value: $BLUESKY_PDS_VERSION"
    exit 1
  fi
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
bluesky_pds_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BLUESKY_PDS_ENV_FILE" 2>/dev/null | tail -n 1
}

# PDS_PORT from the env file (operator-editable after install),
# falling back to the validated install-time port.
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

# Bounded health probe: the PDS answers /xrpc/_health with HTTP 200
# once it is serving (the formula caveat check).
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

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "Bluesky PDS requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (bluesky-pds-latest / bluesky-pds-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$BLUESKY_PDS_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/bluesky-pds-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/bluesky-pds-${BLUESKY_PDS_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Bluesky PDS from the homebrew-tap standalone release"
if ! tap_pkg_install bluesky-pds "$BLUESKY_PDS_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of bluesky-pds failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=bluesky-pds); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/bluesky-pds/current/bin/bluesky-pds ]]; then
  msg_error "Tap package activated but /opt/bluesky-pds/current/bin/bluesky-pds is missing or not executable."
  exit 1
fi
ln -sf /opt/bluesky-pds/current/bin/bluesky-pds /usr/local/bin/bluesky-pds
msg_ok "Installed Bluesky PDS from the tap ($(bluesky-pds --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Bluesky PDS data directory"
mkdir -p "$BLUESKY_PDS_DATA_DIR/blocks"
chmod 700 "$BLUESKY_PDS_DATA_DIR" "$BLUESKY_PDS_DATA_DIR/blocks"
msg_ok "Created data directory"

msg_info "Seeding Bluesky PDS service environment"
if [[ -s "$BLUESKY_PDS_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file/data directory:
  # a new PDS_JWT_SECRET invalidates existing access tokens and a new
  # PLC rotation key mismatches the key recorded for existing accounts.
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
      printf 'PDS_BLOBSTORE_DISK_LOCATION=%s\n' "$BLUESKY_PDS_DATA_DIR/blocks"
      printf 'PDS_PORT=%s\n' "$BLUESKY_PDS_PORT"
    } >"$BLUESKY_PDS_ENV_FILE"
  )
  unset jwt_secret plc_key admin_password
  msg_ok "Generated Bluesky PDS secrets into ${BLUESKY_PDS_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$BLUESKY_PDS_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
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
      printf '# The same values live in %s (mode 0600).\n' "$BLUESKY_PDS_ENV_FILE"
      printf 'PDS_HOSTNAME=%s\n' "$ops_hostname"
      printf 'PDS_ADMIN_PASSWORD=%s\n' "$ops_admin_password"
      printf 'PDS_JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf 'PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX=%s\n' "$ops_plc_key"
      printf '# Reuse exactly these JWT/PLC values for an existing data directory.\n'
    } >"$BLUESKY_PDS_CREDS_FILE"
  )
  unset ops_hostname ops_admin_password ops_jwt_secret ops_plc_key
  msg_ok "Wrote operator credentials to ${BLUESKY_PDS_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$BLUESKY_PDS_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/bluesky-pds.service
[Unit]
Description=Bluesky Personal Data Server (AT Protocol PDS)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${BLUESKY_PDS_ENV_FILE}
ExecStart=/usr/local/bin/bluesky-pds
WorkingDirectory=/opt/bluesky-pds
Restart=on-failure
RestartSec=5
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
  msg_error "Bluesky PDS did not pass the /xrpc/_health probe within 120 seconds on port $(bluesky_pds_env_port). Check: journalctl -u bluesky-pds"
  exit 1
fi
msg_ok "Bluesky PDS health probe passed"

if [[ "$BLUESKY_PDS_HOSTNAME" == "bluesky-pds.local" ]]; then
  msg_info "Warning: PDS_HOSTNAME is the placeholder bluesky-pds.local. Set it to your real public domain in ${BLUESKY_PDS_ENV_FILE} (then: systemctl restart bluesky-pds) before federating; the placeholder only serves the local health probe."
fi
msg_info "Warning: the PDS binds all interfaces on port $(bluesky_pds_env_port) (upstream has no loopback-bind knob). Do not expose it raw to the internet; front it with a TLS reverse proxy on the public hostname, as upstream's compose stack puts Caddy in front."

motd_ssh
customize
cleanup_lxc
