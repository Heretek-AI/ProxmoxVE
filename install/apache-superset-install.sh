#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/apache/superset

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Apache Superset settings. All values can be preset for unattended installs.
#   APACHE_SUPERSET_VERSION  Tap package version (default: 6.1.0, the
#                            version pinned by homebrew-tap
#                            pkg/packages.json and its formula). The
#                            pinned default is the working path: the
#                            published manifest uses the per-package
#                            "releases" schema, which tap-pkg latest
#                            resolution cannot read. Exact version
#                            only; "latest" is rejected fail-closed.
#   APACHE_SUPERSET_HOST     Listen address written to the env file as
#                            SUPERSET_BIND_ADDRESS (default:
#                            var_apache_superset_host from the ct
#                            script, else 127.0.0.1, the tap formula
#                            service bind. Plain HTTP; set 0.0.0.0 or a
#                            LAN address only behind a TLS reverse proxy.)
#   APACHE_SUPERSET_PORT     Listen port (default: var_apache_superset_port
#                            from the ct script, else 18126, the tap
#                            registry port; upstream Docker default 8088)
#   TAP_ARCH                 Tap package arch (default: linux-x86_64, the
#                            only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE         Tap release base override (default: the
#                            per-package apache-superset-latest release)
# The tap package is the CPython 3.12 site-packages closure plus a
# self-locating Gunicorn launcher; CPython 3.12 is provisioned below via
# setup_uv and symlinked into /usr/local/bin as python3.12 (the launcher
# refuses any other minor). PostgreSQL 17 (upstream compose image) and
# Redis (apt redis-server, loopback) run in this container. PostgreSQL
# is provisioned through the core setup_postgresql helpers with database
# and user "superset". The generated database password, SECRET_KEY and
# random admin password are written once into the mode-0600 config /
# credentials files and never regenerated over existing files: a new
# SECRET_KEY cannot decrypt stored database credentials, and a new
# database password breaks the matching PostgreSQL role. The editable
# config at /opt/apache-superset/var/apache-superset/superset_config.py
# is seeded from the packaged sample only if absent and persists across
# updates; the service env file at /opt/apache-superset/apache-superset.env
# is likewise preserved. The installer runs db upgrade, fab create-admin
# (fresh config only), and init once and gates on the bounded local
# /health probe; the updater repeats db upgrade + init and rolls back on
# failure.
APACHE_SUPERSET_VERSION="${APACHE_SUPERSET_VERSION:-6.1.0}"
APACHE_SUPERSET_HOST="${APACHE_SUPERSET_HOST:-${var_apache_superset_host:-127.0.0.1}}"
APACHE_SUPERSET_PORT="${APACHE_SUPERSET_PORT:-${var_apache_superset_port:-18126}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
APACHE_SUPERSET_VAR_DIR="/opt/apache-superset/var/apache-superset"
APACHE_SUPERSET_CONFIG_FILE="${APACHE_SUPERSET_VAR_DIR}/superset_config.py"
APACHE_SUPERSET_ENV_FILE="/opt/apache-superset/apache-superset.env"
APACHE_SUPERSET_SAMPLE_CONFIG="/opt/apache-superset/current/share/apache-superset/superset_config.py.sample"
APACHE_SUPERSET_CREDS_FILE="/root/apache-superset-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file.
apache_superset_host_valid() {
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

apache_superset_port_valid() {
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

if ! apache_superset_port_valid APACHE_SUPERSET_PORT "$APACHE_SUPERSET_PORT"; then
  exit 1
fi
if ! apache_superset_host_valid "$APACHE_SUPERSET_HOST"; then
  msg_error "Invalid APACHE_SUPERSET_HOST value: $APACHE_SUPERSET_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$APACHE_SUPERSET_VERSION" == "latest" || ! "$APACHE_SUPERSET_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$APACHE_SUPERSET_VERSION" == *".."* ]]; then
  msg_error "Invalid APACHE_SUPERSET_VERSION value: $APACHE_SUPERSET_VERSION (expected an exact version such as 6.1.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed non-secret keys.
apache_superset_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$APACHE_SUPERSET_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind address from the env file (operator-editable after install),
# falling back to the loopback tap formula default when unset or
# malformed.
apache_superset_env_host() {
  local host=""
  if [[ -s "$APACHE_SUPERSET_ENV_FILE" ]]; then
    host="$(apache_superset_env_value SUPERSET_BIND_ADDRESS)"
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

# Port from the env file (operator-editable after install), falling
# back to 18126 when unset or malformed.
apache_superset_env_port() {
  local port=""
  if [[ -s "$APACHE_SUPERSET_ENV_FILE" ]]; then
    port="$(apache_superset_env_value SUPERSET_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18126"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18126"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
apache_superset_probe_host() {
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

# One bounded probe of the upstream health route. Superset's
# superset/views/health.py answers GET /health with HTTP 200 and body
# "OK" once the app is serving.
apache_superset_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"OK"* ]]
}

apache_superset_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(apache_superset_probe_host "$(apache_superset_env_host)")"
  port="$(apache_superset_env_port)"
  probe_url="http://${probe_host}:${port}/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if apache_superset_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the packaged Superset CLI against the stable operator config
# outside the versioned tap keg; secrets stay in the mode-0600 file and
# are never printed.
apache_superset_run_cli() {
  SUPERSET_VAR="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_HOME="$APACHE_SUPERSET_VAR_DIR" \
    SUPERSET_CONFIG_PATH="$APACHE_SUPERSET_CONFIG_FILE" \
    SUPERSET_ENV=production \
    /usr/local/bin/apache-superset "$@"
}

# Seed the service env file only when absent; an existing file is
# preserved (operator bind/port edits survive reinstalls) and re-chmodded
# to 0600. Returns 2 when preserved, 0 when created.
apache_superset_seed_env_file() {
  local env_file="$1" var_dir="$2" config_file="$3" host="$4" port="$5"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file"
    return 2
  fi
  mkdir -p "$(dirname -- "$env_file")"
  (
    umask 077
    {
      printf '# Apache Superset service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart apache-superset\n'
      printf '# Non-secret service wiring only; SECRET_KEY and the database password\n'
      printf '# live in the mode-0600 Python config named by SUPERSET_CONFIG_PATH.\n'
      printf 'SUPERSET_VAR=%s\n' "$var_dir"
      printf 'SUPERSET_HOME=%s\n' "$var_dir"
      printf 'SUPERSET_CONFIG_PATH=%s\n' "$config_file"
      printf 'SUPERSET_BIND_ADDRESS=%s\n' "$host"
      printf 'SUPERSET_PORT=%s\n' "$port"
      printf 'SUPERSET_ENV=production\n'
    } >"$env_file"
  )
  chmod 600 "$env_file"
  return 0
}

# Seed the editable Python config from the packaged sample only when
# absent, replacing the placeholder SECRET_KEY and database password
# with generated values, enforcing mode 0600, and failing if either
# placeholder survives. Returns 2 when an existing file is preserved
# (never overwritten), 0 when seeded, 1 on a missing sample or failed
# substitution.
apache_superset_seed_config() {
  local sample="$1" dest="$2" secret_key="$3" db_password="$4"
  if [[ -s "$dest" ]]; then
    chmod 600 "$dest"
    return 2
  fi
  if [[ ! -s "$sample" ]]; then
    return 1
  fi
  mkdir -p "$(dirname -- "$dest")"
  (
    umask 077
    cp "$sample" "$dest"
  )
  sed -i \
    -e "s|^SECRET_KEY = \"CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET\"$|SECRET_KEY = \"${secret_key}\"|" \
    -e "s|CHANGE_ME@127.0.0.1:5432/superset|${db_password}@127.0.0.1:5432/superset|" \
    "$dest"
  chmod 600 "$dest"
  if grep -q 'CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET' "$dest" || grep -q 'CHANGE_ME@127.0.0.1:5432/superset' "$dest"; then
    return 1
  fi
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  redis-server \
  zstd
msg_ok "Installed Dependencies"
systemctl enable -q --now redis-server

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
apache_superset_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$apache_superset_python_bin" || ! -x "$apache_superset_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${apache_superset_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$apache_superset_python_bin" /usr/local/bin/python3.12
unset apache_superset_python_bin
apache_superset_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$apache_superset_python_minor" != "3.12" ]]; then
  msg_error "Apache Superset requires CPython 3.12.x (found: ${apache_superset_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset apache_superset_python_minor
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null))"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (apache-superset-latest / apache-superset-<version>, both
# with --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the rolling tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value. Until the apache-superset standalone
# artifact is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/apache-superset-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Apache Superset from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"6.1.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install apache-superset "$APACHE_SUPERSET_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of apache-superset failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=apache-superset); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/apache-superset/current/bin/apache-superset ]]; then
  msg_error "Tap package activated but /opt/apache-superset/current/bin/apache-superset is missing or not executable."
  exit 1
fi
ln -sf /opt/apache-superset/current/bin/apache-superset /usr/local/bin/apache-superset
msg_ok "Installed Apache Superset from the tap ($(apache-superset --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its CPython path. In the standalone package that
# is relocated to python3.12 from PATH; fail closed when the launcher
# points at a missing absolute interpreter instead of writing a service
# that cannot start.
apache_superset_launcher_python="$(sed -n 's/^APACHE_SUPERSET_PYTHON="\(.*\)"$/\1/p' "$(readlink -f /opt/apache-superset/current/bin/apache-superset)" | head -n 1)"
case "$apache_superset_launcher_python" in
/*)
  if [[ ! -x "$apache_superset_launcher_python" ]]; then
    msg_error "Apache Superset launcher points at nonexistent CPython runtime ${apache_superset_launcher_python}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
python3.12 | "")
  if [[ -z "$apache_superset_launcher_python" ]]; then
    msg_error "Apache Superset launcher is missing APACHE_SUPERSET_PYTHON; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v python3.12 >/dev/null 2>&1; then
    msg_error "Apache Superset launcher CPython runtime 'python3.12' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$apache_superset_launcher_python" >/dev/null 2>&1; then
    msg_error "Apache Superset launcher CPython runtime '${apache_superset_launcher_python}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset apache_superset_launcher_python

if [[ ! -s "$APACHE_SUPERSET_SAMPLE_CONFIG" ]]; then
  msg_error "Packaged config sample not found at ${APACHE_SUPERSET_SAMPLE_CONFIG}; the tap package did not stage share/apache-superset/superset_config.py.sample."
  exit 1
fi

msg_info "Creating Apache Superset state directory"
mkdir -p "$APACHE_SUPERSET_VAR_DIR"
chmod 700 "$APACHE_SUPERSET_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Apache Superset configuration and PostgreSQL database"
apache_superset_seeded_config=0
if [[ -s "$APACHE_SUPERSET_CONFIG_FILE" ]]; then
  # Never regenerate secrets over an existing config: a new SECRET_KEY
  # cannot decrypt credentials already stored in the database, and a new
  # database password breaks the matching PostgreSQL role. PostgreSQL
  # and its role persist across reinstalls, so the preserved config is
  # used as-is.
  chmod 600 "$APACHE_SUPERSET_CONFIG_FILE"
  msg_info "Existing ${APACHE_SUPERSET_CONFIG_FILE} preserved; secrets not regenerated"
else
  apache_superset_db_password="$(openssl rand -hex 32)"
  apache_superset_secret_key="$(openssl rand -base64 42 | tr -d '\n')"
  apache_superset_admin_password="$(openssl rand -hex 16)"
  (
    umask 077
    : >"$APACHE_SUPERSET_CREDS_FILE"
  )
  PG_DB_NAME="superset" PG_DB_USER="superset" PG_DB_PASS="$apache_superset_db_password" PG_DB_CREDS_FILE="$APACHE_SUPERSET_CREDS_FILE" setup_postgresql_db
  chmod 600 "$APACHE_SUPERSET_CREDS_FILE"
  if ! apache_superset_seed_config "$APACHE_SUPERSET_SAMPLE_CONFIG" "$APACHE_SUPERSET_CONFIG_FILE" "$apache_superset_secret_key" "$apache_superset_db_password"; then
    msg_error "Failed to seed ${APACHE_SUPERSET_CONFIG_FILE} from ${APACHE_SUPERSET_SAMPLE_CONFIG}; the sample is missing or still contains placeholders."
    exit 1
  fi
  (
    umask 077
    {
      printf '# Apache Superset operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf 'DATABASE_NAME=superset\n'
      printf 'DATABASE_USER=superset\n'
      printf 'DATABASE_PASSWORD=%s\n' "$apache_superset_db_password"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_EMAIL=admin@superset.com\n'
      printf 'ADMIN_PASSWORD=%s\n' "$apache_superset_admin_password"
      printf '# SECRET_KEY lives in %s (mode 0600); never rotate it casually because it encrypts stored database credentials.\n' "$APACHE_SUPERSET_CONFIG_FILE"
    } >>"$APACHE_SUPERSET_CREDS_FILE"
  )
  chmod 600 "$APACHE_SUPERSET_CREDS_FILE"
  apache_superset_seeded_config=1
  unset apache_superset_db_password apache_superset_secret_key
  msg_ok "Generated Apache Superset secrets into ${APACHE_SUPERSET_CONFIG_FILE} and ${APACHE_SUPERSET_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$APACHE_SUPERSET_CONFIG_FILE"

msg_info "Seeding Apache Superset service environment"
if apache_superset_seed_env_file "$APACHE_SUPERSET_ENV_FILE" "$APACHE_SUPERSET_VAR_DIR" "$APACHE_SUPERSET_CONFIG_FILE" "$APACHE_SUPERSET_HOST" "$APACHE_SUPERSET_PORT"; then
  msg_ok "Created ${APACHE_SUPERSET_ENV_FILE} (mode 0600)"
else
  msg_info "Existing ${APACHE_SUPERSET_ENV_FILE} preserved; bind/port and service environment not rewritten"
fi
chmod 600 "$APACHE_SUPERSET_ENV_FILE"

msg_info "Initializing Apache Superset database schema"
if ! apache_superset_run_cli db upgrade; then
  msg_error "Apache Superset db upgrade failed; the service was not enabled. Check: journalctl -u postgresql and ${APACHE_SUPERSET_CONFIG_FILE}"
  exit 1
fi
msg_ok "Apache Superset database schema initialized"

if [[ "$apache_superset_seeded_config" == "1" ]]; then
  msg_info "Creating Apache Superset admin user"
  if ! apache_superset_run_cli fab create-admin \
    --username admin \
    --email admin@superset.com \
    --password "$apache_superset_admin_password" \
    --firstname Superset \
    --lastname Admin; then
    msg_error "Apache Superset admin user creation failed; the service was not enabled."
    exit 1
  fi
  unset apache_superset_admin_password
  msg_ok "Created Apache Superset admin user (username admin; password stored in ${APACHE_SUPERSET_CREDS_FILE}, mode 0600, never printed)"
fi

msg_info "Syncing Apache Superset roles and permissions"
if ! apache_superset_run_cli init; then
  msg_error "Apache Superset init failed; the service was not enabled."
  exit 1
fi
msg_ok "Synced Apache Superset roles and permissions"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/apache-superset.service
[Unit]
Description=Apache Superset business intelligence web application (Gunicorn)
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
EnvironmentFile=${APACHE_SUPERSET_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/apache-superset
WorkingDirectory=${APACHE_SUPERSET_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q apache-superset
systemctl restart apache-superset
msg_ok "Created Service"

msg_info "Waiting for Apache Superset health probe"
if ! apache_superset_wait_for_health; then
  msg_error "Apache Superset did not pass the /health probe within 180 seconds on $(apache_superset_probe_host "$(apache_superset_env_host)"):$(apache_superset_env_port). Check: journalctl -u apache-superset"
  exit 1
fi
msg_ok "Apache Superset health probe passed"

msg_info "Note: the web service binds loopback 127.0.0.1:18126 in plain HTTP by default (the tap registry port; upstream's Docker default is all interfaces on 8088). For LAN or public use set SUPERSET_BIND_ADDRESS/SUPERSET_PORT in ${APACHE_SUPERSET_ENV_FILE}, put your own TLS reverse proxy on your public hostname in front, and restart: systemctl restart apache-superset. Do not expose the plain-HTTP bind raw to the internet."
msg_info "Warning: sign in as admin with the password in ${APACHE_SUPERSET_CREDS_FILE} (mode 0600, root only, never printed) and change it immediately. Keep ${APACHE_SUPERSET_CONFIG_FILE} (SECRET_KEY, SQLALCHEMY_DATABASE_URI, Redis cache config) and ${APACHE_SUPERSET_ENV_FILE} private and backed up together with the PostgreSQL data; the installer and updater preserve existing files and never regenerate secrets over them. A new SECRET_KEY cannot decrypt stored database credentials."
msg_info "Note: PostgreSQL 17 and Redis run in this container (database and user superset, Redis on loopback); Celery worker and beat (alerts/reports, async SQL Lab, thumbnails) are not started by the web service: run apache-superset worker / apache-superset beat with ${APACHE_SUPERSET_ENV_FILE} when needed. Chromium/Chrome for report screenshots and optional third-party database driver extras are not bundled. Updates pin the exact tap version (apache-superset-latest releases-shaped manifest cannot resolve latest), rerun db upgrade + init, and gate on the /health probe with automatic rollback."

motd_ssh
customize
cleanup_lxc
