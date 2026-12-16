#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pentacent/keila

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Keila settings. All values can be preset for unattended installs.
#   KEILA_VERSION       Tap package version (default: 0.40.2, the exact
#                       version pinned by homebrew-tap pkg/packages.json
#                       and its formula; "latest" is refused because the
#                       per-package keila-latest manifest is
#                       releases-shaped)
#   KEILA_PORT          Listen port written to the env file as PORT
#                       (default: var_keila_port from the ct script,
#                       else 18040, the tap registry port; upstream
#                       default is 4000). Keila has no host knob
#                       upstream (Phoenix http port only), so PORT binds
#                       all interfaces rather than loopback.
#   KEILA_URL_HOST      Public hostname written to the env file as
#                       URL_HOST (default: var_keila_url_host from the
#                       ct script, else localhost). Set it to the public
#                       hostname served by your TLS reverse proxy so
#                       unsubscribe and form links point at that host.
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes for
#                       this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package keila-latest rolling release)
# The tap package is the full Elixir/Phoenix mix release tree (Erlang
# runtime included) built from the pinned 0.40.2 source tarball, with
# bin/keila as a self-locating launcher. PostgreSQL is external to the
# package and runs in this container via the core setup_postgresql
# helpers (database and user "keila"); the packaged production config
# sets :skip_migrations, so the server never migrates or seeds on start.
# The installer runs Keila.ReleaseTasks.init() once (migrate + seed the
# root account) and the updater runs Keila.ReleaseTasks.migrate() after
# each package swap. DB_URL, SECRET_KEY_BASE, and the seeded root
# account credentials are generated once into the mode-0600 env file and
# never regenerated over an existing env file. MAILER_SMTP_HOST,
# MAILER_SMTP_FROM_EMAIL, and MAILER_SMTP_PASSWORD are seeded as
# clearly marked placeholders so the server boots and answers its login
# probe; the operator replaces them with a real SMTP relay before
# sending campaigns. The standalone tarball bundles the openssl@4,
# ncurses, and zlib-ng-compat shared libraries under lib/; the host
# provides glibc (libc/libm) and libstdc++.so.6, so libstdc++6 is
# installed below.
KEILA_VERSION="${KEILA_VERSION:-0.40.2}"
KEILA_PORT="${KEILA_PORT:-${var_keila_port:-18040}}"
KEILA_URL_HOST="${KEILA_URL_HOST:-${var_keila_url_host:-localhost}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable paths outside the versioned tap keg. The env file holds the
# database password, SECRET_KEY_BASE, and seeded root account password,
# so it is mode 0600. KEILA_VAR pins uploads and the Erlang distribution
# cookie under the stable var tree instead of inside the versioned keg.
KEILA_ROOT="/opt/keila"
KEILA_ENV_FILE="/opt/keila/keila.env"
KEILA_CREDS_FILE="/root/keila-credentials.txt"
KEILA_VAR_DIR="/opt/keila/var/keila"
KEILA_UPLOADS_DIR="/opt/keila/var/keila/uploads"
KEILA_CURRENT_BIN="/opt/keila/current/bin/keila"
KEILA_LINK_BIN="/usr/local/bin/keila"
KEILA_DEFAULT_PORT="18040"
KEILA_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/keila-latest"

# Port must be an all-digit value in 1-65535.
keila_port_valid() {
  local value="$1"
  case "$value" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit value passes; the range check below applies.
    ;;
  esac
  ((value >= 1 && value <= 65535))
}

# Bare public hostname, per-label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens.
keila_url_host_valid() {
  local host="$1"
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

# Exact version only (no "latest", no traversal): the releases-shaped
# per-package manifest cannot resolve latest through tap-pkg.func.
keila_version_valid() {
  local value="$1"
  if [[ "$value" == "latest" || "$value" == *".."* ]]; then
    return 1
  fi
  [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

if ! keila_port_valid "$KEILA_PORT"; then
  msg_error "Invalid KEILA_PORT value: $KEILA_PORT (expected a port number 1-65535)"
  exit 1
fi
if ! keila_url_host_valid "$KEILA_URL_HOST"; then
  msg_error "Invalid KEILA_URL_HOST value: $KEILA_URL_HOST (expected a bare public hostname such as newsletter.example.com, no scheme or path)"
  exit 1
fi
if ! keila_version_valid "$KEILA_VERSION"; then
  msg_error "Invalid KEILA_VERSION value: $KEILA_VERSION (expected an exact version such as 0.40.2)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed key names.
keila_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KEILA_ENV_FILE" 2>/dev/null | tail -n 1
}

# PORT from the env file (operator-editable after install), falling
# back to the tap registry port 18040 when unset or malformed.
keila_env_port() {
  local port=""
  if [[ -s "$KEILA_ENV_FILE" ]]; then
    port="$(keila_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$KEILA_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KEILA_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# One bounded probe of the login page. Keila has no dedicated health
# endpoint; GET /auth/login answers HTTP 200 once Phoenix is serving
# and the database connection works.
keila_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

keila_wait_for_health() {
  local port deadline probe_url
  port="$(keila_env_port)"
  probe_url="http://127.0.0.1:${port}/auth/login"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if keila_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run a Keila release command with the env file loaded. Values are read
# without sourcing or eval so special characters in operator-edited
# SMTP passwords stay intact and are never printed.
keila_run_eval() {
  local expression="$1" line key value
  if [[ ! -s "$KEILA_ENV_FILE" ]]; then
    return 1
  fi
  (
    set -e
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
      '' | '#'*)
        continue
        ;;
      *=*)
        key="${line%%=*}"
        value="${line#*=}"
        ;;
      *)
        continue
        ;;
      esac
      case "$key" in
      [A-Za-z_][A-Za-z0-9_]*)
        export "${key}=${value}"
        ;;
      *)
        continue
        ;;
      esac
    done <"$KEILA_ENV_FILE"
    keila eval "$expression"
  )
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libstdc++6 \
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
# releases (keila-latest / keila-<version>), so point tap-pkg at the
# per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value. Until the keila standalone artifact
# is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="$KEILA_RELEASE_BASE"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Keila from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.40.2":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install keila "$KEILA_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of keila failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=keila); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x "$KEILA_CURRENT_BIN" ]]; then
  msg_error "Tap package activated but ${KEILA_CURRENT_BIN} is missing or not executable."
  exit 1
fi
ln -sf "$KEILA_CURRENT_BIN" "$KEILA_LINK_BIN"
msg_ok "Installed Keila from the tap ($(keila --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Keila state directory"
mkdir -p "$KEILA_UPLOADS_DIR"
chmod 700 "$KEILA_ROOT" "$KEILA_VAR_DIR" "$KEILA_UPLOADS_DIR"
msg_ok "Created state directory"

msg_info "Seeding Keila service environment and PostgreSQL database"
if [[ -s "$KEILA_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new
  # database password breaks the running PostgreSQL role, a new
  # SECRET_KEY_BASE invalidates signed sessions and LiveView tokens,
  # and a new KEILA_PASSWORD no longer matches the seeded root account.
  msg_info "Existing ${KEILA_ENV_FILE} preserved; secrets not regenerated"
else
  keila_db_password="$(openssl rand -hex 32)"
  keila_secret_key_base="$(openssl rand -hex 48)"
  keila_root_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$KEILA_CREDS_FILE"
  )
  PG_DB_NAME="keila" PG_DB_USER="keila" PG_DB_PASS="$keila_db_password" PG_DB_CREDS_FILE="$KEILA_CREDS_FILE" setup_postgresql_db
  chmod 600 "$KEILA_CREDS_FILE"
  keila_database_url="postgres://keila:${keila_db_password}@127.0.0.1:5432/keila"
  (
    umask 077
    {
      printf '# Keila service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart keila\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# DB_URL password breaks the PostgreSQL role and a new SECRET_KEY_BASE\n'
      printf '# invalidates sessions and LiveView tokens.\n'
      printf 'DB_URL=%s\n' "$keila_database_url"
      printf 'SECRET_KEY_BASE=%s\n' "$keila_secret_key_base"
      printf 'KEILA_VAR=%s\n' "$KEILA_VAR_DIR"
      printf 'USER_CONTENT_DIR=%s\n' "$KEILA_UPLOADS_DIR"
      printf 'PORT=%s\n' "$KEILA_PORT"
      printf 'KEILA_USER=root@localhost\n'
      printf 'KEILA_PASSWORD=%s\n' "$keila_root_password"
      printf 'URL_HOST=%s\n' "$KEILA_URL_HOST"
      printf '# Required system mailer settings: replace these placeholders with a\n'
      printf '# real SMTP relay and sender before sending campaigns or password resets.\n'
      printf 'MAILER_SMTP_HOST=replace-with-smtp-host\n'
      printf 'MAILER_SMTP_PORT=587\n'
      printf 'MAILER_SMTP_FROM_EMAIL=noreply@example.com\n'
      printf 'MAILER_SMTP_USER=noreply@example.com\n'
      printf 'MAILER_SMTP_PASSWORD=replace-with-smtp-password\n'
    } >"$KEILA_ENV_FILE"
  )
  unset keila_db_password keila_secret_key_base keila_root_password keila_database_url
  msg_ok "Generated Keila secrets into ${KEILA_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$KEILA_ENV_FILE"

# Operator copy of the generated credentials for root access inside the
# container. Values are read back from the env file and written without
# ever being printed to the terminal or journal.
if [[ ! -s "$KEILA_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$KEILA_CREDS_FILE"
  )
fi
if ! grep -q '^KEILA_PASSWORD=' "$KEILA_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(keila_env_value DB_URL)"
  ops_secret_key_base="$(keila_env_value SECRET_KEY_BASE)"
  ops_root_password="$(keila_env_value KEILA_PASSWORD)"
  (
    umask 077
    {
      printf '# Keila operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$KEILA_ENV_FILE"
      printf 'DB_URL=%s\n' "$ops_database_url"
      printf 'SECRET_KEY_BASE=%s\n' "$ops_secret_key_base"
      printf 'KEILA_USER=root@localhost\n'
      printf 'KEILA_PASSWORD=%s\n' "$ops_root_password"
      printf '# Reuse exactly these values for existing PostgreSQL data and users.\n'
    } >>"$KEILA_CREDS_FILE"
  )
  unset ops_database_url ops_secret_key_base ops_root_password
  msg_ok "Wrote operator credentials to ${KEILA_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$KEILA_CREDS_FILE"

msg_info "Initializing Keila database (Keila.ReleaseTasks.init())"
if ! keila_run_eval "Keila.ReleaseTasks.init()"; then
  msg_error "Keila.ReleaseTasks.init() failed; the service was not enabled. Fix the database/env cause and re-run the installer (migrations are idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "Keila database initialized and root account seeded"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/keila.service
[Unit]
Description=Keila newsletter tool (Elixir/Phoenix mix release)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${KEILA_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${KEILA_LINK_BIN} start
WorkingDirectory=${KEILA_ROOT}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q keila
systemctl restart keila
msg_ok "Created Service"

msg_info "Waiting for Keila login probe"
if ! keila_wait_for_health; then
  msg_error "Keila did not pass the /auth/login probe within 180 seconds on port $(keila_env_port). Check: journalctl -u keila"
  exit 1
fi
msg_ok "Keila login probe passed"

msg_info "Warning: the service binds ALL interfaces on port $(keila_env_port) (upstream has no host knob; PORT only). Do not expose it raw to the internet: front it with a TLS reverse proxy on your public hostname and a host firewall."
if [[ "$KEILA_URL_HOST" == "localhost" ]]; then
  msg_info "Warning: URL_HOST is the placeholder localhost, so unsubscribe and form links point at localhost. Set URL_HOST (and URL_SCHEMA/URL_PORT as needed) to your public hostname in ${KEILA_ENV_FILE}, then restart: systemctl restart keila"
fi
msg_info "Note: the seeded root account is root@localhost with a generated password stored only in ${KEILA_ENV_FILE} and ${KEILA_CREDS_FILE} (both mode 0600, root only; never printed). Log in at /auth/login and change the credentials promptly. Replace the MAILER_SMTP_HOST, MAILER_SMTP_FROM_EMAIL, and MAILER_SMTP_PASSWORD placeholders with your real SMTP relay settings before sending campaigns."
msg_info "Note: uploads and the Erlang distribution cookie live under ${KEILA_VAR_DIR} (KEILA_VAR), outside the versioned tap keg, so package updates preserve them. Updates pin exact version ${KEILA_VERSION} because the per-package keila-latest manifest is releases-shaped."

motd_ssh
customize
cleanup_lxc
