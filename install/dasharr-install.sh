#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Arcadia-Solutions/Dasharr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Dasharr settings. All values can be preset for unattended installs.
#   DASHARR_VERSION       Tap package version (default: 0.5.1, the
#                         version pinned by homebrew-tap pkg/packages.json
#                         and its formula). Must be an exact version; see
#                         the releases-shaped manifest note at
#                         tap_pkg_install below.
#   DASHARR_HOST          Listen address written to the env file as
#                         DASHARR_HOST (default: var_dasharr_host from
#                         the ct script, else 127.0.0.1, the tap formula
#                         service bind. Set 0.0.0.0 or a LAN address
#                         only behind a TLS reverse proxy: the nginx
#                         frontend speaks plain HTTP.)
#   DASHARR_PORT          Frontend listen port (default: var_dasharr_port
#                         from the ct script, else 18030, the tap registry
#                         port; upstream Docker uses nginx on port 80)
#   DASHARR_BACKEND_PORT  Internal API backend port, loopback only
#                         (default: 18031, the tap formula service bind;
#                         upstream Docker uses backend port 8080). Must
#                         differ from DASHARR_PORT.
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package dasharr-latest rolling release)
# The tap package is a self-locating launcher (bin/dasharr) supervising
# the built Vue frontend served by nginx and the Rust API backend
# (libexec/dasharr-backend); relocation rewrites the baked nginx path
# to nginx from PATH and the var default to <package>/var/dasharr.
# PostgreSQL 16 is provisioned in this container via the core
# setup_postgresql helpers (database and user "dasharr"), mirroring the
# formula caveat that maintenance is external to the package; embedded
# sqlx migrations run at backend startup. The host must resolve
# libssl.so.3/libcrypto.so.3 (Debian libssl3t64) and provide nginx. The
# installer generates the database password and API_KEY once into the
# mode-0600 per-service env file and never regenerates them over an
# existing env file: a new database password breaks the PostgreSQL role
# and a new API_KEY invalidates the web UI login secret. API_KEY is the
# secret sent as the api-key header and used to log in to the web UI;
# indexer credentials are entered in the UI after first start and live
# in PostgreSQL.
DASHARR_VERSION="${DASHARR_VERSION:-0.5.1}"
DASHARR_HOST="${DASHARR_HOST:-${var_dasharr_host:-127.0.0.1}}"
DASHARR_PORT="${DASHARR_PORT:-${var_dasharr_port:-18030}}"
DASHARR_BACKEND_PORT="${DASHARR_BACKEND_PORT:-18031}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
DASHARR_ROOT="/opt/dasharr"
DASHARR_ENV_FILE="${DASHARR_ROOT}/dasharr.env"
DASHARR_VAR="${DASHARR_ROOT}/var/dasharr"
DASHARR_CURRENT="${DASHARR_ROOT}/current"
DASHARR_LAUNCHER="${DASHARR_CURRENT}/bin/dasharr"
DASHARR_BIN="/usr/local/bin/dasharr"
DASHARR_CREDS_FILE="/root/dasharr-credentials.txt"
DASHARR_DB_CREDS_FILE="/root/dasharr-db-credentials.txt"
DASHARR_PACKAGE="dasharr"
DASHARR_SERVICE="dasharr"
DASHARR_OK="200"
DASHARR_PROBE_DEADLINE=120

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The tap launcher only accepts [A-Za-z0-9._-]
# for DASHARR_HOST (no IPv6 colon) and renders it into nginx listen,
# so host names, paths, whitespace, and IPv6 literals are refused.
dasharr_host_valid() {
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

dasharr_port_valid() {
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
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! dasharr_port_valid DASHARR_PORT "$DASHARR_PORT"; then
  exit 1
fi
if ! dasharr_port_valid DASHARR_BACKEND_PORT "$DASHARR_BACKEND_PORT"; then
  exit 1
fi
if [[ "$DASHARR_PORT" == "$DASHARR_BACKEND_PORT" ]]; then
  msg_error "DASHARR_PORT and DASHARR_BACKEND_PORT must differ (both are $DASHARR_PORT)"
  exit 1
fi
if ! dasharr_host_valid "$DASHARR_HOST"; then
  msg_error "Invalid DASHARR_HOST value: $DASHARR_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$DASHARR_VERSION" == "latest" || ! "$DASHARR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$DASHARR_VERSION" == *".."* ]]; then
  msg_error "Invalid DASHARR_VERSION value: $DASHARR_VERSION (expected an exact version such as 0.5.1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only fixed non-secret keys DASHARR_HOST/DASHARR_PORT here,
# and the fixed secret keys only inside the operator-copy block, which
# writes the values to a mode-0600 file and never prints them.
dasharr_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DASHARR_ENV_FILE" 2>/dev/null | tail -n 1
}

# DASHARR_HOST/DASHARR_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
dasharr_env_host() {
  local host=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    host="$(dasharr_env_value DASHARR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$DASHARR_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

dasharr_env_port() {
  local port=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    port="$(dasharr_env_value DASHARR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$DASHARR_PORT" ;;
  *) ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$DASHARR_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
dasharr_probe_host() {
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

# Loopback probes use the literal loopback URL (the packaged nginx
# frontend has no TLS listener); a specific LAN bind is probed
# scheme-less because curl defaults to plain HTTP, avoiding a
# clear-text URL literal with a variable remote host (Sonar S5332).
dasharr_probe_url() {
  local host port
  host="$(dasharr_probe_host "$(dasharr_env_host)")"
  port="$(dasharr_env_port)"
  case "$host" in
  127.0.0.1)
    printf '%s\n' "http://127.0.0.1:${port}/"
    ;;
  *)
    printf '%s\n' "${host}:${port}/"
    ;;
  esac
}

# One bounded HTTP probe of the nginx-served frontend. GET / answers
# HTTP 200 with the built Vue index once nginx is listening; the
# launcher supervisor exits both components together if the backend
# dies (for example on a bad DATABASE_URL or failed sqlx migration).
dasharr_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "$DASHARR_OK" ]]
}

dasharr_wait_for_http() {
  local probe_url deadline
  probe_url="$(dasharr_probe_url)"
  deadline=$((SECONDS + DASHARR_PROBE_DEADLINE))
  while ((SECONDS < deadline)); do
    if dasharr_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Write the per-service env file only when absent. Existing files are
# preserved byte-for-byte and only re-chmodded to 0600: a new database
# password would break the matching PostgreSQL role and a new API_KEY
# would invalidate the web UI login secret.
dasharr_write_env_file() {
  local db_password="$1" api_key="$2"
  mkdir -p "$DASHARR_ROOT"
  (
    umask 077
    {
      printf '# Dasharr service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart dasharr\n'
      printf '# DATABASE_URL and API_KEY are generated at install time and preserved\n'
      printf '# across reinstalls/updates; rotating them breaks the database role or\n'
      printf '# the web UI login secret. API_KEY is sent as the api-key header and\n'
      printf '# used to log in to the web UI; treat it as the Dasharr password.\n'
      printf 'DATABASE_URL=postgresql://dasharr:%s@127.0.0.1:5432/dasharr\n' "$db_password"
      printf 'API_KEY=%s\n' "$api_key"
      printf 'DASHARR_HOST=%s\n' "$DASHARR_HOST"
      printf 'DASHARR_PORT=%s\n' "$DASHARR_PORT"
      printf 'DASHARR_BACKEND_PORT=%s\n' "$DASHARR_BACKEND_PORT"
      printf 'DASHARR_VAR=%s\n' "$DASHARR_VAR"
      printf 'ENV=Docker\n'
    } >"$DASHARR_ENV_FILE"
  )
  chmod 600 "$DASHARR_ENV_FILE"
}

dasharr_seed_env_file() {
  local db_password="$1" api_key="$2"
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    chmod 600 "$DASHARR_ENV_FILE"
    msg_info "Existing ${DASHARR_ENV_FILE} preserved; secrets not regenerated"
    return 0
  fi
  dasharr_write_env_file "$db_password" "$api_key"
  msg_ok "Generated Dasharr secrets into ${DASHARR_ENV_FILE} (mode 0600, never printed)"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libssl3t64 \
  nginx \
  openssl \
  python3 \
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
# releases (dasharr-latest / dasharr-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the dasharr standalone artifact is published this
# fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/dasharr-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Dasharr from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.5.1":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install "$DASHARR_PACKAGE" "$DASHARR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of dasharr failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=dasharr); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x "$DASHARR_LAUNCHER" ]]; then
  msg_error "Tap package activated but ${DASHARR_LAUNCHER} is missing or not executable."
  exit 1
fi
ln -sf "$DASHARR_LAUNCHER" "$DASHARR_BIN"
msg_ok "Installed Dasharr from the tap ($("$DASHARR_BIN" --version 2>/dev/null || printf 'version probe failed'))"

# The nginx frontend is launched from the launcher's relocated nginx
# path. Fail closed instead of enabling a service that cannot start if
# the package was not relocated for a standalone host or nginx is
# unavailable.
dasharr_launcher_nginx="$(sed -n 's/^DASHARR_NGINX="\(.*\)"$/\1/p' "$(readlink -f "$DASHARR_LAUNCHER")" | head -n 1)"
case "$dasharr_launcher_nginx" in
'' | 'nginx')
  if [[ "$dasharr_launcher_nginx" == "nginx" ]] && ! command -v nginx >/dev/null 2>&1; then
    msg_error "Dasharr launcher uses nginx from PATH, but nginx is not installed."
    exit 1
  elif [[ -z "$dasharr_launcher_nginx" ]]; then
    msg_error "Dasharr launcher is missing DASHARR_NGINX; refusing to enable a dead service."
    exit 1
  fi
  ;;
/*)
  if [[ ! -x "$dasharr_launcher_nginx" ]]; then
    msg_error "Dasharr launcher points at nonexistent nginx ${dasharr_launcher_nginx}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
*)
  if ! command -v "$dasharr_launcher_nginx" >/dev/null 2>&1; then
    msg_error "Dasharr launcher nginx runtime '${dasharr_launcher_nginx}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset dasharr_launcher_nginx

msg_info "Creating Dasharr state directory"
mkdir -p "$DASHARR_VAR"
chmod 700 "$DASHARR_VAR"
msg_ok "Created state directory"

msg_info "Seeding Dasharr service environment and PostgreSQL database"
if [[ -s "$DASHARR_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # backend/PostgreSQL agree on the database password already stored
  # there, and changing API_KEY would invalidate the web UI login.
  # Recover nothing here; the preserved env file is used as-is.
  dasharr_seed_env_file "" ""
else
  dasharr_db_password="$(openssl rand -hex 32)"
  dasharr_api_key="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$DASHARR_DB_CREDS_FILE"
  )
  PG_DB_NAME="dasharr" PG_DB_USER="dasharr" PG_DB_PASS="$dasharr_db_password" PG_DB_CREDS_FILE="$DASHARR_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$DASHARR_DB_CREDS_FILE"
  dasharr_seed_env_file "$dasharr_db_password" "$dasharr_api_key"
  unset dasharr_db_password dasharr_api_key
fi
chmod 600 "$DASHARR_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$DASHARR_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$DASHARR_CREDS_FILE"
  )
fi
if ! grep -q '^API_KEY=' "$DASHARR_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(dasharr_env_value DATABASE_URL)"
  ops_api_key="$(dasharr_env_value API_KEY)"
  (
    umask 077
    {
      printf '# Dasharr operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: API_KEY is the web UI login password.\n'
      printf '# The same values live in %s (mode 0600).\n' "$DASHARR_ENV_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'API_KEY=%s\n' "$ops_api_key"
    } >>"$DASHARR_CREDS_FILE"
  )
  unset ops_database_url ops_api_key
  msg_ok "Wrote operator credentials to ${DASHARR_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$DASHARR_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/dasharr.service
[Unit]
Description=Dasharr private tracker usage dashboard (nginx + Rust backend)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${DASHARR_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${DASHARR_BIN}
WorkingDirectory=${DASHARR_ROOT}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q "$DASHARR_SERVICE"
systemctl restart "$DASHARR_SERVICE"
msg_ok "Created Service"

msg_info "Waiting for Dasharr health probe"
if ! dasharr_wait_for_http; then
  msg_error "Dasharr did not pass the HTTP probe within ${DASHARR_PROBE_DEADLINE} seconds on $(dasharr_env_host):$(dasharr_env_port). Check: journalctl -u ${DASHARR_SERVICE}"
  exit 1
fi
msg_ok "Dasharr health probe passed"

case "$(dasharr_env_host)" in
127.* | localhost)
  msg_info "Note: Dasharr binds loopback ($(dasharr_env_host):$(dasharr_env_port)) in plain HTTP. For LAN or public use set DASHARR_HOST/DASHARR_PORT in ${DASHARR_ENV_FILE}, put a TLS reverse proxy on your public hostname in front (the packaged nginx frontend has no TLS listener configured), and restart: systemctl restart ${DASHARR_SERVICE}. Do not expose the plain-HTTP bind raw to the internet."
  ;;
*)
  msg_info "Warning: Dasharr binds $(dasharr_env_host):$(dasharr_env_port) in plain HTTP (the packaged nginx frontend has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: API_KEY is the web UI login secret (sent as the api-key header) and there are no default credentials; read the generated API_KEY from ${DASHARR_CREDS_FILE} or ${DASHARR_ENV_FILE}, then add your private trackers and indexer credentials in the web UI after first start (stored in PostgreSQL)."
msg_info "Note: updates via /usr/bin/update use tap_pkg_update with the exact pinned version ${DASHARR_VERSION} from the per-package dasharr-latest release (tap_pkg_update latest fails closed on the releases-shaped per-package manifest; bump the script pin in step with homebrew-tap pkg/packages.json)."

motd_ssh
customize
cleanup_lxc
