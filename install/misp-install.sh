#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MISP/MISP

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MISP settings. All values can be preset for unattended installs.
#   MISP_VERSION       Tap package version (default: 3.0.0, the version
#                      pinned by the homebrew-tap formula and
#                      pkg/packages.json; "latest" resolves from the tap
#                      manifest but the updater pins 3.0.0)
#   MISP_HOST          Loopback/bind IPv4 written to the env file as
#                      MISP_HOST (default: var_misp_host from the ct
#                      script, else 127.0.0.1, the tap formula service
#                      bind; the PHP built-in server speaks plain HTTP)
#   MISP_PORT          Listen port (default: var_misp_port from the ct
#                      script, else 18141, the tap registry port)
#   MISP_BASE_URL      Public origin written as
#                      MISP_SETTING_MISP__baseurl (default:
#                      var_misp_base_url from the ct script, else the
#                      loopback origin http://127.0.0.1:18141). Set the
#                      public https origin before install for links/API
#                      URLs on a real domain.
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the only
#                      arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE   Tap release base override (default: the
#                      per-package misp-latest rolling release, or
#                      misp-<version> when a version is pinned)
# The standalone tap package contains the pure PHP/CakePHP MISP 3.0.0 app,
# its 18 pinned submodule trees, vendored composer production dependencies
# and the SQL baselines; the launcher deploys the app under /opt/misp/var/misp
# and renders app/Config/database.php from the mode-0600 env file on first
# setup. This installer provisions PostgreSQL 16 (core helpers; database and
# user misp, schema imported from the keg POSTGRESQL.sql baseline) and Redis
# for caching, generates the database password, admin password, security
# salt and admin auth key once into mode-0600 files and never regenerated
# them over an existing env file. MISP background workers/Supervisor, GPG
# key generation, S/MIME/email, Python STIX modules and ZeroMQ are not
# bundled; MISP_SETTING_MISP__background_jobs defaults to false.
MISP_VERSION="${MISP_VERSION:-3.0.0}"
MISP_HOST="${MISP_HOST:-${var_misp_host:-127.0.0.1}}"
MISP_PORT="${MISP_PORT:-${var_misp_port:-18141}}"
MISP_BASE_URL="${MISP_BASE_URL:-${var_misp_base_url:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg. It holds the
# database password, security salt and app runtime settings, so it is
# mode 0600.
MISP_ENV_FILE="/opt/misp/misp.env"
MISP_HOME_DIR="/opt/misp/var/misp"
MISP_CREDS_FILE="/root/misp-credentials.txt"
MISP_SQL_FILE="/opt/misp/current/share/misp/POSTGRESQL.sql"
# Admin initialization completion state is tracked separately from the env
# file so a retry after deployment/migration failure resumes admin setup
# without rotating the env secrets. All three files are mode 0600; the
# password/authkey files are removed once initialization completes.
MISP_ADMIN_STATE_FILE="/opt/misp/.admin-init-state"
MISP_ADMIN_PASSWORD_FILE="/opt/misp/.admin-password"
MISP_ADMIN_AUTHKEY_FILE="/opt/misp/.admin-authkey"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names with spaces, paths, IPv6
# literals) is refused before it can reach the env file.
misp_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

if [[ ! "$MISP_PORT" =~ ^[0-9]{1,5}$ ]]; then
  msg_error "Invalid MISP_PORT value: $MISP_PORT (expected a decimal port 1-65535)"
  exit 1
fi
# Normalize as decimal so leading zeros cannot be read as octal.
MISP_PORT=$((10#$MISP_PORT))
if ((MISP_PORT < 1 || MISP_PORT > 65535)); then
  msg_error "MISP_PORT out of range (1-65535): $MISP_PORT"
  exit 1
fi
if ! misp_bind_valid "$MISP_HOST"; then
  msg_error "Invalid MISP_HOST value: $MISP_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$MISP_VERSION" != "latest" && (! "$MISP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MISP_VERSION" == *".."*) ]]; then
  msg_error "Invalid MISP_VERSION value: $MISP_VERSION (expected an exact version such as 3.0.0)"
  exit 1
fi
if [[ -z "$MISP_BASE_URL" ]]; then
  MISP_BASE_URL="http://127.0.0.1:${MISP_PORT}"
fi
if [[ ! "$MISP_BASE_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?/?$ ]]; then
  msg_error "Invalid MISP_BASE_URL value: $MISP_BASE_URL (expected a bare http(s) origin such as https://misp.example.com, no path)"
  exit 1
fi

misp_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MISP_ENV_FILE" 2>/dev/null | tail -n 1
}

misp_config_host() {
  local host=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    host="$(misp_env_value MISP_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

misp_config_port() {
  local port=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    port="$(misp_env_value MISP_PORT)"
  fi
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    port="$MISP_PORT"
  else
    # Parse as decimal so leading zeros cannot be read as octal.
    port=$((10#$port))
    if ((port < 1 || port > 65535)); then
      port="$MISP_PORT"
    fi
  fi
  printf '%s\n' "$port"
}

# Bounded login-page probe: MISP answers GET /users/login with HTTP 200
# once the PHP web app is serving (unauthenticated). Loopback/wildcard binds
# are probed on loopback; a specific LAN bind is probed scheme-less (curl
# defaults to plain HTTP; the packaged server has no TLS listener).
misp_wait_for_login() {
  local host port deadline probe_url code
  host="$(misp_config_host)"
  port="$(misp_config_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_url="http://127.0.0.1:${port}/users/login"
    ;;
  *)
    probe_url="${host}:${port}/users/login"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run a command with the per-service env file sourced for that child only
# (never echoes the file's secrets).
misp_with_env() {
  (
    set -a
    # shellcheck source=/dev/null
    source "$MISP_ENV_FILE"
    set +a
    "$@"
  )
}

# psql against the MISP database using the env file credentials.
misp_psql() {
  (
    set -a
    # shellcheck source=/dev/null
    source "$MISP_ENV_FILE"
    set +a
    PGPASSWORD="$MISP_DB_PASSWORD" psql -h "$MISP_DB_HOST" -p "$MISP_DB_PORT" \
      -U "$MISP_DB_USER" -d "$MISP_DB_NAME" "$@"
  )
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd \
  gnupg \
  redis-server \
  php-cli \
  php-pgsql \
  php-mysql \
  php-mbstring \
  php-xml \
  php-curl \
  php-gd \
  php-intl \
  php-bcmath \
  php-zip \
  php-redis
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Starting Redis cache"
systemctl enable --now redis-server >/dev/null 2>&1 || systemctl restart redis-server
msg_ok "Started Redis cache"

# The standalone publish job creates per-package rolling/versioned releases
# (misp-latest / misp-<version>, never the repository-wide latest), so point
# tap-pkg at the per-package tag unless the operator preset TAP_RELEASE_BASE.
# Select the release base before sourcing tap-pkg.func: the helper assigns a
# repository-wide releases/latest/download default whenever
# TAP_RELEASE_BASE is unset, which would otherwise override this default.
# A nonempty operator override is preserved. Until the misp standalone
# artifact is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$MISP_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/misp-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/misp-${MISP_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

msg_info "Installing MISP from the homebrew-tap standalone release"
if ! tap_pkg_install misp "$MISP_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of misp failed (nothing was activated). The standalone package must be published first (homebrew-tap: Build Standalone Packages with package=misp); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/misp/current/bin/misp ]]; then
  msg_error "Tap package activated but /opt/misp/current/bin/misp is missing or not executable."
  exit 1
fi
ln -sf /opt/misp/current/bin/misp /usr/local/bin/misp
msg_ok "Installed MISP from the tap ($(misp --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding MISP service environment and PostgreSQL database"
misp_admin_stage="complete"
if [[ -s "$MISP_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the matching PostgreSQL role, a new security salt
  # invalidates existing password hashes/sessions, and the admin account
  # was initialized on the first install. The env file and /opt/misp/var/misp
  # live outside the versioned tap keg and survive updates.
  chmod 600 "$MISP_ENV_FILE"
  if [[ -s "$MISP_ADMIN_STATE_FILE" ]]; then
    misp_admin_stage="$(head -n 1 "$MISP_ADMIN_STATE_FILE" 2>/dev/null || true)"
  fi
  case "$misp_admin_stage" in
  pending | user_initialized | password_changed | complete)
    # Known progressive initialization state.
    ;;
  *)
    misp_admin_stage="pending"
    ;;
  esac
  msg_info "Existing ${MISP_ENV_FILE} preserved; secrets not regenerated"
else
  misp_db_password="$(openssl rand -hex 32)"
  misp_security_salt="$(openssl rand -hex 32)"
  misp_admin_password="$(openssl rand -hex 24)"
  # Pre-create the credentials file mode 0600 so the PostgreSQL helper and
  # the credential copy below never land in a world-readable file; enforce
  # the mode again after each writer. Persist the generated admin password
  # and pending admin state before the env file/migrations so a retry after
  # a failure resumes admin initialization with the same generated password.
  (
    umask 077
    : >"$MISP_CREDS_FILE"
    printf '%s\n' "${misp_admin_password}" >"$MISP_ADMIN_PASSWORD_FILE"
    printf 'pending\n' >"$MISP_ADMIN_STATE_FILE"
  )
  misp_admin_stage="pending"
  PG_DB_NAME="misp" PG_DB_USER="misp" PG_DB_PASS="$misp_db_password" PG_DB_CREDS_FILE="$MISP_CREDS_FILE" setup_postgresql_db
  chmod 600 "$MISP_CREDS_FILE"
  (
    umask 077
    {
      printf 'MISP_DB_DRIVER=postgresql\n'
      printf 'MISP_DB_HOST=127.0.0.1\n'
      printf 'MISP_DB_PORT=5432\n'
      printf 'MISP_DB_NAME=misp\n'
      printf 'MISP_DB_USER=misp\n'
      printf 'MISP_DB_PASSWORD=%s\n' "$misp_db_password"
      printf 'MISP_HOST=%s\n' "$MISP_HOST"
      printf 'MISP_PORT=%s\n' "$MISP_PORT"
      printf 'MISP_HOME=%s\n' "$MISP_HOME_DIR"
      printf 'MISP_SETTING_MISP__baseurl=%s\n' "$MISP_BASE_URL"
      printf 'MISP_SETTING_MISP__background_jobs=false\n'
      printf 'MISP_SETTING_Security__salt=%s\n' "$misp_security_salt"
    } >"$MISP_ENV_FILE"
  )
  unset misp_db_password misp_security_salt misp_admin_password
  msg_ok "Generated MISP database password and security salt into ${MISP_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$MISP_ENV_FILE"

msg_info "Importing MISP PostgreSQL schema baseline"
table_count="$(misp_psql -tAc "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public';" 2>/dev/null | tr -d '[:space:]')"
case "$table_count" in
'' | *[!0-9]*)
  msg_error "Could not inspect the MISP PostgreSQL database schema; check: journalctl -u postgresql"
  exit 1
  ;;
0)
  if [[ ! -s "$MISP_SQL_FILE" ]]; then
    msg_error "Packaged PostgreSQL schema baseline not found at ${MISP_SQL_FILE}; the tap package did not stage it."
    exit 1
  fi
  if ! misp_psql -v ON_ERROR_STOP=1 -f "$MISP_SQL_FILE" >/dev/null; then
    msg_error "Importing ${MISP_SQL_FILE} failed; the install transaction rolled back and no service was enabled. Check: journalctl -u postgresql"
    exit 1
  fi
  msg_ok "Imported PostgreSQL schema baseline"
  ;;
*)
  msg_info "MISP schema tables already present (${table_count} tables); skipping baseline import"
  ;;
esac

msg_info "Deploying MISP application layout and running migrations"
if ! misp_with_env /usr/local/bin/misp setup; then
  msg_error "MISP setup (app deployment and Config database.php rendering) failed. Check ${MISP_ENV_FILE} and retry."
  exit 1
fi
if ! misp_with_env /usr/local/bin/misp migrate; then
  msg_error "MISP migrations (cake Admin runUpdates) failed; the service was not enabled. Check: misp_with_env /usr/local/bin/misp migrate"
  exit 1
fi
msg_ok "MISP application deployed and database migrations applied"

if [[ "$misp_admin_stage" != "complete" ]]; then
  msg_info "Initializing MISP admin account"
  misp_admin_password=""
  if [[ -s "$MISP_ADMIN_PASSWORD_FILE" ]]; then
    misp_admin_password="$(head -n 1 "$MISP_ADMIN_PASSWORD_FILE" 2>/dev/null || true)"
  fi
  if [[ -z "$misp_admin_password" ]]; then
    # Incomplete initialization with no persisted password yet (or a lost
    # pending file): generate one without touching the env secrets.
    misp_admin_password="$(openssl rand -hex 24)"
    (
      umask 077
      printf '%s\n' "${misp_admin_password}" >"$MISP_ADMIN_PASSWORD_FILE"
    )
  fi
  chmod 600 "$MISP_ADMIN_PASSWORD_FILE"

  if [[ "$misp_admin_stage" == "pending" ]]; then
    misp_init_output=""
    if ! misp_init_output="$(misp_with_env /usr/local/bin/misp cake User init 2>/dev/null)"; then
      msg_error "MISP User init failed; the admin account was not created and the service was not enabled. Check the database and run: misp with env file sourced, then misp cake User init"
      exit 1
    fi
    misp_admin_authkey=""
    case "$misp_init_output" in
    *[!A-Za-z0-9]* | '')
      # Output may contain an informational line; no auth key extracted.
      misp_admin_authkey=""
      ;;
    *)
      if [[ ${#misp_init_output} -eq 40 ]]; then
        misp_admin_authkey="$misp_init_output"
      fi
      ;;
    esac
    unset misp_init_output
    (
      umask 077
      if [[ -n "$misp_admin_authkey" ]]; then
        printf '%s\n' "$misp_admin_authkey" >"$MISP_ADMIN_AUTHKEY_FILE"
      else
        rm -f "$MISP_ADMIN_AUTHKEY_FILE"
      fi
      printf 'user_initialized\n' >"$MISP_ADMIN_STATE_FILE"
    )
    unset misp_admin_authkey
    misp_admin_stage="user_initialized"
  fi

  if [[ "$misp_admin_stage" == "user_initialized" ]]; then
    if ! misp_with_env /usr/local/bin/misp cake User change_pw admin@admin.test "$misp_admin_password" >/dev/null 2>&1; then
      msg_error "Setting the initial MISP admin password failed; the service was not enabled."
      exit 1
    fi
    (
      umask 077
      printf 'password_changed\n' >"$MISP_ADMIN_STATE_FILE"
    )
    misp_admin_stage="password_changed"
  fi

  misp_admin_authkey=""
  if [[ -s "$MISP_ADMIN_AUTHKEY_FILE" ]]; then
    misp_admin_authkey="$(head -n 1 "$MISP_ADMIN_AUTHKEY_FILE" 2>/dev/null || true)"
  fi
  # Write the operator credentials atomically so a failure after change_pw
  # (or during the credential write) can be retried without partial lines.
  if ! (
    umask 077
    tmp_creds="$(mktemp "${MISP_CREDS_FILE}.XXXXXX")" || exit 1
    trap 'rm -f "$tmp_creds"' EXIT
    chmod 600 "$tmp_creds"
    if [[ -f "$MISP_CREDS_FILE" ]]; then
      # Drop any prior installer-managed admin block (a retry after a crash
      # between the credential write and the complete marker) before
      # appending the current one, so retries never duplicate credentials.
      sed '/^# MISP operator credentials (generated at install time, mode 0600)\.$/,$d' \
        "$MISP_CREDS_FILE" >"$tmp_creds" || exit 1
    fi
    {
      printf '# MISP operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The live database password and runtime settings live in %s (mode 0600).\n' "$MISP_ENV_FILE"
      printf 'URL=%s/\n' "$MISP_BASE_URL"
      printf 'ADMIN_USERNAME=admin@admin.test\n'
      printf 'ADMIN_PASSWORD=%s\n' "$misp_admin_password"
      if [[ -n "$misp_admin_authkey" ]]; then
        printf 'ADMIN_API_KEY=%s\n' "$misp_admin_authkey"
      fi
      printf 'DB_NAME=misp\nDB_USER=misp\nDB_PASSWORD=%s\n' "$(misp_env_value MISP_DB_PASSWORD)"
    } >>"$tmp_creds" || exit 1
    mv -f "$tmp_creds" "$MISP_CREDS_FILE" || exit 1
    trap - EXIT
  ); then
    msg_error "Writing MISP operator credentials to ${MISP_CREDS_FILE} failed; the service was not enabled. Fix the filesystem and retry."
    exit 1
  fi
  chmod 600 "$MISP_CREDS_FILE"
  (
    umask 077
    printf 'complete\n' >"$MISP_ADMIN_STATE_FILE"
  )
  rm -f "$MISP_ADMIN_PASSWORD_FILE" "$MISP_ADMIN_AUTHKEY_FILE"
  unset misp_admin_password misp_admin_authkey
  msg_ok "Initialized MISP admin admin@admin.test and wrote operator credentials to ${MISP_CREDS_FILE} (mode 0600, never printed)"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/misp.service
[Unit]
Description=MISP threat intelligence sharing platform
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
EnvironmentFile=${MISP_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/misp
WorkingDirectory=/opt/misp
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q misp
systemctl restart misp
msg_ok "Created Service"

msg_info "Waiting for MISP login probe"
if ! misp_wait_for_login; then
  msg_error "MISP did not pass the /users/login probe within 120 seconds on port $(misp_config_port). Check: journalctl -u misp"
  exit 1
fi
msg_ok "MISP login probe passed"

if [[ "$MISP_BASE_URL" == "http://127.0.0.1:${MISP_PORT}" ]]; then
  msg_info "Note: MISP_SETTING_MISP__baseurl is the loopback placeholder ${MISP_BASE_URL}. For LAN or public use set MISP_SETTING_MISP__baseurl to your public https origin in ${MISP_ENV_FILE} (or preset MISP_BASE_URL/var_misp_base_url before creating the container) and restart: systemctl restart misp."
fi
case "$(misp_config_host)" in
127.* | localhost)
  msg_info "Note: MISP binds loopback ($(misp_config_host):$(misp_config_port)) in plain HTTP (the packaged PHP built-in server has no TLS listener). Front it with your own TLS reverse proxy on your public hostname for LAN or public use; do not expose the port raw to the internet."
  ;;
*)
  msg_info "Warning: MISP binds $(misp_config_host):$(misp_config_port) in plain HTTP (the packaged PHP built-in server has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: admin@admin.test has a generated password in ${MISP_CREDS_FILE} (mode 0600) and must change it on first login. Optional upstream settings such as MISP_SETTING_MISP__baseurl and MISP_SETTING_Security__salt can be edited in ${MISP_ENV_FILE} (mode 0600); restart the service after editing."
msg_info "Note: background workers/Supervisor, GPG key generation, S/MIME/email, Python STIX modules and ZeroMQ are not bundled; MISP_SETTING_MISP__background_jobs defaults to false in ${MISP_ENV_FILE}. Taxonomies, warninglists and galaxies can be ingested later (slow, several minutes) with: misp cake Admin updateJSON."

motd_ssh
customize
cleanup_lxc
