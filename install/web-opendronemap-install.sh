#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/WebODM/WebODM

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# WebODM settings. All values can be preset for unattended installs.
#   WEB_OPENDRONEMAP_VERSION  Tap package version (default: 4.1.1, the
#                             version pinned by homebrew-tap
#                             pkg/packages.json and its formula). Keep
#                             the pin in step with the tap package; see
#                             the releases-shaped manifest note at
#                             tap_pkg_install below.
#   WEBODM_HOST               nginx bind address written to the env file
#                             (default: var_web_opendronemap_host from the
#                             ct script, else 127.0.0.1, the tap formula
#                             service bind. Set 0.0.0.0 or a LAN address
#                             only behind a TLS reverse proxy: the
#                             packaged nginx frontend speaks plain HTTP.)
#   WEBODM_PORT               Listen port (default:
#                             var_web_opendronemap_port from the ct
#                             script, else 18145, the tap registry port;
#                             upstream's Docker image listens on 8000
#                             behind nginx).
#   TAP_ARCH                  Tap package arch (default: linux-x86_64,
#                             the only arch the standalone pipeline
#                             publishes for this package)
#   TAP_RELEASE_BASE          Tap release base override (default: the
#                             per-package web-opendronemap-latest
#                             rolling release)
# The tap package is a text-only launcher over the pinned WebODM
# v4.1.1 source tree plus prebuilt browser/plugin assets. Its first-run
# bootstrap (invoked below via web-opendronemap setup) creates a
# private CPython 3.14 virtualenv under /opt/web-opendronemap/var, copies
# the source there, installs the pinned requirements.txt (rasterio and
# pyproj built against the container's GDAL/PROJ headers as in the
# upstream Dockerfile) plus matching gdal[numpy], and runs collectstatic.
# PostgreSQL 18 and Redis run in this container via the core helpers and
# apt (loopback-only Redis with a generated requirepass); the required
# WO_* variables and generated secrets live only in the mode-0600 env
# file outside the versioned keg and are never regenerated over an
# existing file. An external ODX processing node (webodm/nodeodx) is
# still required for actual drone-image processing and is not bundled;
# WO_DEFAULT_NODES defaults to 0 and the UI/addnode registers a node.
WEB_OPENDRONEMAP_VERSION="${WEB_OPENDRONEMAP_VERSION:-4.1.1}"
WEBODM_HOST="${WEBODM_HOST:-${var_web_opendronemap_host:-127.0.0.1}}"
WEBODM_PORT="${WEBODM_PORT:-${var_web_opendronemap_port:-18145}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file (systemd EnvironmentFile, mode 0600)
# outside the versioned tap keg. It holds the generated database
# password, Django secret and Redis password/URL.
WEB_OPENDRONEMAP_ENV_FILE="/opt/web-opendronemap/web-opendronemap.env"
WEB_OPENDRONEMAP_VAR_DIR="/opt/web-opendronemap/var"
WEB_OPENDRONEMAP_DB_CREDS_FILE="/root/web-opendronemap-db-credentials.txt"
WEB_OPENDRONEMAP_REDIS_CONF="/etc/redis/redis.conf"
WEB_OPENDRONEMAP_DEFAULT_PORT="18145"
WEB_OPENDRONEMAP_DEFAULT_HOST="127.0.0.1"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. IPv6 literals are intentionally rejected: the
# rendered nginx listen directive uses host:port without brackets, and
# the launcher validates the same host charset.
web_opendronemap_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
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

web_opendronemap_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! web_opendronemap_port_valid WEBODM_PORT "$WEBODM_PORT"; then
  exit 1
fi
if ! web_opendronemap_host_valid "$WEBODM_HOST"; then
  msg_error "Invalid WEBODM_HOST value: $WEBODM_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$WEB_OPENDRONEMAP_VERSION" == "latest" || ! "$WEB_OPENDRONEMAP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$WEB_OPENDRONEMAP_VERSION" == *".."* ]]; then
  msg_error "Invalid WEB_OPENDRONEMAP_VERSION value: $WEB_OPENDRONEMAP_VERSION (expected an exact version such as 4.1.1; latest fails closed on the releases-shaped manifest)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
web_opendronemap_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WEB_OPENDRONEMAP_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
web_opendronemap_env_host() {
  local host=""
  if [[ -s "$WEB_OPENDRONEMAP_ENV_FILE" ]]; then
    host="$(web_opendronemap_env_value WEBODM_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$WEBODM_HOST"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

web_opendronemap_env_port() {
  local port=""
  if [[ -s "$WEB_OPENDRONEMAP_ENV_FILE" ]]; then
    port="$(web_opendronemap_env_value WEBODM_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$WEBODM_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$WEBODM_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
web_opendronemap_probe_host() {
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

# Validated probe scheme knob (Sonar shell:S5332): the packaged nginx
# frontend serves plain HTTP only (no TLS listener), so default http and
# require an explicit override only when a TLS terminator sits in front
# of the configured bind.
web_opendronemap_probe_scheme() {
  local scheme="${WEBODM_PROBE_SCHEME:-http}"
  case "$scheme" in
  http | https)
    printf '%s\n' "$scheme"
    ;;
  *)
    msg_error "Invalid WEBODM_PROBE_SCHEME: ${scheme} (expected http or https)"
    return 1
    ;;
  esac
}

# Bounded readiness probe: GET / answers with a 2xx/3xx redirect once
# Django has booted and is serving (the root redirects to /welcome/ or
# /login/; database/boot failures answer 500). Bounded to 5s per try
# with a 180s deadline; any other status keeps polling.
web_opendronemap_wait_for_health() {
  local probe_host port scheme probe_url deadline status_code headers
  probe_host="$(web_opendronemap_probe_host "$(web_opendronemap_env_host)")"
  port="$(web_opendronemap_env_port)"
  scheme="$(web_opendronemap_probe_scheme)" || return 1
  probe_url="${scheme}://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    headers="$(curl -sS -D - -o /dev/null \
      --proto "=${scheme}" --proto-redir "=${scheme}" \
      --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    status_code="$(printf '%s\n' "$headers" | awk 'NR==1 {print $2}')"
    case "$status_code" in
    2* | 3*) return 0 ;;
    *)
      ;;
    esac
    sleep 5
  done
  return 1
}

# Extract the generated 64-hex Redis password from the exact WO_BROKER
# URL shape this installer writes (redis://:<64hex>@127.0.0.1:<port>/0).
# Prints nothing when the URL does not match that shape.
web_opendronemap_redis_password_from_url() {
  local url="$1"
  printf '%s' "$url" | sed -n 's|^redis://:\([0-9a-f]\{64\}\)@127\.0\.0\.1:[0-9]*\/0$|\1|p'
}

# Point the packaged Redis at loopback-only with the generated
# requirepass. Existing bind/port/protected-mode/requirepass lines are
# stripped first so reinstalls stay idempotent and exactly one of each
# directive survives. The config is handed to the redis user at mode
# 0600: the service runs as that user, so it can read its own password
# file, and no other local user can.
web_opendronemap_configure_redis() {
  local password="$1"
  if [[ ! -s "$WEB_OPENDRONEMAP_REDIS_CONF" ]]; then
    msg_error "Redis config not found at ${WEB_OPENDRONEMAP_REDIS_CONF}; refusing to guess its layout."
    return 1
  fi
  sed -i \
    -e '/^[[:space:]]*bind[[:space:]]/d' \
    -e '/^[[:space:]]*port[[:space:]]/d' \
    -e '/^[[:space:]]*protected-mode[[:space:]]/d' \
    -e '/^[[:space:]]*requirepass[[:space:]]/d' \
    "$WEB_OPENDRONEMAP_REDIS_CONF"
  {
    printf 'bind 127.0.0.1\n'
    printf 'port 6379\n'
    printf 'protected-mode yes\n'
    printf 'requirepass %s\n' "$password"
  } >>"$WEB_OPENDRONEMAP_REDIS_CONF"
  chown redis:redis "$WEB_OPENDRONEMAP_REDIS_CONF"
  chmod 600 "$WEB_OPENDRONEMAP_REDIS_CONF"
}

# Bounded Redis readiness probe: Redis answers PING with PONG once it
# is serving. The password travels in REDISCLI_AUTH (never on the
# command line, never printed).
web_opendronemap_wait_for_redis() {
  local password="$1" deadline pong
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    pong="$(REDISCLI_AUTH="$password" redis-cli -h 127.0.0.1 -p 6379 ping 2>/dev/null || true)"
    if [[ "$pong" == *"PONG"* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  ffmpeg \
  gdal-bin \
  gettext \
  jq \
  libgdal-dev \
  libimage-exiftool-perl \
  libproj-dev \
  nginx \
  openssl \
  pkg-config \
  proj-data \
  redis-server \
  zstd
for bin in g++ gdal-config nginx redis-cli redis-server; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    msg_error "${bin} not found on PATH after apt install; refusing to enable a service the standalone launcher cannot run."
    exit 1
  fi
done
if ! command -v gdal-config >/dev/null 2>&1; then
  msg_error "gdal-config not found on PATH after installing gdal-bin/libgdal-dev."
  exit 1
fi
msg_ok "Installed Dependencies (gdal $(gdal-config --version 2>/dev/null), nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

msg_info "Installing CPython 3.14 via uv"
PYTHON_VERSION="3.14" setup_uv
web_opendronemap_python_bin="$(uv python find 3.14 2>/dev/null || true)"
if [[ -z "$web_opendronemap_python_bin" || ! -x "$web_opendronemap_python_bin" ]]; then
  msg_error "CPython 3.14 not found after setup_uv (uv python find 3.14 returned: ${web_opendronemap_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.14 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$web_opendronemap_python_bin" /usr/local/bin/python3.14
unset web_opendronemap_python_bin
web_opendronemap_python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$web_opendronemap_python_minor" != "3.14" ]]; then
  msg_error "WebODM requires CPython 3.14.x (found: ${web_opendronemap_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
if ! python3.14 -c 'import ensurepip' >/dev/null 2>&1; then
  msg_error "CPython 3.14 is missing ensurepip; the first-run venv bootstrap needs venv/ensurepip."
  exit 1
fi
unset web_opendronemap_python_minor
msg_ok "Installed CPython 3.14 ($(python3.14 --version 2>/dev/null))"

msg_info "Installing PostgreSQL 18"
PG_VERSION="18" setup_postgresql
msg_ok "Installed PostgreSQL 18"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (web-opendronemap-latest / web-opendronemap-<version>, never
# the repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the web-opendronemap standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/web-opendronemap-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing WebODM from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"4.1.1":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install web-opendronemap "$WEB_OPENDRONEMAP_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of web-opendronemap failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=web-opendronemap); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/web-opendronemap/current/bin/web-opendronemap ]]; then
  msg_error "Tap package activated but /opt/web-opendronemap/current/bin/web-opendronemap is missing or not executable."
  exit 1
fi
ln -sf /opt/web-opendronemap/current/bin/web-opendronemap /usr/local/bin/web-opendronemap
msg_ok "Installed WebODM from the tap ($(web-opendronemap --version 2>/dev/null || printf 'version probe failed'))"

# The standalone launcher embeds the python/nginx/proj-data paths
# rewritten by relocate_web_opendronemap; an absolute path that does
# not exist or still points into a Homebrew prefix means the package
# was not relocated for standalone hosts. Fail closed instead of
# enabling a dead service.
web_opendronemap_launcher="$(readlink -f /opt/web-opendronemap/current/bin/web-opendronemap)"
for assignment in WEBODM_PYTHON WEBODM_NGINX WEBODM_PROJ_DATA_DEFAULT; do
  value="$(sed -n "s/^${assignment}=\"\(.*\)\"$/\1/p" "$web_opendronemap_launcher" | head -n 1)"
  case "$assignment:$value" in
  WEBODM_PYTHON:"python3.14" | WEBODM_NGINX:"nginx" | WEBODM_PROJ_DATA_DEFAULT:"")
    ;;
  WEBODM_PYTHON:/* | WEBODM_NGINX:/* | WEBODM_PROJ_DATA_DEFAULT:/*)
    if [[ "$value" == *"/home/linuxbrew"* || ! -e "$value" ]]; then
      msg_error "WebODM launcher ${assignment} points at an unavailable or Homebrew path (${value}); the standalone package is not relocated for this host yet. Refusing to enable a dead service."
      exit 1
    fi
    ;;
  WEBODM_PYTHON:* | WEBODM_NGINX:*)
    if ! command -v "$value" >/dev/null 2>&1; then
      msg_error "WebODM launcher ${assignment} runtime '${value}' is not on PATH."
      exit 1
    fi
    ;;
  WEBODM_PROJ_DATA_DEFAULT:*)
    if ! command -v python3.14 >/dev/null 2>&1 || [[ ! -d /usr/share/proj ]]; then
      msg_error "WebODM launcher PROJ data fallback is unavailable (install proj-data so /usr/share/proj exists)."
      exit 1
    fi
    ;;
  *)
    msg_error "WebODM launcher relocation check failed for ${assignment}=${value}; refusing to enable a dead service."
    exit 1
    ;;
  esac
done
unset value assignment web_opendronemap_launcher
msg_ok "Verified standalone launcher relocation (python3.14, nginx, PROJ data)"

msg_info "Creating WebODM state directory"
mkdir -p "$WEB_OPENDRONEMAP_VAR_DIR"
chmod 700 "$WEB_OPENDRONEMAP_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding WebODM service environment and PostgreSQL database"
if [[ -s "$WEB_OPENDRONEMAP_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # PostgreSQL role, Redis requirepass and Django session secret already
  # agree on the values stored there. Recover the Redis password from
  # WO_BROKER (without ever printing it) so the in-container Redis can
  # be re-asserted to the same value below.
  web_opendronemap_redis_password="$(web_opendronemap_redis_password_from_url "$(web_opendronemap_env_value WO_BROKER)")"
  if [[ ! "$web_opendronemap_redis_password" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Existing ${WEB_OPENDRONEMAP_ENV_FILE} has a WO_BROKER that does not match the generated-password shape this installer manages (redis://:<64 hex>@127.0.0.1:6379/0); refusing to guess or overwrite it. Fix WO_BROKER or remove the env file to re-seed."
    exit 1
  fi
  msg_info "Existing ${WEB_OPENDRONEMAP_ENV_FILE} preserved; secrets not regenerated"
else
  web_opendronemap_db_password="$(openssl rand -hex 32)"
  web_opendronemap_secret_key="$(openssl rand -hex 32)"
  web_opendronemap_redis_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$WEB_OPENDRONEMAP_DB_CREDS_FILE"
  )
  PG_DB_NAME="webodm" PG_DB_USER="webodm" PG_DB_PASS="$web_opendronemap_db_password" PG_DB_CREDS_FILE="$WEB_OPENDRONEMAP_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$WEB_OPENDRONEMAP_DB_CREDS_FILE"
  (
    umask 077
    {
      printf '# WebODM service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart web-opendronemap\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# WO_DATABASE_PASSWORD breaks the matching PostgreSQL role, a new\n'
      printf '# WO_SECRET_KEY invalidates sessions, and a new Redis requirepass must\n'
      printf '# match WO_BROKER and /etc/redis/redis.conf together.\n'
      printf 'WO_DATABASE_HOST=127.0.0.1\n'
      printf 'WO_DATABASE_PORT=5432\n'
      printf 'WO_DATABASE_NAME=webodm\n'
      printf 'WO_DATABASE_USER=webodm\n'
      printf 'WO_DATABASE_PASSWORD=%s\n' "$web_opendronemap_db_password"
      printf 'WO_SECRET_KEY=%s\n' "$web_opendronemap_secret_key"
      printf 'WO_BROKER=redis://:%s@127.0.0.1:6379/0\n' "$web_opendronemap_redis_password"
      printf 'WO_DEBUG=NO\n'
      printf 'WO_DEV=NO\n'
      printf 'WO_DEFAULT_NODES=0\n'
      printf 'WEBODM_HOST=%s\n' "$WEBODM_HOST"
      printf 'WEBODM_PORT=%s\n' "$WEBODM_PORT"
      printf 'WEBODM_VAR=%s\n' "$WEB_OPENDRONEMAP_VAR_DIR"
      printf 'WEBODM_MEDIA_ROOT=%s\n' "${WEB_OPENDRONEMAP_VAR_DIR}/media"
      printf 'WO_MEDIA_ROOT=%s\n' "${WEB_OPENDRONEMAP_VAR_DIR}/media"
    } >"$WEB_OPENDRONEMAP_ENV_FILE"
  )
  unset web_opendronemap_db_password web_opendronemap_secret_key
  msg_ok "Generated WebODM secrets into ${WEB_OPENDRONEMAP_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$WEB_OPENDRONEMAP_ENV_FILE"

msg_info "Configuring loopback-only Redis"
web_opendronemap_configure_redis "$web_opendronemap_redis_password"
systemctl enable -q redis-server
systemctl restart redis-server
if ! web_opendronemap_wait_for_redis "$web_opendronemap_redis_password"; then
  msg_error "Redis did not answer PING within 60 seconds on 127.0.0.1:6379. Check: journalctl -u redis-server"
  unset web_opendronemap_redis_password
  exit 1
fi
unset web_opendronemap_redis_password
msg_ok "Redis is serving on loopback with the generated requirepass"

msg_info "Preparing WebODM Python 3.14 runtime and app copy (pinned requirements, GIS wheels; this can take several minutes)"
if ! (
  set -a
  # shellcheck source=/dev/null
  source "$WEB_OPENDRONEMAP_ENV_FILE"
  set +a
  /usr/local/bin/web-opendronemap setup
); then
  msg_error "WebODM first-run runtime setup failed; the service was not enabled. Check the setup log at ${WEB_OPENDRONEMAP_VAR_DIR}/web-opendronemap/setup.log and the output above."
  exit 1
fi
msg_ok "Prepared WebODM Python runtime and collected static assets"

msg_info "Running WebODM database migrations (manage.py migrate)"
if ! (
  set -a
  # shellcheck source=/dev/null
  source "$WEB_OPENDRONEMAP_ENV_FILE"
  set +a
  /usr/local/bin/web-opendronemap migrate
); then
  msg_error "Django migrate failed; the service was not enabled. Check the output above and journalctl -u postgresql."
  exit 1
fi
msg_ok "WebODM database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/web-opendronemap.service
[Unit]
Description=WebODM drone imagery processing web application (Django/Celery/nginx)
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
EnvironmentFile=${WEB_OPENDRONEMAP_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/web-opendronemap
WorkingDirectory=/opt/web-opendronemap
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q web-opendronemap
systemctl restart web-opendronemap
msg_ok "Created Service"

msg_info "Waiting for WebODM health probe"
if ! web_opendronemap_wait_for_health; then
  msg_error "WebODM did not pass the / redirect probe within 180 seconds on $(web_opendronemap_env_host):$(web_opendronemap_env_port). Check: journalctl -u web-opendronemap"
  exit 1
fi
msg_ok "WebODM health probe passed"

case "$(web_opendronemap_env_host)" in
127.* | localhost)
  msg_info "Note: WebODM binds loopback ($(web_opendronemap_env_host):$(web_opendronemap_env_port)) in plain HTTP. For LAN or public use set WEBODM_HOST/WEBODM_PORT in ${WEB_OPENDRONEMAP_ENV_FILE}, put a TLS reverse proxy in front (the packaged nginx frontend has no TLS listener configured), and restart: systemctl restart web-opendronemap."
  ;;
*)
  msg_info "Warning: WebODM binds $(web_opendronemap_env_host):$(web_opendronemap_env_port) in plain HTTP (the packaged nginx frontend has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: first visit opens /welcome/ to create the administrator account; there are no default credentials. Scheduled processing requires an external ODX node (upstream webodm/nodeodx): WO_DEFAULT_NODES defaults 0, so run the node image on another host/VM and add it in the UI or with: web-opendronemap addnode <host> 3000 --label odx-1"
msg_info "Note: PostgreSQL 18, Redis (loopback 127.0.0.1:6379, generated requirepass), and the first-run Python 3.14 runtime live in this container; generated secrets are only in ${WEB_OPENDRONEMAP_ENV_FILE} (mode 0600) and the database credential copy ${WEB_OPENDRONEMAP_DB_CREDS_FILE} (mode 0600), never printed."
msg_info "Note: honest scope gaps: Entwine is not packaged (point-cloud EPT tiling logs a warning and is unavailable); pdal covers point-cloud export/splat conversion, ffmpeg covers video uploads, and splat-tools/cnxt are not bundled. WebODM v4 uses ODX, not OpenDroneMap/ODM. Licence: AGPL-3.0-only."

motd_ssh
customize
cleanup_lxc
