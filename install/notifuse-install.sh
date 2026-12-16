#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Notifuse/notifuse

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Notifuse settings. All values can be preset for unattended installs.
#   NOTIFUSE_VERSION   Tap package version (default: 45.1, the version
#                      pinned by homebrew-tap pkg/packages.json and its
#                      formula). Keep the pin in step with the tap
#                      package; see the releases-shaped manifest note at
#                      tap_pkg_install below.
#   NOTIFUSE_HOST      Listen address written to the env file as
#                      SERVER_HOST (default: var_notifuse_host from the
#                      ct script, else 127.0.0.1, the tap formula service
#                      bind. Set 0.0.0.0 or a LAN address only behind a
#                      TLS reverse proxy: the Go server speaks plain HTTP.)
#   NOTIFUSE_PORT      Listen port (default: var_notifuse_port from the
#                      ct script, else 18061, the tap registry port;
#                      upstream's default is 8080)
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the only
#                      arch the standalone pipeline publishes for this
#                      package)
#   TAP_RELEASE_BASE   Tap release base override (default: the
#                      per-package notifuse-latest rolling release)
# The tap package is a self-locating launcher plus a static CGO_ENABLED=0
# Go server and the built console, notification-center, and web-analytics
# trees, mirroring upstream's Docker /app layout under
# libexec/notifuse-app. It needs no Node runtime at runtime and no
# relocation. PostgreSQL 17 or newer is required and external to the
# package; it runs in this container via the core setup_postgresql
# helpers (system database notifuse_system and user notifuse). The server
# creates that database and one database per workspace at startup, so the
# role is granted CREATEDB; schema migrations are embedded in the binary
# and run automatically at server start (there is no migrate command).
# SECRET_KEY (at least 32 bytes of key material; it encrypts stored
# provider credentials and signs sessions/API keys) and the PostgreSQL
# password are generated once into the mode-0600 per-service env file and
# never regenerated over an existing env file: rotate them casually and
# existing encrypted credentials or the matching PostgreSQL role break.
NOTIFUSE_VERSION="${NOTIFUSE_VERSION:-45.1}"
NOTIFUSE_HOST="${NOTIFUSE_HOST:-${var_notifuse_host:-127.0.0.1}}"
NOTIFUSE_PORT="${NOTIFUSE_PORT:-${var_notifuse_port:-18061}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services notifuse.env). It
# holds SECRET_KEY and the database password, so it is mode 0600.
NOTIFUSE_ENV_FILE="/opt/notifuse/notifuse.env"
NOTIFUSE_CREDS_FILE="/root/notifuse-credentials.txt"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
notifuse_host_valid() {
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

notifuse_port_valid() {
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

if ! notifuse_port_valid NOTIFUSE_PORT "$NOTIFUSE_PORT"; then
  exit 1
fi
if ! notifuse_host_valid "$NOTIFUSE_HOST"; then
  msg_error "Invalid NOTIFUSE_HOST value: $NOTIFUSE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$NOTIFUSE_VERSION" == "latest" || ! "$NOTIFUSE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$NOTIFUSE_VERSION" == *".."* ]]; then
  msg_error "Invalid NOTIFUSE_VERSION value: $NOTIFUSE_VERSION (expected an exact version such as 45.1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
notifuse_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$NOTIFUSE_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_HOST/SERVER_PORT from the env file (operator-editable after
# install), falling back to the validated defaults.
notifuse_config_host() {
  local host=""
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    host="$(notifuse_env_value SERVER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

notifuse_config_port() {
  local port=""
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    port="$(notifuse_env_value SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18061" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18061"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and localhost binds are
# probed over loopback; a specific address is probed at that address.
notifuse_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream health route. Notifuse answers
# GET /healthz with HTTP 200 while the server is serving.
notifuse_health_once() {
  local probe_url="$1" probe code
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  [[ "$code" == "200" ]]
}

notifuse_wait_for_health() {
  local probe_host port deadline probe_url
  port="$(notifuse_config_port)"
  probe_host="$(notifuse_probe_host "$(notifuse_config_host)")"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/healthz"
    ;;
  *)
    probe_url="${probe_host}:${port}/healthz"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if notifuse_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Write the mode-0600 service env file once. An existing env file is
# preserved untouched and never overwritten with freshly generated
# secrets (a new SECRET_KEY cannot decrypt stored provider credentials
# and a new database password breaks the matching PostgreSQL role).
# Every value that reaches printf here is validated above, generated
# hex/base64, or the fixed DB settings.
notifuse_write_env_file() {
  local secret_key="$1" db_password="$2" host="$3" port="$4"
  local env_file="${5:-$NOTIFUSE_ENV_FILE}"
  if [[ -e "$env_file" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$env_file")"
  (
    umask 077
    {
      printf '# Notifuse service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart notifuse\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# database password breaks the matching PostgreSQL role and a new\n'
      printf '# SECRET_KEY cannot decrypt stored provider credentials or signs sessions out.\n'
      printf 'SECRET_KEY=%s\n' "$secret_key"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_USER=notifuse\n'
      printf 'DB_PASSWORD=%s\n' "$db_password"
      printf 'DB_NAME=notifuse_system\n'
      printf 'DB_SSLMODE=disable\n'
      printf 'SERVER_HOST=%s\n' "$host"
      printf 'SERVER_PORT=%s\n' "$port"
      printf '# Optional: paid NOTIFUSE_LICENSE_KEY for the eight Licensed Features.\n'
      printf '# Optional: GEOIP_DB_PATH for a fresher GeoLite2-City database; the\n'
      printf '# shipped copy under the keg is replaced on upgrades.\n'
      printf '# The optional inbound SMTP bridge stays off: do not set\n'
      printf '# SMTP_BRIDGE_ENABLED unless intended (its SMTP_BRIDGE_PORT listener,\n'
      printf '# default 587, is separate from the SERVER_PORT HTTP listener).\n'
    } >"$env_file"
  )
  chmod 600 "$env_file"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (notifuse-latest / notifuse-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# notifuse standalone artifact is published this fails closed and
# activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/notifuse-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Notifuse from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"45.1":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install notifuse "$NOTIFUSE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of notifuse failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=notifuse); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/notifuse/current/bin/notifuse ]]; then
  msg_error "Tap package activated but /opt/notifuse/current/bin/notifuse is missing or not executable."
  exit 1
fi
ln -sf /opt/notifuse/current/bin/notifuse /usr/local/bin/notifuse
msg_ok "Installed Notifuse from the tap ($(notifuse --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Notifuse service environment and PostgreSQL database"
if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role and a new SECRET_KEY
  # cannot decrypt provider credentials already stored in the database.
  # PostgreSQL and its role persist across reinstalls, so the preserved
  # env file is used as-is.
  msg_info "Existing ${NOTIFUSE_ENV_FILE} preserved; secrets not regenerated"
else
  notifuse_db_password="$(openssl rand -hex 32)"
  notifuse_secret_key="$(openssl rand -base64 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$NOTIFUSE_CREDS_FILE"
  )
  PG_DB_NAME="notifuse_system" PG_DB_USER="notifuse" PG_DB_PASS="$notifuse_db_password" PG_DB_CREDS_FILE="$NOTIFUSE_CREDS_FILE" setup_postgresql_db
  # The server creates the system database named by DB_NAME and one
  # database per workspace at startup, so DB_USER needs CREATEDB (pure-Go
  # lib/pq driver, no bundled database).
  $STD sudo -u postgres psql -c "ALTER ROLE notifuse CREATEDB;"
  chmod 600 "$NOTIFUSE_CREDS_FILE"
  notifuse_write_env_file "$notifuse_secret_key" "$notifuse_db_password" "$NOTIFUSE_HOST" "$NOTIFUSE_PORT" "$NOTIFUSE_ENV_FILE"
  unset notifuse_secret_key notifuse_db_password
  msg_ok "Generated Notifuse SECRET_KEY and PostgreSQL password into the mode-0600 env file and ${NOTIFUSE_CREDS_FILE} (never printed)"
fi
chmod 600 "$NOTIFUSE_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$NOTIFUSE_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$NOTIFUSE_CREDS_FILE"
  )
fi
if ! grep -q '^SECRET_KEY=' "$NOTIFUSE_CREDS_FILE" 2>/dev/null; then
  ops_secret_key="$(notifuse_env_value SECRET_KEY)"
  ops_db_password="$(notifuse_env_value DB_PASSWORD)"
  ops_server_host="$(notifuse_env_value SERVER_HOST)"
  ops_server_port="$(notifuse_env_value SERVER_PORT)"
  (
    umask 077
    {
      printf '# Notifuse operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$NOTIFUSE_ENV_FILE"
      printf 'SECRET_KEY=%s\n' "$ops_secret_key"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_USER=notifuse\n'
      printf 'DB_PASSWORD=%s\n' "$ops_db_password"
      printf 'DB_NAME=notifuse_system\n'
      printf 'DB_SSLMODE=disable\n'
      printf 'SERVER_HOST=%s\n' "$ops_server_host"
      printf 'SERVER_PORT=%s\n' "$ops_server_port"
    } >>"$NOTIFUSE_CREDS_FILE"
  )
  unset ops_secret_key ops_db_password ops_server_host ops_server_port
  msg_ok "Wrote operator credentials to ${NOTIFUSE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$NOTIFUSE_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/notifuse.service
[Unit]
Description=Notifuse self-hosted email marketing platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${NOTIFUSE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/notifuse
WorkingDirectory=/opt/notifuse
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q notifuse
systemctl restart notifuse
msg_ok "Created Service"

msg_info "Waiting for Notifuse health probe"
if ! notifuse_wait_for_health; then
  msg_error "Notifuse did not pass the /healthz probe within 180 seconds on $(notifuse_config_host):$(notifuse_config_port). Check: journalctl -u notifuse"
  exit 1
fi
msg_ok "Notifuse health probe passed"

case "$(notifuse_config_host)" in
127.* | localhost)
  msg_info "Note: Notifuse binds loopback ($(notifuse_config_host):$(notifuse_config_port)) in plain HTTP. For LAN or public use set SERVER_HOST/SERVER_PORT in ${NOTIFUSE_ENV_FILE}, put a TLS reverse proxy in front (the packaged Go server has no TLS listener configured), and restart: systemctl restart notifuse."
  ;;
*)
  msg_info "Warning: Notifuse binds $(notifuse_config_host):$(notifuse_config_port) in plain HTTP (the packaged Go server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no application account is seeded. Finish the setup wizard at /setup on first run to create the root account, API endpoint, and sender/email-provider settings (SES, Mailgun, Postmark, SendGrid, SMTP, and others)."
msg_info "Note: the optional inbound SMTP bridge is off by default; do not set SMTP_BRIDGE_ENABLED in ${NOTIFUSE_ENV_FILE} unless intended (its SMTP_BRIDGE_PORT listener, default 587, is separate from the HTTP port). Mode 600 of the env file is the systemd EnvironmentFile condition; the unit itself is 0644 but contains no secret values."
msg_info "Note: v45.1 is BUSL-1.1 for the main work (production use granted except eight Licensed Features that require a paid NOTIFUSE_LICENSE_KEY: more than three workspaces, granular permissions, SES-tenant provisioning, OIDC SSO, multilingual template variants, audit-log recording, retention policies, custom branding) and AGPL-3.0-or-later for web_analytics_sdk/ only."

motd_ssh
customize
cleanup_lxc
