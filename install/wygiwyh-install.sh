#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eitchtee/WYGIWYH

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# WYGIWYH settings. All values can be preset for unattended installs.
#   WYGIWYH_VERSION  Tap package version (default: 0.28.0, the version
#                    pinned by homebrew-tap pkg/packages.json and its
#                    formula; keep the pin in step with the tap package)
#   WYGIWYH_HOST     Listen address written to the env file as
#                    WYGIWYH_HOST (default: var_wygiwyh_host from the ct
#                    script, else 127.0.0.1, the tap formula service
#                    bind. Set 0.0.0.0 or a LAN address only behind a TLS
#                    reverse proxy: gunicorn speaks plain HTTP.)
#   WYGIWYH_PORT     Listen port (default: var_wygiwyh_port from the ct
#                    script, else 18116, the tap registry port;
#                    upstream's Docker default is 8000)
#   WYGIWYH_URL      Public origin written to the env file as URL
#                    (Django CSRF_TRUSTED_ORIGINS and OAuth metadata).
#                    Default: http://127.0.0.1:<port>; set it to your
#                    public https origin (var_wygiwyh_url) when a TLS
#                    reverse proxy fronts the app.
#   TAP_ARCH         Tap package arch (default: linux-x86_64, the only
#                    arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE Tap release base override (default: the per-package
#                    wygiwyh-latest rolling release)
# The tap package is a self-locating launcher plus the staged Django
# app, built Vite frontend, collected static files, compiled
# translations, uv.lock-pinned cp314 wheels, and the upstream single-
# container behavior (migrate/setup_users/setup_oauth then gunicorn plus
# procrastinate worker). PostgreSQL 16 is external to the package and
# runs in this container via the core setup_postgresql helpers (database
# and user wygiwyh), mirroring upstream's compose PostgreSQL service.
# The launcher resolves python3.14 from PATH: CPython 3.14 is
# provisioned with the core setup_uv helper and symlinked as
# /usr/local/bin/python3.14 (the packaged wheels are cp314 builds and
# the launcher refuses any other minor). SECRET_KEY, SQL_PASSWORD, and
# ADMIN_PASSWORD are generated once into the mode-0600 per-service env
# file and never regenerated over an existing env file; the generated
# superuser is created on first service start from ADMIN_EMAIL and
# ADMIN_PASSWORD. The licence is AGPL-3.0-only.
WYGIWYH_VERSION="${WYGIWYH_VERSION:-0.28.0}"
WYGIWYH_HOST="${WYGIWYH_HOST:-${var_wygiwyh_host:-127.0.0.1}}"
WYGIWYH_PORT="${WYGIWYH_PORT:-${var_wygiwyh_port:-18116}}"
WYGIWYH_URL="${WYGIWYH_URL:-${var_wygiwyh_url:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"

readonly WYGIWYH_APP_DIR="/opt/wygiwyh"
readonly WYGIWYH_ENV_FILE="/opt/wygiwyh/wygiwyh.env"
readonly WYGIWYH_CREDS_FILE="/root/wygiwyh-credentials.txt"
readonly WYGIWYH_VAR_DIR="/opt/wygiwyh/var/wygiwyh"
readonly WYGIWYH_DEFAULT_HOST="127.0.0.1"
readonly WYGIWYH_DEFAULT_PORT="18116"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
wygiwyh_host_valid() {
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

wygiwyh_port_valid() {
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

if ! wygiwyh_port_valid WYGIWYH_PORT "$WYGIWYH_PORT"; then
  exit 1
fi
if ! wygiwyh_host_valid "$WYGIWYH_HOST"; then
  msg_error "Invalid WYGIWYH_HOST value: $WYGIWYH_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$WYGIWYH_VERSION" == "latest" || ! "$WYGIWYH_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$WYGIWYH_VERSION" == *".."* ]]; then
  msg_error "Invalid WYGIWYH_VERSION value: $WYGIWYH_VERSION (expected an exact version such as 0.28.0)"
  exit 1
fi

# Default public origin to the loopback URL when none was preset. A bare
# IP keeps the default free of clear-text scheme literals in variable
# position.
if [[ -z "$WYGIWYH_URL" ]]; then
  WYGIWYH_URL="http://127.0.0.1:${WYGIWYH_PORT}"
fi
if [[ ! "$WYGIWYH_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid WYGIWYH_URL value: $WYGIWYH_URL (expected a bare http(s) origin such as https://finance.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
wygiwyh_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WYGIWYH_ENV_FILE" 2>/dev/null | tail -n 1
}

wygiwyh_env_host() {
  local host=""
  if [[ -s "$WYGIWYH_ENV_FILE" ]]; then
    host="$(wygiwyh_env_value WYGIWYH_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$WYGIWYH_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

wygiwyh_env_port() {
  local port=""
  if [[ -s "$WYGIWYH_ENV_FILE" ]]; then
    port="$(wygiwyh_env_value WYGIWYH_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$WYGIWYH_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$WYGIWYH_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
wygiwyh_probe_host() {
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

# One bounded probe of the public login page (GET /login/ answers
# HTTP 200 with the page title "... :: WYGIWYH" in upstream 0.28.0).
wygiwyh_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"WYGIWYH"* ]]
}

wygiwyh_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(wygiwyh_probe_host "$(wygiwyh_env_host)")"
  port="$(wygiwyh_env_port)"
  probe_url="http://${probe_host}:${port}/login/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if wygiwyh_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Write the complete per-service environment file mode 0600. The
# caller generates the secrets once and never calls this over an
# existing env file (see the preservation branch below).
wygiwyh_write_env_file() {
  local secret_key="$1" db_password="$2" admin_password="$3" public_url="$4"
  local https_enabled="false"
  case "$public_url" in
  https://*)
    https_enabled="true"
    ;;
  *)
    # Plain HTTP origin (for example the loopback default).
    ;;
  esac
  (
    umask 077
    {
      printf '# WYGIWYH service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart wygiwyh\n'
      printf '# Generated secrets below are real; never rotate them casually:\n'
      printf '# a new SECRET_KEY invalidates sessions, a new SQL_PASSWORD breaks\n'
      printf '# the matching PostgreSQL role, and a new ADMIN_PASSWORD does not\n'
      printf '# change an existing superuser (setup_users skips existing emails).\n'
      printf 'SECRET_KEY=%s\n' "$secret_key"
      printf 'SQL_DATABASE=wygiwyh\n'
      printf 'SQL_USER=wygiwyh\n'
      printf 'SQL_PASSWORD=%s\n' "$db_password"
      printf 'SQL_HOST=127.0.0.1\n'
      printf 'SQL_PORT=5432\n'
      printf 'WYGIWYH_HOST=%s\n' "$WYGIWYH_HOST"
      printf 'WYGIWYH_PORT=%s\n' "$WYGIWYH_PORT"
      printf 'WYGIWYH_VAR=%s\n' "$WYGIWYH_VAR_DIR"
      printf 'URL=%s\n' "$public_url"
      printf 'DJANGO_ALLOWED_HOSTS=localhost 127.0.0.1\n'
      printf 'HTTPS_ENABLED=%s\n' "$https_enabled"
      printf 'DEBUG=false\n'
      printf 'TZ=UTC\n'
      printf 'WEB_CONCURRENCY=1\n'
      printf 'WEB_THREADS=4\n'
      printf 'PROCRASTINATE_WORKER_CONCURRENCY=1\n'
      printf 'ADMIN_EMAIL=admin@wygiwyh.local\n'
      printf 'ADMIN_PASSWORD=%s\n' "$admin_password"
      printf 'CHECK_FOR_UPDATES=true\n'
      printf 'ENABLE_SOFT_DELETE=false\n'
      printf '# Optional OIDC/MCP settings and provider toggles from the upstream\n'
      printf '# sample can be appended here as KEY=value lines, then restart.\n'
    } >"$WYGIWYH_ENV_FILE"
  )
  chmod 600 "$WYGIWYH_ENV_FILE"
}

# Operator-readable copy of the generated credentials (root only, mode
# 0600). Appends to respect the pre-created file or the helper's own
# setup_postgresql_db credentials lines; values are never printed.
wygiwyh_write_creds_file() {
  local secret_key="$1" db_password="$2" admin_password="$3" public_url="$4"
  (
    umask 077
    {
      printf '# WYGIWYH operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$WYGIWYH_ENV_FILE"
      printf 'WYGIWYH_URL=%s\n' "$public_url"
      printf 'ADMIN_EMAIL=admin@wygiwyh.local\n'
      printf 'ADMIN_PASSWORD=%s\n' "$admin_password"
      printf 'SECRET_KEY=%s\n' "$secret_key"
      printf 'SQL_DATABASE=wygiwyh\n'
      printf 'SQL_USER=wygiwyh\n'
      printf 'SQL_PASSWORD=%s\n' "$db_password"
      printf '# Never rotate SECRET_KEY or SQL_PASSWORD casually; see %s.\n' "$WYGIWYH_ENV_FILE"
    } >>"$WYGIWYH_CREDS_FILE"
  )
  chmod 600 "$WYGIWYH_CREDS_FILE"
}

# Recreate the operator credentials copy from an existing preserved env
# file (for example if only the copy was removed). Fails closed instead
# of guessing when a required key is missing; never prints a value.
wygiwyh_seed_creds_from_env() {
  local secret_key db_password admin_password public_url
  secret_key="$(wygiwyh_env_value SECRET_KEY)"
  db_password="$(wygiwyh_env_value SQL_PASSWORD)"
  admin_password="$(wygiwyh_env_value ADMIN_PASSWORD)"
  public_url="$(wygiwyh_env_value URL)"
  if [[ -z "$secret_key" || -z "$db_password" || -z "$admin_password" || -z "$public_url" ]]; then
    msg_error "Existing ${WYGIWYH_ENV_FILE} is missing SECRET_KEY, SQL_PASSWORD, ADMIN_PASSWORD, or URL required for the credentials copy; fix the env file or remove it to re-seed."
    return 1
  fi
  wygiwyh_write_creds_file "$secret_key" "$db_password" "$admin_password" "$public_url"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libpq5 \
  openssl \
  python3 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.14 via uv"
PYTHON_VERSION="3.14" setup_uv
wygiwyh_python_bin="$(uv python find 3.14 2>/dev/null || true)"
if [[ -z "$wygiwyh_python_bin" || ! -x "$wygiwyh_python_bin" ]]; then
  msg_error "CPython 3.14 not found after setup_uv (uv python find 3.14 returned: ${wygiwyh_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.14 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$wygiwyh_python_bin" /usr/local/bin/python3.14
unset wygiwyh_python_bin
wygiwyh_python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$wygiwyh_python_minor" != "3.14" ]]; then
  msg_error "WYGIWYH requires CPython 3.14.x (found: ${wygiwyh_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset wygiwyh_python_minor
msg_ok "Installed CPython 3.14 ($(python3.14 --version 2>/dev/null))"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (wygiwyh-latest / wygiwyh-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# wygiwyh standalone artifact is published, tap_pkg_install fails
# closed here with nothing activated.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/wygiwyh-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing WYGIWYH from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.28.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install wygiwyh "$WYGIWYH_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of wygiwyh failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=wygiwyh); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/wygiwyh/current/bin/wygiwyh ]]; then
  msg_error "Tap package activated but /opt/wygiwyh/current/bin/wygiwyh is missing or not executable."
  exit 1
fi
ln -sf /opt/wygiwyh/current/bin/wygiwyh /usr/local/bin/wygiwyh
msg_ok "Installed WYGIWYH from the tap ($(wygiwyh --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Python runtime path. In the standalone
# package that is relocated to "python3.14" from PATH; an absolute path
# that does not exist here means the package was not relocated for
# standalone hosts. Fail closed instead of writing a dead service.
wygiwyh_launcher_python="$(sed -n 's/^WYGIWYH_PYTHON="\(.*\)"$/\1/p' "$(readlink -f /opt/wygiwyh/current/bin/wygiwyh)" | head -n 1)"
case "$wygiwyh_launcher_python" in
'')
  msg_error "WYGIWYH launcher is missing WYGIWYH_PYTHON; refusing to enable a dead service."
  exit 1
  ;;
/*)
  if [[ ! -x "$wygiwyh_launcher_python" ]]; then
    msg_error "WYGIWYH launcher points at nonexistent Python runtime ${wygiwyh_launcher_python}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
*)
  if ! command -v "$wygiwyh_launcher_python" >/dev/null 2>&1; then
    msg_error "WYGIWYH launcher Python runtime '${wygiwyh_launcher_python}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset wygiwyh_launcher_python

msg_info "Creating WYGIWYH state directory"
mkdir -p "$WYGIWYH_VAR_DIR"
chmod 700 "$WYGIWYH_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding WYGIWYH service environment and PostgreSQL database"
if [[ -s "$WYGIWYH_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # service and PostgreSQL already agree on the stored SECRET_KEY and
  # SQL_PASSWORD. Reuse the preserved env file as-is.
  msg_info "Existing ${WYGIWYH_ENV_FILE} preserved; secrets not regenerated"
else
  wygiwyh_secret_key="$(openssl rand -hex 32)"
  wygiwyh_db_password="$(openssl rand -hex 32)"
  wygiwyh_admin_password="$(openssl rand -hex 16)"
  # Pre-create the credentials file mode 0600 so the helper's write
  # never lands in a world-readable file, then enforce the mode again.
  (
    umask 077
    : >"$WYGIWYH_CREDS_FILE"
  )
  PG_DB_NAME="wygiwyh" PG_DB_USER="wygiwyh" PG_DB_PASS="$wygiwyh_db_password" PG_DB_CREDS_FILE="$WYGIWYH_CREDS_FILE" setup_postgresql_db
  chmod 600 "$WYGIWYH_CREDS_FILE"
  wygiwyh_write_env_file "$wygiwyh_secret_key" "$wygiwyh_db_password" "$wygiwyh_admin_password" "$WYGIWYH_URL"
  wygiwyh_write_creds_file "$wygiwyh_secret_key" "$wygiwyh_db_password" "$wygiwyh_admin_password" "$WYGIWYH_URL"
  unset wygiwyh_secret_key wygiwyh_db_password wygiwyh_admin_password
  msg_ok "Generated WYGIWYH secrets into ${WYGIWYH_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$WYGIWYH_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Never overwrite an existing copy; if it
# is missing, recover the values from the preserved env file without
# printing them.
if [[ ! -s "$WYGIWYH_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$WYGIWYH_CREDS_FILE"
  )
  wygiwyh_seed_creds_from_env || exit 1
fi
chmod 600 "$WYGIWYH_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/wygiwyh.service
[Unit]
Description=WYGIWYH personal finance tracker (Django + procrastinate worker)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${WYGIWYH_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/wygiwyh
WorkingDirectory=${WYGIWYH_APP_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q wygiwyh
systemctl restart wygiwyh
msg_ok "Created Service"

msg_info "Waiting for WYGIWYH health probe"
if ! wygiwyh_wait_for_health; then
  msg_error "WYGIWYH did not pass the /login/ probe within 120 seconds on $(wygiwyh_env_host):$(wygiwyh_env_port). Check: journalctl -u wygiwyh"
  exit 1
fi
msg_ok "WYGIWYH health probe passed"

case "$(wygiwyh_env_host)" in
127.* | localhost)
  msg_info "Note: WYGIWYH binds loopback ($(wygiwyh_env_host):$(wygiwyh_env_port)) in plain HTTP. For LAN or public use set WYGIWYH_HOST/WYGIWYH_PORT in ${WYGIWYH_ENV_FILE}, set URL to your public origin, add that hostname to DJANGO_ALLOWED_HOSTS, put a TLS reverse proxy in front (set HTTPS_ENABLED=true when it terminates TLS), and restart: systemctl restart wygiwyh."
  ;;
*)
  msg_info "Warning: WYGIWYH binds $(wygiwyh_env_host):$(wygiwyh_env_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network, and set URL/DJANGO_ALLOWED_HOSTS (HTTPS_ENABLED=true behind TLS)."
  ;;
esac
msg_info "Note: a superuser is created on first start from the generated ADMIN_EMAIL and ADMIN_PASSWORD in ${WYGIWYH_ENV_FILE}; the same credentials are in ${WYGIWYH_CREDS_FILE} (mode 0600, root only). Log in at /login/ and change the password or remove the admin variables after first login. The PostgreSQL 16 database/user wygiwyh runs in this container; the password is only in the files above."
msg_info "Note: the launcher runs Django migrations on every service start, so the service needs PostgreSQL reachable first; uploads/import temp/cache live under ${WYGIWYH_VAR_DIR} (back it up with PostgreSQL). Licence: AGPL-3.0-only."

motd_ssh
customize
cleanup_lxc
