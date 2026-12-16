#!/usr/bin/env bash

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

# GameVault settings. All values can be preset for unattended installs.
#   GAMEVAULT_VERSION     Tap package version (default: 17.2.0, the
#                         version pinned by the homebrew-tap formula;
#                         "latest" resolves from the tap manifest)
#   GAMEVAULT_PORT        Listen port (default: 18024, the tap
#                         registry port; the standalone launcher
#                         default is the same)
#   TAP_ARCH              Tap package arch (default: linux-x86_64,
#                         the only arch the standalone pipeline
#                         publishes for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package gamevault-latest rolling
#                         release, or gamevault-<version> when a
#                         version is pinned)
# The tap package requires Node 24.x on PATH (the packaged
# better-sqlite3/bcrypt addon ABI; the launcher enforces major 24),
# provisioned below via setup_nodejs, and a 7z binary on PATH (host
# p7zip-full; the standalone package ships none). PostgreSQL 16 runs
# in this container (core setup_postgresql / setup_postgresql_db)
# and the service is seeded DB_SYSTEM=POSTGRESQL against it, as in
# upstream's docker-compose.yml mode; the libpq patch in the tap
# build preserves PATH in the pg_dump/pg_restore subprocess env,
# and postgresql-client-16 (installed by setup_postgresql) supplies
# those client tools on PATH. Secrets are generated once into the
# mode-0600 per-service env file and never regenerated over an
# existing one (a new AUTH_SEED invalidates all sessions/tokens, and
# a new DB password desyncs from the PostgreSQL role).
GAMEVAULT_VERSION="${GAMEVAULT_VERSION:-17.2.0}"
GAMEVAULT_PORT="${GAMEVAULT_PORT:-18024}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. It keeps the
# formula's var/gamevault layout while surviving current swaps: the
# standalone launcher default is <package>/var/gamevault inside the
# version directory, which a tap update would orphan. The VOLUMES_*
# variables below pin the stable path explicitly instead.
GAMEVAULT_VAR_DIR="/opt/gamevault/var/gamevault"
GAMEVAULT_ENV_FILE="/opt/gamevault/gamevault.env"
GAMEVAULT_DB_CREDS_FILE="/root/gamevault-db-credentials.txt"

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
if [[ "$GAMEVAULT_VERSION" != "latest" ]]; then
  if [[ ! "$GAMEVAULT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GAMEVAULT_VERSION" == *".."* ]]; then
    msg_error "Invalid GAMEVAULT_VERSION value: $GAMEVAULT_VERSION"
    exit 1
  fi
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
gamevault_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GAMEVAULT_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_PORT from the env file (operator-editable after install),
# falling back to the validated install-time port.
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

# Bounded health probe: GameVault answers /api/status with HTTP 200
# once it is serving (the formula test asserts status HEALTHY there).
# A 2xx/3xx response counts as serving; anything else keeps the loop
# going until the deadline.
gamevault_wait_for_health() {
  local port deadline code
  port="$(gamevault_env_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/api/status" 2>/dev/null || true)"
    case "$code" in
    2* | 3*) return 0 ;;
    *) ;;
    esac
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
  p7zip-full \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "GameVault requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (gamevault-latest / gamevault-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$GAMEVAULT_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/gamevault-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/gamevault-${GAMEVAULT_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing GameVault from the homebrew-tap standalone release"
if ! tap_pkg_install gamevault "$GAMEVAULT_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of gamevault failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=gamevault); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/gamevault/current/bin/gamevault ]]; then
  msg_error "Tap package activated but /opt/gamevault/current/bin/gamevault is missing or not executable."
  exit 1
fi
ln -sf /opt/gamevault/current/bin/gamevault /usr/local/bin/gamevault
msg_ok "Installed GameVault from the tap ($(gamevault --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating GameVault data directory"
mkdir -p "$GAMEVAULT_VAR_DIR/config" "$GAMEVAULT_VAR_DIR/files" \
  "$GAMEVAULT_VAR_DIR/media" "$GAMEVAULT_VAR_DIR/logs" \
  "$GAMEVAULT_VAR_DIR/db" "$GAMEVAULT_VAR_DIR/plugins" \
  "$GAMEVAULT_VAR_DIR/savefiles"
chmod 700 "$GAMEVAULT_VAR_DIR" "$GAMEVAULT_VAR_DIR/config" \
  "$GAMEVAULT_VAR_DIR/files" "$GAMEVAULT_VAR_DIR/media" \
  "$GAMEVAULT_VAR_DIR/logs" "$GAMEVAULT_VAR_DIR/db" \
  "$GAMEVAULT_VAR_DIR/plugins" "$GAMEVAULT_VAR_DIR/savefiles"
msg_ok "Created data directory"

msg_info "Seeding GameVault service environment"
if [[ -s "$GAMEVAULT_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new
  # AUTH_SEED invalidates every session/token, and a new DB password
  # would desync from the PostgreSQL role created at first install.
  msg_info "Existing ${GAMEVAULT_ENV_FILE} preserved; secrets not regenerated"
else
  gamevault_auth_seed="$(openssl rand -hex 32)"
  gamevault_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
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

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
# setup_postgresql_db already appended the database lines on a fresh
# install; the AUTH_SEED line is appended exactly once.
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
ExecStart=/usr/local/bin/gamevault
WorkingDirectory=${GAMEVAULT_VAR_DIR}
Restart=on-failure
RestartSec=5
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
  msg_error "GameVault did not pass the /api/status probe within 120 seconds on port $(gamevault_env_port). Check: journalctl -u gamevault"
  exit 1
fi
msg_ok "GameVault health probe passed"

msg_info "Warning: GameVault binds all interfaces on port $(gamevault_env_port) (upstream passes only the port to listen(), so there is no loopback-bind knob). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict the port with a host firewall."
msg_info "Note: put DRM-free games under ${GAMEVAULT_VAR_DIR}/files (VOLUMES_FILES). The Web UI bundle downloads from GitHub into ${GAMEVAULT_VAR_DIR}/config/frontend on first start unless WEB_UI_ENABLED=false is set in ${GAMEVAULT_ENV_FILE}; analytics reporting is seeded off (ANALYTICS_ENABLED=false)."

motd_ssh
customize
cleanup_lxc
