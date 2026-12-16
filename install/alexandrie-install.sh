#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Smaug6739/Alexandrie

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Alexandrie settings. All values can be preset for unattended installs.
#   ALEXANDRIE_VERSION     Tap package version (default: 8.14.4, the
#                          version pinned by homebrew-tap pkg/packages.json
#                          and its formula). Keep the pin in step with the
#                          tap package; see the releases-shaped manifest
#                          note at tap_pkg_install below.
#   ALEXANDRIE_HOST        Listen address written to the env file as HOST
#                          (default: var_alexandrie_host from the ct
#                          script, else 127.0.0.1, the tap formula service
#                          bind. Set 0.0.0.0 or a LAN address only behind
#                          a TLS reverse proxy: the Nuxt/Nitro server
#                          speaks plain HTTP.)
#   ALEXANDRIE_PORT        Listen port (default: var_alexandrie_port from
#                          the ct script, else 18123, the tap registry
#                          port; upstream's Docker frontend default is
#                          8200, backend 8201). Must not equal the fixed
#                          internal backend port 18201.
#   ALEXANDRIE_PUBLIC_URL  Public origin used for FRONTEND_URL (CORS,
#                          password-reset links) and NUXT_PUBLIC_BASE_URL
#                          (default: var_alexandrie_public_url from the ct
#                          script, else http://127.0.0.1:${PORT}). Set a
#                          public https:// origin behind your TLS reverse
#                          proxy; ALLOW_UNSECURE is derived false for
#                          https:// and true for http://.
#   TAP_ARCH               Tap package arch (default: linux-x86_64, the
#                          only arch the standalone pipeline publishes
#                          for this package)
#   TAP_RELEASE_BASE       Tap release base override (default: the
#                          per-package alexandrie-latest rolling release)
# The tap package is a self-locating launcher supervising the Go API
# backend (internal loopback 127.0.0.1:18201; the backend listen call is
# patched from all interfaces) and the Nuxt server on HOST/PORT, whose
# Nitro routeRule proxies /api/** same-origin to the backend. MySQL/MariaDB
# runs in this container via the core setup_mysql helpers (database and
# user "alexandrie"), mirroring upstream's compose MySQL 8 service. The
# backend connects at startup and applies its embedded golang-migrate SQL
# migrations automatically (there is no separate migrate command). The
# database password and JWT_SECRET are generated once into the mode-0600
# per-service env file and never regenerated over an existing env file:
# rotating JWT_SECRET signs every user out, and a new database password
# would not match the existing MySQL role. S3-compatible object storage
# (upstream RustFS) is optional and NOT bundled: with MINIO_* unset the
# backend runs with no S3 client so Markdown notes/workspaces work while
# file/avatar uploads and ZIP import/export/backup stay disabled; add
# external S3 variables to the env file and restart to enable them. No
# default account is seeded; register the first user on loopback and
# optionally add its ID to ADMIN_ACCOUNTS (restart) for app admin.
ALEXANDRIE_VERSION="${ALEXANDRIE_VERSION:-8.14.4}"
ALEXANDRIE_HOST="${ALEXANDRIE_HOST:-${var_alexandrie_host:-127.0.0.1}}"
ALEXANDRIE_PORT="${ALEXANDRIE_PORT:-${var_alexandrie_port:-18123}}"
ALEXANDRIE_PUBLIC_URL="${ALEXANDRIE_PUBLIC_URL:-${var_alexandrie_public_url:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services alexandrie.env). It
# holds the database password and JWT secret, so it is mode 0600.
ALEXANDRIE_ENV_FILE="/opt/alexandrie/alexandrie.env"
ALEXANDRIE_CREDS_FILE="/root/alexandrie-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file.
alexandrie_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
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

alexandrie_port_valid() {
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

# Bare http(s) origin with optional hostname/IPv4 and port, no path or
# trailing slash (used to construct reset links and CORS origin).
alexandrie_public_url_valid() {
  local url="$1"
  [[ "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]
}

# Upstream ALLOW_UNSECURE=true permits plain-HTTP cookies (loopback
# default); an https:// public origin behind a TLS proxy should set
# ALLOW_UNSECURE=false so auth cookies carry Secure.
alexandrie_allow_unsecure_for_url() {
  case "$1" in
  https://*) printf 'false\n' ;;
  *) printf 'true\n' ;;
  esac
}

if ! alexandrie_port_valid ALEXANDRIE_PORT "$ALEXANDRIE_PORT"; then
  exit 1
fi
if [[ "$ALEXANDRIE_PORT" == "18201" ]]; then
  msg_error "ALEXANDRIE_PORT 18201 is reserved for the internal loopback backend; choose another port."
  exit 1
fi
if ! alexandrie_host_valid "$ALEXANDRIE_HOST"; then
  msg_error "Invalid ALEXANDRIE_HOST value: $ALEXANDRIE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ALEXANDRIE_VERSION" == "latest" || ! "$ALEXANDRIE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ALEXANDRIE_VERSION" == *".."* ]]; then
  msg_error "Invalid ALEXANDRIE_VERSION value: $ALEXANDRIE_VERSION (expected an exact version such as 8.14.4)"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no
# hostname was preset. A bare IP keeps this default free of any
# clear-text scheme literal in variable position; the backend/frontend
# need the full origin, so the scheme is attached exactly once here.
if [[ -z "$ALEXANDRIE_PUBLIC_URL" ]]; then
  ALEXANDRIE_PUBLIC_URL="http://127.0.0.1:${ALEXANDRIE_PORT}"
fi
if ! alexandrie_public_url_valid "$ALEXANDRIE_PUBLIC_URL"; then
  msg_error "Invalid ALEXANDRIE_PUBLIC_URL value: $ALEXANDRIE_PUBLIC_URL (expected a bare http(s) origin such as https://notes.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
alexandrie_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ALEXANDRIE_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
alexandrie_env_host() {
  local host=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    host="$(alexandrie_env_value HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$ALEXANDRIE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

alexandrie_env_port() {
  local port=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    port="$(alexandrie_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ALEXANDRIE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ALEXANDRIE_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
alexandrie_probe_host() {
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

# One bounded probe through the Nuxt same-origin /api proxy to the Go
# backend. Upstream has no dedicated health route; GET
# /api/auth/oidc/providers is handled by the backend and returns HTTP
# 404 with JSON {"status":"error","message":"OIDC is not configured"}
# when OIDC is not configured (the default), or HTTP 200 with a JSON
# status envelope when providers exist. Requiring one of those codes and
# a "status" body token proves both the frontend proxy and backend are
# serving.
alexandrie_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$body" == *'"status"'* ]] || return 1
  case "$code" in
  200 | 404) return 0 ;;
  *) return 1 ;;
  esac
}

alexandrie_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(alexandrie_probe_host "$(alexandrie_env_host)")"
  port="$(alexandrie_env_port)"
  probe_url="http://${probe_host}:${port}/api/auth/oidc/providers"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if alexandrie_health_once "$probe_url"; then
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
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 26"
NODE_VERSION="26" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "26" ]]; then
  msg_error "Alexandrie requires Node 26.x (found: ${node_major:-none}); refusing to enable a service the packaged build targets."
  exit 1
fi
msg_ok "Installed Node.js 26 ($(node -v))"

msg_info "Installing MySQL"
MYSQL_VERSION="${MYSQL_VERSION:-8.0}" setup_mysql
if ! systemctl is-active --quiet mysql 2>/dev/null && ! systemctl is-active --quiet mariadb 2>/dev/null; then
  systemctl start mysql 2>/dev/null || systemctl start mariadb 2>/dev/null || true
fi
msg_ok "Installed MySQL/MariaDB"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (alexandrie-latest / alexandrie-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the alexandrie standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/alexandrie-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Alexandrie from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"8.14.4":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install alexandrie "$ALEXANDRIE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of alexandrie failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=alexandrie); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/alexandrie/current/bin/alexandrie ]]; then
  msg_error "Tap package activated but /opt/alexandrie/current/bin/alexandrie is missing or not executable."
  exit 1
fi
ln -sf /opt/alexandrie/current/bin/alexandrie /usr/local/bin/alexandrie
msg_ok "Installed Alexandrie from the tap ($(alexandrie --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In the standalone
# package that is relocated to "node" from PATH (the bluesky-pds
# pattern); an absolute path that does not exist here means the
# package was not relocated for standalone hosts. Fail closed
# instead of writing a service that cannot start.
alexandrie_launcher_node="$(sed -n 's/^ALEXANDRIE_NODE="\(.*\)"$/\1/p' "$(readlink -f /opt/alexandrie/current/bin/alexandrie)" | head -n 1)"
case "$alexandrie_launcher_node" in
/*)
  if [[ ! -x "$alexandrie_launcher_node" ]]; then
    msg_error "Alexandrie launcher points at nonexistent Node runtime ${alexandrie_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node | "")
  if [[ -z "$alexandrie_launcher_node" ]]; then
    msg_error "Alexandrie launcher is missing ALEXANDRIE_NODE; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "Alexandrie launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$alexandrie_launcher_node" >/dev/null 2>&1; then
    msg_error "Alexandrie launcher Node runtime '${alexandrie_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset alexandrie_launcher_node

msg_info "Seeding Alexandrie service environment and MySQL database"
if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running MySQL role and a new JWT_SECRET signs
  # every user out. The database role and password persist across
  # reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${ALEXANDRIE_ENV_FILE} preserved; secrets not regenerated"
else
  alexandrie_db_password="$(openssl rand -hex 32)"
  alexandrie_jwt_secret="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$ALEXANDRIE_CREDS_FILE"
  )
  MYSQL_DB_NAME="alexandrie" MYSQL_DB_USER="alexandrie" MYSQL_DB_PASS="$alexandrie_db_password" MYSQL_DB_CREDS_FILE="$ALEXANDRIE_CREDS_FILE" setup_mysql_db
  chmod 600 "$ALEXANDRIE_CREDS_FILE"
  alexandrie_allow_unsecure="$(alexandrie_allow_unsecure_for_url "$ALEXANDRIE_PUBLIC_URL")"
  (
    umask 077
    {
      printf '# Alexandrie service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart alexandrie\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# JWT_SECRET signs every user out, and a new database password would\n'
      printf '# not match the existing MySQL role.\n'
      printf 'DATABASE_HOST=127.0.0.1\n'
      printf 'DATABASE_PORT=3306\n'
      printf 'DATABASE_NAME=alexandrie\n'
      printf 'DATABASE_USER=alexandrie\n'
      printf 'DATABASE_PASSWORD=%s\n' "$alexandrie_db_password"
      printf 'JWT_SECRET=%s\n' "$alexandrie_jwt_secret"
      printf 'FRONTEND_URL=%s\n' "$ALEXANDRIE_PUBLIC_URL"
      printf 'NUXT_PUBLIC_BASE_URL=%s\n' "$ALEXANDRIE_PUBLIC_URL"
      printf '# Empty COOKIE_DOMAIN = host-only cookie, correct for this single-port\n'
      printf '# same-origin deployment (the Nuxt server proxies /api/** to the backend).\n'
      printf 'COOKIE_DOMAIN=\n'
      printf 'ALLOW_UNSECURE=%s\n' "$alexandrie_allow_unsecure"
      printf 'HOST=%s\n' "$ALEXANDRIE_HOST"
      printf 'PORT=%s\n' "$ALEXANDRIE_PORT"
      printf 'NODE_ENV=production\n'
      printf 'GIN_MODE=release\n'
      printf '# Feature flags (set true to disable the matching surface).\n'
      printf 'CONFIG_DISABLE_SIGNUP=false\n'
      printf 'CONFIG_DISABLE_NATIVE_LOGIN=false\n'
      printf 'NUXT_PUBLIC_CONFIG_DISABLE_SIGNUP_PAGE=false\n'
      printf 'NUXT_PUBLIC_CONFIG_DISABLE_LANDING_PAGE=false\n'
      printf '# Optional: comma-separated user IDs granted app admin at startup\n'
      printf '# (SELECT id, username FROM users; after registering on /signup).\n'
      printf '#ADMIN_ACCOUNTS=\n'
      printf '# Optional external SMTP for password-reset mail (empty disables).\n'
      printf '#SMTP_HOST=\n'
      printf '#SMTP_MAIL=\n'
      printf '#SMTP_MAIL_FROM=\n'
      printf '#SMTP_PASSWORD=\n'
      printf '# Optional OIDC providers 1..10: OIDC_<n>_CONFIG_URL, CLIENT_ID,\n'
      printf '# CLIENT_SECRET, PROVIDER_NAME.\n'
      printf '# Optional S3-compatible object storage (not bundled; empty disables\n'
      printf '# uploads, avatars and ZIP import/export/backup). Point at an external\n'
      printf '# RustFS/MinIO/Garage/AWS endpoint and set NUXT_PUBLIC_BASE_CDN (and\n'
      printf '# CDN_ENDPOINT matching the bucket, default /alexandrie/) to enable:\n'
      printf '#MINIO_ENDPOINT=\n'
      printf '#MINIO_PUBLIC_URL=\n'
      printf '#MINIO_ACCESSKEY=\n'
      printf '#MINIO_SECRETKEY=\n'
      printf '#MINIO_BUCKET=alexandrie\n'
      printf '#MINIO_SECURE=true\n'
      printf '#MINIO_CA_PATH=\n'
      printf '#MINIO_INSECURE_TLS=false\n'
      printf '#NUXT_PUBLIC_BASE_CDN=\n'
      printf '#NUXT_PUBLIC_CDN_ENDPOINT=/alexandrie/\n'
    } >"$ALEXANDRIE_ENV_FILE"
  )
  unset alexandrie_db_password alexandrie_jwt_secret alexandrie_allow_unsecure
  msg_ok "Generated Alexandrie secrets into ${ALEXANDRIE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ALEXANDRIE_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$ALEXANDRIE_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$ALEXANDRIE_CREDS_FILE"
  )
fi
if ! grep -q '^JWT_SECRET=' "$ALEXANDRIE_CREDS_FILE" 2>/dev/null; then
  ops_database_password="$(alexandrie_env_value DATABASE_PASSWORD)"
  ops_jwt_secret="$(alexandrie_env_value JWT_SECRET)"
  (
    umask 077
    {
      printf '# Alexandrie operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$ALEXANDRIE_ENV_FILE"
      printf 'DATABASE_NAME=alexandrie\n'
      printf 'DATABASE_USER=alexandrie\n'
      printf 'DATABASE_PASSWORD=%s\n' "$ops_database_password"
      printf 'JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf '# Never rotate JWT_SECRET casually: a new secret signs all users out.\n'
    } >>"$ALEXANDRIE_CREDS_FILE"
  )
  unset ops_database_password ops_jwt_secret
  msg_ok "Wrote operator credentials to ${ALEXANDRIE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ALEXANDRIE_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/alexandrie.service
[Unit]
Description=Alexandrie notes and knowledge base (Go API backend + Nuxt frontend)
After=network-online.target mysql.service mariadb.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ALEXANDRIE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/alexandrie
WorkingDirectory=/opt/alexandrie
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q alexandrie
systemctl restart alexandrie
msg_ok "Created Service"

msg_info "Waiting for Alexandrie health probe"
if ! alexandrie_wait_for_health; then
  msg_error "Alexandrie did not pass the /api/auth/oidc/providers probe within 180 seconds on $(alexandrie_env_host):$(alexandrie_env_port). Check: journalctl -u alexandrie -u mysql"
  exit 1
fi
msg_ok "Alexandrie health probe passed"

case "$(alexandrie_env_host)" in
127.* | localhost)
  msg_info "Note: Alexandrie binds loopback ($(alexandrie_env_host):$(alexandrie_env_port)) in plain HTTP. For LAN or public use set HOST/PORT in ${ALEXANDRIE_ENV_FILE}, set FRONTEND_URL and NUXT_PUBLIC_BASE_URL to your public origin, set ALLOW_UNSECURE=false, put a TLS reverse proxy in front (the packaged Nuxt server has no TLS listener configured), and restart: systemctl restart alexandrie."
  ;;
*)
  msg_info "Warning: Alexandrie binds $(alexandrie_env_host):$(alexandrie_env_port) in plain HTTP (the packaged Nuxt server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no default account is seeded. Register the first user at /signup on the loopback frontend, then optionally put its user ID (query SELECT id, username FROM users; as MySQL root) in ADMIN_ACCOUNTS in ${ALEXANDRIE_ENV_FILE} and restart the service to grant the application admin role."
msg_info "Note: optional S3-compatible object storage (upstream RustFS) is not bundled. File/avatar uploads and ZIP import/export/backup stay disabled while MINIO_* is empty; point MINIO_ENDPOINT/MINIO_PUBLIC_URL/MINIO_ACCESSKEY/MINIO_SECRETKEY/MINIO_BUCKET (and NUXT_PUBLIC_BASE_CDN) at an external S3 service and restart to enable them."

motd_ssh
customize
cleanup_lxc
