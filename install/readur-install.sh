#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/readur/readur

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Readur settings. All values can be preset for unattended installs.
#   READUR_VERSION    Tap package version (default: 3.1.6, the version
#                     pinned by homebrew-tap pkg/packages.json and its
#                     formula; "latest" is rejected because the
#                     per-package release ships a releases-shaped
#                     manifest where latest resolution fails closed)
#   READUR_HOST       Listen address written to SERVER_ADDRESS (default:
#                     var_readur_host from the ct script, else
#                     127.0.0.1, the tap formula service bind. Set
#                     0.0.0.0 or a LAN address only behind a TLS reverse
#                     proxy: the packaged server speaks plain HTTP and has
#                     no TLS listener.)
#   READUR_PORT       Listen port (default: var_readur_port from the ct
#                     script, else 18133, the tap registry port;
#                     upstream's Docker default is 8000)
#   TAP_ARCH          Tap package arch (default: linux-x86_64, the only
#                     arch the standalone pipeline publishes for this
#                     package)
#   TAP_RELEASE_BASE  Tap release base override (default: the
#                     per-package readur-latest rolling release)
# PostgreSQL 16 runs in this container (core setup_postgresql /
# setup_postgresql_db); Readur's embedded SQLx migrations run against it
# automatically at server start. The tesseract/poppler/ocrmypdf runtime
# is installed from Debian packages; legacy .doc tools antiword/catdoc
# are optional extras installed too. Generated secrets (database
# password, JWT_SECRET, initial ADMIN_PASSWORD) live once in the
# mode-0600 env file (and an operator copy) and are never regenerated
# over an existing env file or printed.
READUR_VERSION="${READUR_VERSION:-3.1.6}"
READUR_HOST="${READUR_HOST:-${var_readur_host:-127.0.0.1}}"
READUR_PORT="${READUR_PORT:-${var_readur_port:-18133}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services readur.env). It
# holds the database password and app secrets, so it is mode 0600.
READUR_ENV_FILE="/opt/readur/readur.env"
READUR_VAR_DIR="/opt/readur/var/readur"
READUR_CREDS_FILE="/root/readur-credentials.txt"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace)
# never reaches SERVER_ADDRESS.
readur_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
    0.0.0.0 | 127.0.0.1 | localhost)
      return 0
      ;;
    *)
      # Anything else falls through to the dotted-quad IPv4 check below.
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

readur_port_valid() {
  local name="$1" port="$2"
  case "$port" in
    '' | *[!0-9]*)
      msg_error "Invalid ${name} value: $port"
      return 1
      ;;
    *)
      # All-digit port passes through; the range check below applies.
      ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! readur_port_valid READUR_PORT "$READUR_PORT"; then
  exit 1
fi
if ! readur_host_valid "$READUR_HOST"; then
  msg_error "Invalid READUR_HOST value: $READUR_HOST (expected 127.0.0.1, 0.0.0.0, localhost, or an IPv4 bind address)"
  exit 1
fi
if [[ "$READUR_VERSION" == "latest" || ! "$READUR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$READUR_VERSION" == *".."* ]]; then
  msg_error "Invalid READUR_VERSION value: $READUR_VERSION (expected an exact version such as 3.1.6)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed key names.
readur_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$READUR_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_ADDRESS host/port from the env file (operator-editable after
# install), falling back to the validated install-time values.
readur_config_address() {
  local address=""
  if [[ -s "$READUR_ENV_FILE" ]]; then
    address="$(readur_env_value SERVER_ADDRESS)"
  fi
  if [[ -z "$address" ]]; then
    address="${READUR_HOST}:${READUR_PORT}"
  fi
  printf '%s\n' "$address"
}

readur_config_host() {
  local address host
  address="$(readur_config_address)"
  host="${address%:*}"
  case "$host" in
    '' | *[!A-Za-z0-9.:-]*)
      host="$READUR_HOST"
      ;;
    *)
      # Validated bind characters pass through unchanged.
      ;;
  esac
  printf '%s\n' "$host"
}

readur_config_port() {
  local address port
  address="$(readur_config_address)"
  port="${address##*:}"
  case "$port" in
    '' | *[!0-9]*)
      port="$READUR_PORT"
      ;;
    *)
      # All-digit port passes through; the range check below applies.
      ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$READUR_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
readur_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0 | 127.* | localhost)
      printf '%s\n' "127.0.0.1"
      ;;
    *)
      printf '%s\n' "$host"
      ;;
  esac
}

# One bounded probe of the upstream health route. In upstream v3.1.6
# (src/lib.rs health_check) GET /api/health answers HTTP 200 with JSON
# {"status":"ok"} without authentication and without querying the
# database; migrations and the PostgreSQL connection run on startup
# before the listener binds. The probe checks both the 200 status and
# the status/ok tokens in the body.
readur_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

readur_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(readur_probe_host "$(readur_config_host)")"
  port="$(readur_config_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if readur_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd \
  tesseract-ocr \
  tesseract-ocr-eng \
  ocrmypdf \
  poppler-utils \
  ghostscript \
  unpaper \
  pngquant \
  antiword \
  catdoc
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
# releases (readur-latest / readur-<version>, never the repository-wide
# latest), so point tap-pkg at the rolling tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the readur
# standalone artifact is published this fails closed and activates
# nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/readur-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Readur from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest, so
# resolving "latest" finds no entry and fails closed. Keep this pin in
# step with homebrew-tap pkg/packages.json.
if ! tap_pkg_install readur "$READUR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of readur failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=readur); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/readur/current/bin/readur ]]; then
  msg_error "Tap package activated but /opt/readur/current/bin/readur is missing or not executable."
  exit 1
fi
if [[ ! -x /opt/readur/current/libexec/readur-bin ]]; then
  msg_error "Tap package activated but /opt/readur/current/libexec/readur-bin is missing; the package is incomplete."
  exit 1
fi
ln -sf /opt/readur/current/bin/readur /usr/local/bin/readur
msg_ok "Installed Readur from the tap ($(readur --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Readur state directory"
mkdir -p "$READUR_VAR_DIR" "$READUR_VAR_DIR/uploads" "$READUR_VAR_DIR/watch" "$READUR_VAR_DIR/user_watch" "$READUR_VAR_DIR/tmp"
chmod 700 "$READUR_VAR_DIR" "$READUR_VAR_DIR/uploads" "$READUR_VAR_DIR/watch" "$READUR_VAR_DIR/user_watch" "$READUR_VAR_DIR/tmp"
msg_ok "Created state directory"

msg_info "Seeding Readur environment and PostgreSQL database"
if [[ -s "$READUR_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role, a new JWT_SECRET signs
  # every user out, and a new ADMIN_PASSWORD replaces the stored initial
  # administrator credential. PostgreSQL and its role persist across
  # reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${READUR_ENV_FILE} preserved; secrets not regenerated"
else
  readur_db_password="$(openssl rand -hex 32)"
  readur_jwt_secret="$(openssl rand -hex 32)"
  readur_admin_password="$(openssl rand -hex 16)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated database password.
  (
    umask 077
    : >"$READUR_CREDS_FILE"
  )
  PG_DB_NAME="readur" PG_DB_USER="readur" PG_DB_PASS="$readur_db_password" PG_DB_CREDS_FILE="$READUR_CREDS_FILE" setup_postgresql_db
  chmod 600 "$READUR_CREDS_FILE"
  readur_database_url="postgresql://readur:${readur_db_password}@127.0.0.1:5432/readur"
  (
    umask 077
    {
      printf '# Readur service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart readur\n'
      printf '# Generated secrets below are real; do not rotate them casually: a new\n'
      printf '# JWT_SECRET signs every user out, and a new database password breaks\n'
      printf '# the matching PostgreSQL role. Keep this file private and back it up.\n'
      printf 'READUR_VAR=%s\n' "$READUR_VAR_DIR"
      printf 'DATABASE_URL=%s\n' "$readur_database_url"
      printf 'SERVER_ADDRESS=%s:%s\n' "$READUR_HOST" "$READUR_PORT"
      printf 'UPLOAD_PATH=%s/uploads\n' "$READUR_VAR_DIR"
      printf 'WATCH_FOLDER=%s/watch\n' "$READUR_VAR_DIR"
      printf 'USER_WATCH_BASE_DIR=%s/user_watch\n' "$READUR_VAR_DIR"
      printf 'TEMP_DIR=%s/tmp\n' "$READUR_VAR_DIR"
      printf 'JWT_SECRET=%s\n' "$readur_jwt_secret"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$readur_admin_password"
      printf 'ADMIN_EMAIL=admin@localhost\n'
      printf '# Optional settings: set PUBLIC_URL to your public origin for shared\n'
      printf '# links or OIDC callbacks, add OIDC_* variables to enable single sign-on,\n'
      printf '# configure S3_* for S3 storage, or tune OCR_LANGUAGE and\n'
      printf '# CONCURRENT_OCR_JOBS. See the pristine upstream sample at\n'
      printf '# /opt/readur/current/share/readur/.env.example for the full surface.\n'
    } >"$READUR_ENV_FILE"
  )
  unset readur_db_password readur_jwt_secret readur_admin_password readur_database_url
  msg_ok "Generated Readur secrets into ${READUR_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$READUR_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Values are read back from the env file and
# written without ever being printed to the terminal or journal.
if [[ ! -s "$READUR_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$READUR_CREDS_FILE"
  )
fi
if ! grep -q '^ADMIN_PASSWORD=' "$READUR_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(readur_env_value DATABASE_URL)"
  ops_jwt_secret="$(readur_env_value JWT_SECRET)"
  ops_admin_password="$(readur_env_value ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# Readur operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$READUR_ENV_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$ops_admin_password"
      printf '# Never rotate JWT_SECRET casually: a new secret signs all users out.\n'
    } >>"$READUR_CREDS_FILE"
  )
  unset ops_database_url ops_jwt_secret ops_admin_password
  msg_ok "Wrote operator credentials to ${READUR_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$READUR_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/readur.service
[Unit]
Description=Readur document management and OCR platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${READUR_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/readur
WorkingDirectory=/opt/readur
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q readur
systemctl restart readur
msg_ok "Created Service"

msg_info "Waiting for Readur health probe"
if ! readur_wait_for_health; then
  msg_error "Readur did not pass the /api/health probe within 180 seconds on $(readur_config_host):$(readur_config_port). Check: journalctl -u readur"
  exit 1
fi
msg_ok "Readur health probe passed"

case "$(readur_config_host)" in
  127.* | localhost)
    msg_info "Note: Readur binds loopback ($(readur_config_host):$(readur_config_port)) in plain HTTP. For LAN or public use set SERVER_ADDRESS in ${READUR_ENV_FILE} (or preset var_readur_host/var_readur_port before creating the container), put a TLS reverse proxy in front (the packaged server has no TLS listener configured), and restart: systemctl restart readur."
    ;;
  *)
    msg_info "Warning: Readur binds $(readur_config_host):$(readur_config_port) in plain HTTP (the packaged server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
    ;;
esac
msg_info "Note: The first administrator is ADMIN_USERNAME=admin with the generated ADMIN_PASSWORD stored in ${READUR_ENV_FILE} and ${READUR_CREDS_FILE} (both mode 0600, root only; never printed). Change the password in the UI after first sign-in; rotating JWT_SECRET signs every session out."
msg_info "Note: PostgreSQL 16 runs in this container (database and user readur); embedded SQLx migrations run automatically on server start. Configure OCR_LANGUAGE, OIDC/S3 or other optional settings in ${READUR_ENV_FILE} (reference: /opt/readur/current/share/readur/.env.example) and restart readur; install extra Tesseract language packs with apt if needed."

motd_ssh
customize
cleanup_lxc
