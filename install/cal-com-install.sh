#!/usr/bin/env bash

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

# Cal.com settings. All values can be preset for unattended installs.
#   CAL_COM_VERSION       Tap package version (default: 6.2.0, the
#                         version pinned by the homebrew-tap formula;
#                         "latest" resolves from the tap manifest)
#   CAL_COM_WEBAPP_URL    Public base URL baked into the webapp
#                         (default: https://$CAL_COM_HOSTNAME when a
#                         hostname is preset, else the launcher default
#                         http://127.0.0.1:18020). The formula launcher
#                         rewrites the build placeholder to this URL in
#                         the staged static chunks on FIRST start only
#                         (mirroring upstream replace-placeholder.sh),
#                         so set it correctly before the first start;
#                         the installer always sets it before enabling
#                         the service.
#   CAL_COM_HOSTNAME      Bare public domain for the https webapp URL
#                         (default: var_cal_com_hostname from the ct
#                         script, else empty). Only a real public DNS
#                         name works for public bookings/calendar OAuth.
#   CAL_COM_PORT          Listen port (default: 18020, the tap
#                         registry port; upstream's Docker default is
#                         3000). The service binds loopback (HOSTNAME
#                         127.0.0.1 in the env file, the formula
#                         service bind); front it with your own TLS
#                         reverse proxy for public use.
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package cal-com-latest rolling release,
#                         or cal-com-<version> when a version is pinned)
# PostgreSQL 16 runs in this container (core setup_postgresql /
# setup_postgresql_db; database and user "calcom"). The formula does
# not bundle or auto-run migrations on boot: the installer runs the
# keg-local prisma migrate deploy once (idempotent; re-run after
# upgrades by the updater) before enabling the service. The Node
# major the packaged deasync prebuild was built for is read back
# from the installed keg and provisioned via setup_nodejs, so the
# runtime matches the package instead of a guessed version. Secrets
# are generated once (openssl rand) into the mode-0600 per-service
# env file and never regenerated over an existing env file: a new
# CALENDSO_ENCRYPTION_KEY cannot decrypt credentials already stored
# in the database, and a new NEXTAUTH_SECRET invalidates sessions.
CAL_COM_VERSION="${CAL_COM_VERSION:-6.2.0}"
CAL_COM_HOSTNAME="${CAL_COM_HOSTNAME:-${var_cal_com_hostname:-}}"
CAL_COM_PORT="${CAL_COM_PORT:-18020}"
CAL_COM_WEBAPP_URL="${CAL_COM_WEBAPP_URL:-}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services cal-com.env). It
# holds the database password and both app secrets, so it is mode 0600.
CAL_COM_ENV_FILE="/opt/cal-com/cal-com.env"
CAL_COM_CREDS_FILE="/root/cal-com-credentials.txt"

case "$CAL_COM_PORT" in
*[!0-9]* | '')
  msg_error "Invalid CAL_COM_PORT value: $CAL_COM_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((CAL_COM_PORT < 1 || CAL_COM_PORT > 65535)); then
  msg_error "CAL_COM_PORT out of range (1-65535): $CAL_COM_PORT"
  exit 1
fi
if [[ -n "$CAL_COM_HOSTNAME" && ! "$CAL_COM_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
  msg_error "Invalid CAL_COM_HOSTNAME value: $CAL_COM_HOSTNAME (expected a bare public domain such as cal.example.com, no scheme or path)"
  exit 1
fi
if [[ -z "$CAL_COM_WEBAPP_URL" ]]; then
  if [[ -n "$CAL_COM_HOSTNAME" ]]; then
    CAL_COM_WEBAPP_URL="https://${CAL_COM_HOSTNAME}"
  else
    CAL_COM_WEBAPP_URL="http://127.0.0.1:${CAL_COM_PORT}"
  fi
fi
if [[ ! "$CAL_COM_WEBAPP_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid CAL_COM_WEBAPP_URL value: $CAL_COM_WEBAPP_URL (expected a bare http(s) origin such as https://cal.example.com, no path)"
  exit 1
fi
if [[ "$CAL_COM_VERSION" != "latest" && (! "$CAL_COM_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$CAL_COM_VERSION" == *".."*) ]]; then
  msg_error "Invalid CAL_COM_VERSION value: $CAL_COM_VERSION"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
cal_com_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CAL_COM_ENV_FILE" 2>/dev/null | tail -n 1
}

# PORT from the env file (operator-editable after install), falling
# back to the validated install-time port.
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

# Node major the packaged deasync prebuild was built for, read from
# the installed keg (bin/linux-<arch>-node-<major>/). The formula
# keeps only the build node's prebuild, so the runtime Node major
# must match it; fall back to upstream's Dockerfile major (20) when
# no prebuild directory is found.
cal_com_required_node_major() {
  local dir=""
  dir="$(find /opt/cal-com/current/libexec/app -type d -path '*/deasync/bin/linux-*-node-*' 2>/dev/null | head -n 1)"
  if [[ -n "$dir" ]]; then
    dir="${dir##*node-}"
    case "$dir" in
    '' | *[!0-9]*)
      # Malformed suffix: fall through to the upstream default below.
      ;;
    *)
      printf '%s\n' "$dir"
      return 0
      ;;
    esac
  fi
  printf '%s\n' "20"
}

cal_com_node_major() {
  node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p'
}

# Bounded login-page probe: Cal.com answers GET /auth/login with a
# 2xx/3xx response once it is serving (unauthenticated). Any other
# result keeps the loop going until the deadline.
cal_com_wait_for_login() {
  local port deadline code
  port="$(cal_com_env_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/auth/login" 2>/dev/null || true)"
    case "$code" in
    2* | 3*)
      return 0
      ;;
    *)
      # Not serving yet; keep probing until the deadline.
      ;;
    esac
    sleep 3
  done
  return 1
}

# Run the keg-local Prisma migrations once (idempotent). Uses the
# env file (DATABASE_URL/DATABASE_DIRECT_URL) and the pinned schema
# + CLI staged in the tap keg; never prints the database URL.
cal_com_run_migrate() {
  local prisma_cli="/opt/cal-com/current/libexec/app/node_modules/prisma/build/index.js"
  local schema="/opt/cal-com/current/share/cal-com/prisma/schema.prisma"
  if [[ ! -s "$prisma_cli" ]]; then
    msg_error "Prisma CLI not found at ${prisma_cli}; the tap package did not stage it."
    return 1
  fi
  if [[ ! -s "$schema" ]]; then
    schema="$(find /opt/cal-com/current -name schema.prisma -path '*prisma*' -type f 2>/dev/null | head -n 1)"
  fi
  if [[ -z "$schema" || ! -s "$schema" ]]; then
    msg_error "Prisma schema not found under /opt/cal-com/current; the tap package did not stage it."
    return 1
  fi
  set -a
  # shellcheck source=/dev/null
  source "$CAL_COM_ENV_FILE"
  set +a
  node "$prisma_cli" migrate deploy --schema "$schema"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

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
# releases (cal-com-latest / cal-com-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the cal-com standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$CAL_COM_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/cal-com-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/cal-com-${CAL_COM_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Cal.com from the homebrew-tap standalone release"
if ! tap_pkg_install cal-com "$CAL_COM_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of cal-com failed (nothing was activated). The standalone package must be published first (homebrew-tap: Build Standalone Packages with package=cal-com); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/cal-com/current/bin/cal-com ]]; then
  msg_error "Tap package activated but /opt/cal-com/current/bin/cal-com is missing or not executable."
  exit 1
fi
ln -sf /opt/cal-com/current/bin/cal-com /usr/local/bin/cal-com
msg_ok "Installed Cal.com from the tap ($(cal-com --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Installing Node.js Runtime"
cal_com_node="$(cal_com_required_node_major)"
NODE_VERSION="$cal_com_node" setup_nodejs
if [[ "$(cal_com_node_major)" != "$cal_com_node" ]]; then
  msg_error "Cal.com requires Node ${cal_com_node}.x (the packaged deasync prebuild ABI; found: $(cal_com_node_major 2>/dev/null || printf 'none')); refusing to enable a service the package cannot run on."
  exit 1
fi
# The launcher embeds its Node runtime path. In the standalone
# package that is relocated to "node" from PATH (the bluesky-pds
# pattern); an absolute path that does not exist here means the
# package was not relocated for standalone hosts. Fail closed
# instead of writing a service that cannot start.
cal_com_launcher_node="$(sed -n 's/^CAL_COM_NODE="\\([^"]*\\)".*/\\1/p' "$(readlink -f /opt/cal-com/current/bin/cal-com)" | head -n 1)"
case "$cal_com_launcher_node" in
/*)
  if [[ ! -x "$cal_com_launcher_node" ]]; then
    msg_error "Cal.com launcher points at nonexistent Node runtime ${cal_com_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
*)
  if ! command -v "${cal_com_launcher_node:-node}" >/dev/null 2>&1; then
    msg_error "Cal.com launcher Node runtime '${cal_com_launcher_node:-node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset cal_com_launcher_node cal_com_node
msg_ok "Installed Node.js Runtime ($(node -v))"

msg_info "Seeding Cal.com service environment and PostgreSQL database"
if [[ -s "$CAL_COM_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new
  # CALENDSO_ENCRYPTION_KEY cannot decrypt credentials already
  # stored in the database (the launcher feeds it as the raw 32-byte
  # AES key), and a new NEXTAUTH_SECRET or database password breaks
  # existing sessions and the running database role.
  msg_info "Existing ${CAL_COM_ENV_FILE} preserved; secrets not regenerated"
else
  cal_com_db_password="$(openssl rand -hex 32)"
  cal_com_nextauth_secret="$(openssl rand -base64 32)"
  cal_com_encryption_key="$(openssl rand -base64 24)"
  # openssl rand -base64 24 yields exactly 32 characters: the raw
  # 32-byte Latin-1 AES-256 key the launcher enforces. Refuse to
  # seed anything else instead of brick-on-first-encrypt.
  if [[ ${#cal_com_encryption_key} -ne 32 ]]; then
    msg_error "Generated CALENDSO_ENCRYPTION_KEY is ${#cal_com_encryption_key} characters, not exactly 32; refusing to seed a key the launcher would reject."
    exit 1
  fi
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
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

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env
# file and written without ever being printed to the terminal or
# journal. On a fresh install setup_postgresql_db already wrote the
# database credential lines; the app secrets are appended once.
if [[ ! -s "$CAL_COM_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$CAL_COM_CREDS_FILE"
  )
fi
if ! grep -q '^NEXTAUTH_SECRET=' "$CAL_COM_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(cal_com_env_value DATABASE_URL)"
  ops_nextauth_secret="$(cal_com_env_value NEXTAUTH_SECRET)"
  ops_encryption_key="$(cal_com_env_value CALENDSO_ENCRYPTION_KEY)"
  ops_webapp_url="$(cal_com_env_value NEXT_PUBLIC_WEBAPP_URL)"
  (
    umask 077
    {
      printf '# Cal.com operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$CAL_COM_ENV_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'NEXTAUTH_SECRET=%s\n' "$ops_nextauth_secret"
      printf 'CALENDSO_ENCRYPTION_KEY=%s\n' "$ops_encryption_key"
      printf 'NEXT_PUBLIC_WEBAPP_URL=%s\n' "$ops_webapp_url"
    } >>"$CAL_COM_CREDS_FILE"
  )
  unset ops_database_url ops_nextauth_secret ops_encryption_key ops_webapp_url
  msg_ok "Wrote operator credentials to ${CAL_COM_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CAL_COM_CREDS_FILE"

msg_info "Running Cal.com database migrations (prisma migrate deploy)"
if ! cal_com_run_migrate; then
  msg_error "prisma migrate deploy failed; the service was not enabled. Fix the database/env cause and re-run the installer (the migration is idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "Cal.com database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/cal-com.service
[Unit]
Description=Cal.com scheduling and booking platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${CAL_COM_ENV_FILE}
ExecStart=/usr/local/bin/cal-com
WorkingDirectory=/opt/cal-com
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q cal-com
systemctl restart cal-com
msg_ok "Created Service"

msg_info "Waiting for Cal.com login probe"
if ! cal_com_wait_for_login; then
  msg_error "Cal.com did not pass the /auth/login probe within 120 seconds on port $(cal_com_env_port). Check: journalctl -u cal-com"
  exit 1
fi
msg_ok "Cal.com login probe passed"

if [[ "$CAL_COM_WEBAPP_URL" == "http://127.0.0.1:${CAL_COM_PORT}" ]]; then
  msg_info "Warning: NEXT_PUBLIC_WEBAPP_URL is the loopback placeholder ${CAL_COM_WEBAPP_URL}. The launcher rewrote the build placeholder to it on first start, and changing it later requires reinstalling the package. For public bookings, set CAL_COM_WEBAPP_URL (or CAL_COM_HOSTNAME) before creating the container and reinstall."
fi
msg_info "Note: Cal.com binds loopback 127.0.0.1:$(cal_com_env_port) (plain HTTP, no TLS listener). Front it with your own TLS reverse proxy on your public hostname for LAN or public use; do not expose the port raw to the internet."
msg_info "Note: on first launch the app redirects to /auth/setup to create the first admin account. Optional upstream variables (SMTP via EMAIL_SERVER_*, calendar OAuth clients) can be added to ${CAL_COM_ENV_FILE}; restart the service after editing."

motd_ssh
customize
cleanup_lxc
