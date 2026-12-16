#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/plausible/analytics

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Plausible CE (Community Edition) settings. All values can be preset
# for unattended installs.
#   PLAUSIBLE_VERSION   Tap package version (default: 3.2.2, the
#                       version pinned by the homebrew-tap formula and
#                       pkg/packages.json; must be an exact version --
#                       "latest" is refused because the per-package
#                       plausible-latest release ships a releases-shaped
#                       manifest that tap-pkg latest resolution cannot
#                       read). Keep the pin in step with the tap package.
#   PLAUSIBLE_HOST      Listen address written to LISTEN_IP in the env
#                       file (default: var_plausible_host from the ct
#                       script, else 127.0.0.1, the tap formula service
#                       bind. Set 0.0.0.0 or a LAN address only behind a
#                       TLS reverse proxy: Plausible speaks plain HTTP
#                       on this bind.)
#   PLAUSIBLE_PORT      Listen port written to HTTP_PORT (default:
#                       var_plausible_port from the ct script, else
#                       18131, the tap registry port; upstream Docker
#                       default is 8000)
#   PLAUSIBLE_BASE_URL  Public origin written to BASE_URL (default:
#                       var_plausible_base_url from the ct script, else
#                       http://127.0.0.1:18131, the loopback launcher
#                       default). Plausible reads BASE_URL at runtime:
#                       it is baked into generated URLs/cookies at boot,
#                       so changing it later needs a matching TLS proxy
#                       and service restart.
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package plausible-latest rolling release)
# The tap package is a self-locating launcher plus the Elixir/Phoenix
# release (bundled ERTS, DB-IP country-lite geodb, bundled openssl@4
# libcrypto.so.4/libssl.so.4 closure). PostgreSQL 16 and ClickHouse
# 24.12 are required upstream and both run in this container:
# PostgreSQL via the core setup_postgresql helpers (database
# plausible_db, user plausible), ClickHouse from the official apt repo
# (database plausible_events_db, default user password generated).
# Passwords and SECRET_KEY_BASE are generated once (openssl rand -hex
# 32; SECRET_KEY_BASE is 64 bytes) into /opt/plausible/plausible.env
# (mode 0600) and are never printed or regenerated over an existing env
# file: a new database/ClickHouse password breaks the matching role or
# client auth, and a new SECRET_KEY_BASE invalidates sessions, encrypted
# values and derived TOTP keys. Migrations are applied once before the
# service is enabled (Plausible.Release.interweave_migrate via
# 'plausible migrate', mirroring upstream's 'db migrate') and on every
# update; upstream's dev/test fixture seeds are never run.
PLAUSIBLE_VERSION="${PLAUSIBLE_VERSION:-3.2.2}"
PLAUSIBLE_HOST="${PLAUSIBLE_HOST:-${var_plausible_host:-127.0.0.1}}"
PLAUSIBLE_PORT="${PLAUSIBLE_PORT:-${var_plausible_port:-18131}}"
PLAUSIBLE_BASE_URL="${PLAUSIBLE_BASE_URL:-${var_plausible_base_url:-}}"
PLAUSIBLE_CLICKHOUSE_PORT="${PLAUSIBLE_CLICKHOUSE_PORT:-8123}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services env file). It
# holds the database/ClickHouse passwords and SECRET_KEY_BASE, so it is
# mode 0600. The launcher default var tree is <package>/var/plausible
# inside the version directory, which a tap update would orphan;
# DATA_DIR/TMPDIR in the env file pin the stable path instead.
PLAUSIBLE_VAR_DIR="/opt/plausible/var/plausible"
PLAUSIBLE_ENV_FILE="/opt/plausible/plausible.env"
PLAUSIBLE_CREDS_FILE="/root/plausible-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
plausible_host_valid() {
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

plausible_port_valid() {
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

if ! plausible_port_valid PLAUSIBLE_PORT "$PLAUSIBLE_PORT"; then
  exit 1
fi
if ! plausible_port_valid PLAUSIBLE_CLICKHOUSE_PORT "$PLAUSIBLE_CLICKHOUSE_PORT"; then
  exit 1
fi
if ((PLAUSIBLE_PORT == PLAUSIBLE_CLICKHOUSE_PORT)); then
  msg_error "PLAUSIBLE_PORT and PLAUSIBLE_CLICKHOUSE_PORT must differ (got $PLAUSIBLE_PORT and $PLAUSIBLE_CLICKHOUSE_PORT)"
  exit 1
fi
if ! plausible_host_valid "$PLAUSIBLE_HOST"; then
  msg_error "Invalid PLAUSIBLE_HOST value: $PLAUSIBLE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$PLAUSIBLE_VERSION" == "latest" || ! "$PLAUSIBLE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PLAUSIBLE_VERSION" == *".."* ]]; then
  msg_error "Invalid PLAUSIBLE_VERSION value: $PLAUSIBLE_VERSION (expected an exact version such as 3.2.2)"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no
# hostname was preset. A bare IP keeps this default free of any
# clear-text scheme literal in variable position; the launcher needs
# the full origin, so the scheme is attached exactly once here.
if [[ -z "$PLAUSIBLE_BASE_URL" ]]; then
  PLAUSIBLE_BASE_URL="http://127.0.0.1:${PLAUSIBLE_PORT}"
fi
if [[ ! "$PLAUSIBLE_BASE_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid PLAUSIBLE_BASE_URL value: $PLAUSIBLE_BASE_URL (expected a bare http(s) origin such as https://analytics.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
plausible_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PLAUSIBLE_ENV_FILE" 2>/dev/null | tail -n 1
}

# LISTEN_IP/HTTP_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
plausible_env_host() {
  local host=""
  if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
    host="$(plausible_env_value LISTEN_IP)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$PLAUSIBLE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

plausible_env_port() {
  local port=""
  if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
    port="$(plausible_env_value HTTP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$PLAUSIBLE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PLAUSIBLE_PORT"
  fi
  printf '%s\n' "$port"
}

# Extract the ClickHouse default-user password from the URL stored in
# the env file (generated as hex, so no percent-encoding or @ delimiter
# ambiguity). Never prints anything else from the file.
plausible_clickhouse_password() {
  local url
  url="$(plausible_env_value CLICKHOUSE_DATABASE_URL)"
  if [[ "$url" == *"://default:"*"@"* ]]; then
    url="${url#*://default:}"
    printf '%s\n' "${url%%@*}"
  fi
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
plausible_probe_host() {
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

# One bounded liveness probe. Upstream exposes GET
# /api/system/health/live answering HTTP 200 with JSON {"ok":true}
# (liveness does not query PostgreSQL/ClickHouse; migrations run before
# the service is enabled and on every update). Check both the status and
# body tokens.
plausible_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto "=${probe_url%%://*}" --proto-redir "=${probe_url%%://*}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"ok"'* && "$body" == *'true'* ]]
}

plausible_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(plausible_probe_host "$(plausible_env_host)")"
  port="$(plausible_env_port)"
  local probe_scheme="${PLAUSIBLE_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PLAUSIBLE_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/api/system/health/live"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if plausible_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Bounded ClickHouse readiness probe: the HTTP interface answers
# GET /ping with "Ok." once it is serving.
plausible_wait_for_clickhouse() {
  local deadline code
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s --connect-timeout 2 --max-time 5 "http://127.0.0.1:${PLAUSIBLE_CLICKHOUSE_PORT}/ping" 2>/dev/null || true)"
    if [[ "$code" == "Ok."* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Ensure the ClickHouse events database exists and the default user is
# protected by the env-file password. On a fresh server the default user
# has no password, so create the database and set the password via the
# no-password local connection; on reinstall/update the password is
# already set, so authenticate with CLICKHOUSE_PASSWORD from the
# environment (never on the command line or printed) and make sure the
# database exists. Any third state (a different password already set)
# fails closed.
plausible_configure_clickhouse() {
  local password="$1"
  local native_port="${PLAUSIBLE_CLICKHOUSE_NATIVE_PORT:-9000}"
  if [[ -z "$password" ]]; then
    return 1
  fi
  if clickhouse-client --host 127.0.0.1 --port "$native_port" --query "SELECT 1" >/dev/null 2>&1; then
    clickhouse-client --host 127.0.0.1 --port "$native_port" \
      --query "CREATE DATABASE IF NOT EXISTS plausible_events_db" || return 1
    # The password is generated hex, so it cannot carry quotes here.
    clickhouse-client --host 127.0.0.1 --port "$native_port" \
      --query "ALTER USER default IDENTIFIED WITH sha256_password BY '${password}'" || return 1
  elif CLICKHOUSE_PASSWORD="$password" clickhouse-client --host 127.0.0.1 --port "$native_port" --query "SELECT 1" >/dev/null 2>&1; then
    CLICKHOUSE_PASSWORD="$password" clickhouse-client --host 127.0.0.1 --port "$native_port" \
      --query "CREATE DATABASE IF NOT EXISTS plausible_events_db" || return 1
  else
    return 1
  fi
}

# Run the bundled Plausible migration task (interweave_migrate over the
# PostgreSQL and ClickHouse repos, idempotent) through the launcher with
# the private env file; never prints the database URLs or secrets.
plausible_run_migrate() {
  PLAUSIBLE_ENV_FILE="$PLAUSIBLE_ENV_FILE" /usr/local/bin/plausible migrate
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  gnupg \
  jq \
  libncurses6 \
  libncursesw6 \
  libstdc++6 \
  libtinfo6 \
  openssl \
  zlib1g \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing ClickHouse"
# Same apt repository shape as install/rybbit-install.sh and
# install/signoz-install.sh. ClickHouse listens on loopback by
# default, which is all the single-host layout below needs: nothing
# else in this container is reachable from outside except Plausible on
# the tap registry port.
curl -fsSL "${CURL_HTTPS_OPTS[@]}" "https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key" | gpg --dearmor -o /usr/share/keyrings/clickhouse-keyring.gpg
cat <<EOF >/etc/apt/sources.list.d/clickhouse.sources
Types: deb
URIs: https://packages.clickhouse.com/deb
Suites: stable
Components: main
Architectures: $(arch_resolve)
Signed-By: /usr/share/keyrings/clickhouse-keyring.gpg
EOF
apt_update_safe
export DEBIAN_FRONTEND=noninteractive
$STD apt install -y clickhouse-server clickhouse-client
$STD systemctl enable -q --now clickhouse-server
msg_info "Waiting for ClickHouse to become healthy"
if ! plausible_wait_for_clickhouse; then
  msg_error "ClickHouse did not become healthy within 120 seconds on 127.0.0.1:${PLAUSIBLE_CLICKHOUSE_PORT}. Check: journalctl -u clickhouse-server"
  exit 1
fi
msg_ok "Installed ClickHouse"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (plausible-latest / plausible-<version>), so point tap-pkg at
# the per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value. Until the plausible standalone
# artifact is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/plausible-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Plausible from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"3.2.2":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install plausible "$PLAUSIBLE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of plausible failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=plausible); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/plausible/current/bin/plausible ]]; then
  msg_error "Tap package activated but /opt/plausible/current/bin/plausible is missing or not executable."
  exit 1
fi
ln -sf /opt/plausible/current/bin/plausible /usr/local/bin/plausible
msg_ok "Installed Plausible from the tap ($(plausible --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Plausible state directory"
mkdir -p "$PLAUSIBLE_VAR_DIR/tmp"
chmod 700 "$PLAUSIBLE_VAR_DIR" "$PLAUSIBLE_VAR_DIR/tmp"
msg_ok "Created state directory"

msg_info "Seeding Plausible service environment and databases"
if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the PostgreSQL
  # role, ClickHouse default user password and SECRET_KEY_BASE already
  # agree on the values stored there, and a new SECRET_KEY_BASE would
  # invalidate existing sessions/encrypted values/TOTP seeds. The
  # datastores and roles persist across reinstalls; the preserved env
  # file is used as-is.
  msg_info "Existing ${PLAUSIBLE_ENV_FILE} preserved; secrets not regenerated"
else
  plausible_pg_password="$(openssl rand -hex 32)"
  plausible_clickhouse_secret="$(openssl rand -hex 32)"
  plausible_secret_key_base="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$PLAUSIBLE_CREDS_FILE"
  )
  PG_DB_NAME="plausible_db" PG_DB_USER="plausible" PG_DB_PASS="$plausible_pg_password" PG_DB_CREDS_FILE="$PLAUSIBLE_CREDS_FILE" setup_postgresql_db
  chmod 600 "$PLAUSIBLE_CREDS_FILE"
  (
    umask 077
    {
      printf '# Plausible Community Edition service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart plausible\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# SECRET_KEY_BASE invalidates sessions, encrypted values and TOTP seeds,\n'
      printf '# and a new database/ClickHouse password breaks the matching role/client.\n'
      printf 'BASE_URL=%s\n' "$PLAUSIBLE_BASE_URL"
      printf 'SECRET_KEY_BASE=%s\n' "$plausible_secret_key_base"
      printf 'DATABASE_URL=postgres://plausible:%s@127.0.0.1:5432/plausible_db\n' "$plausible_pg_password"
      printf 'CLICKHOUSE_DATABASE_URL=http://default:%s@127.0.0.1:%s/plausible_events_db\n' "$plausible_clickhouse_secret" "$PLAUSIBLE_CLICKHOUSE_PORT"
      printf 'LISTEN_IP=%s\n' "$PLAUSIBLE_HOST"
      printf 'HTTP_PORT=%s\n' "$PLAUSIBLE_PORT"
      printf 'ENVIRONMENT=prod\n'
      printf 'SELFHOST=true\n'
      printf 'DISABLE_REGISTRATION=invite_only\n'
      printf 'DATA_DIR=%s\n' "$PLAUSIBLE_VAR_DIR"
      printf 'PERSISTENT_CACHE_DIR=%s\n' "$PLAUSIBLE_VAR_DIR"
      printf 'TMPDIR=%s/tmp\n' "$PLAUSIBLE_VAR_DIR"
      printf '# Optional: MAILER_ADAPTER/SMTP_* for email reports, GOOGLE_CLIENT_ID/\n'
      printf '# GOOGLE_CLIENT_SECRET for Search Console, MAXMIND_LICENSE_KEY or\n'
      printf '# IP_GEOLOCATION_DB for city geolocation. The release ships a DB-IP\n'
      printf '# country-lite database as its default geolocation source.\n'
    } >"$PLAUSIBLE_ENV_FILE"
  )
  unset plausible_pg_password plausible_clickhouse_secret plausible_secret_key_base
  msg_ok "Generated Plausible secrets into ${PLAUSIBLE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PLAUSIBLE_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$PLAUSIBLE_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$PLAUSIBLE_CREDS_FILE"
  )
fi
if ! grep -q '^SECRET_KEY_BASE=' "$PLAUSIBLE_CREDS_FILE" 2>/dev/null; then
  ops_base_url="$(plausible_env_value BASE_URL)"
  ops_secret_key_base="$(plausible_env_value SECRET_KEY_BASE)"
  ops_database_url="$(plausible_env_value DATABASE_URL)"
  ops_clickhouse_database_url="$(plausible_env_value CLICKHOUSE_DATABASE_URL)"
  (
    umask 077
    {
      printf '# Plausible operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$PLAUSIBLE_ENV_FILE"
      printf 'BASE_URL=%s\n' "$ops_base_url"
      printf 'SECRET_KEY_BASE=%s\n' "$ops_secret_key_base"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'CLICKHOUSE_DATABASE_URL=%s\n' "$ops_clickhouse_database_url"
      printf '# Never rotate SECRET_KEY_BASE casually: sessions, encrypted values and TOTP seeds depend on it.\n'
    } >>"$PLAUSIBLE_CREDS_FILE"
  )
  unset ops_base_url ops_secret_key_base ops_database_url ops_clickhouse_database_url
  msg_ok "Wrote operator credentials to ${PLAUSIBLE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PLAUSIBLE_CREDS_FILE"

msg_info "Configuring ClickHouse access"
plausible_clickhouse_secret="$(plausible_clickhouse_password)"
if [[ -z "$plausible_clickhouse_secret" ]]; then
  msg_error "CLICKHOUSE_DATABASE_URL in ${PLAUSIBLE_ENV_FILE} does not carry a default-user password; refusing to configure ClickHouse."
  exit 1
fi
if ! plausible_configure_clickhouse "$plausible_clickhouse_secret"; then
  msg_error "Failed to configure ClickHouse (database plausible_events_db / default-user password). Check: journalctl -u clickhouse-server"
  unset plausible_clickhouse_secret
  exit 1
fi
unset plausible_clickhouse_secret
msg_ok "ClickHouse access configured (default user password set, plausible_events_db ensured)"

msg_info "Running Plausible database migrations (plausible migrate)"
if ! plausible_run_migrate; then
  msg_error "plausible migrate failed; the service was not enabled. Fix the database/env cause and re-run the installer (the migration is idempotent). Check: journalctl -u postgresql -u clickhouse-server"
  exit 1
fi
msg_ok "Plausible database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/plausible.service
[Unit]
Description=Plausible Community Edition privacy-friendly web analytics
After=network-online.target postgresql.service clickhouse-server.service
Wants=network-online.target postgresql.service clickhouse-server.service

[Service]
Type=simple
EnvironmentFile=${PLAUSIBLE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/plausible
WorkingDirectory=/opt/plausible
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q plausible
systemctl restart plausible
msg_ok "Created Service"

msg_info "Waiting for Plausible health probe"
if ! plausible_wait_for_health; then
  msg_error "Plausible did not pass the /api/system/health/live probe within 180 seconds on $(plausible_env_host):$(plausible_env_port). Check: journalctl -u plausible"
  exit 1
fi
msg_ok "Plausible health probe passed"

case "$(plausible_env_host)" in
127.* | localhost)
  msg_info "Note: Plausible binds loopback ($(plausible_env_host):$(plausible_env_port)) in plain HTTP. For LAN or public use set LISTEN_IP/HTTP_PORT in ${PLAUSIBLE_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart plausible. Set BASE_URL to the matching public origin (https://...) and restart as well; Plausible has no TLS listener configured in this package (CE's certbot path is not bundled)."
  ;;
*)
  msg_info "Warning: Plausible binds $(plausible_env_host):$(plausible_env_port) in plain HTTP (no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$PLAUSIBLE_BASE_URL" == "http://127.0.0.1:${PLAUSIBLE_PORT}" ]]; then
  msg_info "Note: BASE_URL is the loopback default ${PLAUSIBLE_BASE_URL}. Set PLAUSIBLE_BASE_URL (or var_plausible_base_url / BASE_URL in ${PLAUSIBLE_ENV_FILE}) to your public origin before using real sites; BASE_URL is read at boot, so changing it later needs a restart with a matching TLS proxy."
fi
msg_info "Note: PostgreSQL 16 (plausible_db, user plausible) and ClickHouse 24.12 (plausible_events_db, default user) run in this container; generated passwords and SECRET_KEY_BASE live only in ${PLAUSIBLE_ENV_FILE} and ${PLAUSIBLE_CREDS_FILE} (mode 0600) and are never printed. Back them up together with the PostgreSQL and ClickHouse data."
msg_info "Note: open BASE_URL and create the first account: on first launch with no users registration is allowed even though DISABLE_REGISTRATION defaults to invite_only. After creating the admin, signups stay invite-only unless DISABLE_REGISTRATION is changed in ${PLAUSIBLE_ENV_FILE}."
msg_info "Note: updates via /usr/bin/update use the exact pinned version ${PLAUSIBLE_VERSION} (the per-package plausible-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; keep the pin in step with homebrew-tap pkg/packages.json), re-run plausible migrate with the new keg, restart, and gate on the liveness probe, rolling back to the previous version when migration, restart, or probe fails."
msg_info "Note: licence is AGPL-3.0-or-later for Plausible Community Edition (tracker script MIT); review upstream terms before use."

motd_ssh
customize
cleanup_lxc
