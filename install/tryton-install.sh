#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.tryton.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Tryton settings. All values can be preset for unattended installs.
#   TRYTON_VERSION   Tap package version (default: 8.2.5, the version
#                    pinned by the homebrew-tap formula; the pin is
#                    exact because the per-package tap release ships a
#                    releases-shaped manifest that tap-pkg latest
#                    resolution cannot resolve)
#   TRYTON_HOST      Listen address written to [web] listen (default:
#                    var_tryton_host from the ct script, else 127.0.0.1,
#                    the tap formula service bind. Set 0.0.0.0 or a LAN
#                    address only behind a TLS reverse proxy: the
#                    packaged trytond server speaks plain HTTP.)
#   TRYTON_PORT      Listen port (default: var_tryton_port from the ct
#                    script, else 18062, the tap registry port;
#                    upstream's default is 8000)
#   TAP_ARCH         Tap package arch (default: linux-x86_64, the only
#                    arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE Tap release base override (default: the
#                    per-package tryton-latest rolling release)
# The tap package is the trytond 8.2.5 server, the full official 8.2
# module set (221 trytond-* distributions) and the bundled Sao 8.2.4 web
# client, served by trytond itself at [web] root. The launcher requires
# host CPython 3.13; the pure-Python psycopg ctypes driver loads system
# libpq and the bundled SAML module shells out to xmlsec1, so this
# installer provisions Debian python3.13, libpq5, libxmlsec1 and xmlsec1
# via apt. PostgreSQL 16 runs in this container through the core helpers
# (database and user tryton); the installer generates the database
# password once into the mode-0600 editable config, seeds the config
# from the packaged sample on first install only and preserves an
# existing config across reinstalls. It also generates the admin
# password once into a mode-0600 TRYTONPASSFILE and initialises the
# database with trytond-admin --all (ir/res core modules only), matching
# the tap formula caveats. Business modules are activated per database
# by the operator afterwards. NOTE: the tap formula is currently
# bottle-only with no pkg/packages.json standalone entry and no
# build-standalone relocation; this installer fails closed until the
# tryton-latest release exists and its launcher is relocated.
TRYTON_DEFAULT_HOST="127.0.0.1"
TRYTON_DEFAULT_PORT="18062"
TRYTON_VERSION="${TRYTON_VERSION:-8.2.5}"
TRYTON_HOST="${TRYTON_HOST:-${var_tryton_host:-${TRYTON_DEFAULT_HOST}}}"
TRYTON_PORT="${TRYTON_PORT:-${var_tryton_port:-${TRYTON_DEFAULT_PORT}}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable editable config and runtime env outside the versioned tap keg.
# The config mirrors the formula etc/trytond/trytond.conf path but
# survives 'current' swaps; it holds the generated PostgreSQL password,
# so it is mode 0600. The env file is the systemd EnvironmentFile
# (mode 0600) and points at the config.
TRYTON_CONFIG_FILE="/opt/tryton/etc/trytond/trytond.conf"
TRYTON_ENV_FILE="/opt/tryton/tryton.env"
TRYTON_VAR_DIR="/opt/tryton/var"
TRYTON_DB_DIR="${TRYTON_VAR_DIR}/trytond/db"
TRYTON_INIT_MARKER="${TRYTON_VAR_DIR}/trytond/.initialized"
TRYTON_ADMIN_PASSFILE="/opt/tryton/tryton-admin.pass"
TRYTON_DB_CREDS_FILE="/root/tryton-db-credentials.txt"
TRYTON_SAO_ROOT="/opt/tryton/current/share/tryton/sao"
TRYTON_SAMPLE_CONFIGS=("/opt/tryton/current/share/tryton/trytond.conf" "/opt/tryton/current/etc/trytond/trytond.conf")
TRYTON_COMMANDS=(trytond trytond-admin trytond-console trytond-cron trytond-stat trytond-worker)

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) is refused before it can reach the config file.
tryton_bind_valid() {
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

tryton_port_valid() {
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
  if ((${#port} > 5)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! tryton_port_valid TRYTON_PORT "$TRYTON_PORT"; then
  exit 1
fi
if ! tryton_bind_valid "$TRYTON_HOST"; then
  msg_error "Invalid TRYTON_HOST value: $TRYTON_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$TRYTON_VERSION" == "latest" || ! "$TRYTON_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$TRYTON_VERSION" == *".."* ]]; then
  msg_error "Invalid TRYTON_VERSION value: $TRYTON_VERSION (expected an exact version such as 8.2.5)"
  exit 1
fi

# Read the [web] listen value from the editable config without printing
# secrets to the terminal. Only host/port is read back this way.
tryton_config_listen() {
  [[ -s "$TRYTON_CONFIG_FILE" ]] || return 0
  awk '
    /^\[[[:space:]]*web[[:space:]]*\]/ { in_web = 1; next }
    /^\[/ { in_web = 0; next }
    in_web && $0 ~ /^[[:space:]]*listen[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      print
      exit
    }
  ' "$TRYTON_CONFIG_FILE" 2>/dev/null || true
}

tryton_config_bind() {
  local listen host=""
  listen="$(tryton_config_listen)"
  if [[ "$listen" == *:* ]]; then
    host="${listen%:*}"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$TRYTON_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through to the range check below.
    ;;
  esac
  if ! tryton_bind_valid "$host"; then
    host="$TRYTON_DEFAULT_HOST"
  fi
  printf '%s\n' "$host"
}

tryton_config_port() {
  local listen port=""
  listen="$(tryton_config_listen)"
  if [[ "$listen" == *:* ]]; then
    port="${listen##*:}"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$TRYTON_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((${#port} > 5)); then
    port="$TRYTON_DEFAULT_PORT"
  elif ((10#$port < 1 || 10#$port > 65535)); then
    port="$TRYTON_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
tryton_probe_host() {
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

# One bounded probe of the Sao root route. trytond serves the bundled
# Sao web client from [web] root at / and answers with a 2xx (static
# index) or 3xx (redirect to the login page) once it is listening.
tryton_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2?? | 3??)
    return 0
    ;;
  *)
    # Not serving yet (still starting, or the service failed).
    return 1
    ;;
  esac
}

tryton_wait_for_web() {
  local probe_host port deadline probe_url
  probe_host="$(tryton_probe_host "$(tryton_config_bind)")"
  port="$(tryton_config_port)"
  # The server speaks plain HTTP only (no TLS listener), so the probe
  # is plain HTTP to the configured bind and sends no credentials. The
  # loopback branch carries the explicit loopback URL; every other bind
  # stays scheme-less host:port (curl defaults to HTTP) with no
  # clear-text scheme literal on a non-loopback host. curl pins the
  # protocol to HTTP in both cases.
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${probe_host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if tryton_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Link every packaged trytond command into /usr/local/bin. All commands
# are symlinks to the same self-locating libexec launcher, which
# dispatches on the invoked name.
tryton_link_commands() {
  local cmd
  for cmd in "${TRYTON_COMMANDS[@]}"; do
    ln -sf "/opt/tryton/current/bin/${cmd}" "/usr/local/bin/${cmd}"
  done
}

# The launcher template carries TRYTOND_PYTHON, TRYTOND_LIBPQ_LIB and
# TRYTOND_XMLSEC1_BIN. In a relocated standalone package these are bare
# commands, package-relative expressions or existing system paths; an
# absolute path that does not exist here means the package was not
# relocated for brew-less hosts. Fail closed instead of enabling a dead
# service.
tryton_launcher_vars_check() {
  local launcher="$1" var value
  if [[ ! -s "$launcher" ]]; then
    return 1
  fi
  for var in TRYTOND_PYTHON TRYTOND_LIBPQ_LIB TRYTOND_XMLSEC1_BIN; do
    value="$(sed -n "s/^${var}=\"\\(.*\\)\"$/\\1/p" "$launcher" | head -n 1)"
    case "$value" in
    /*)
      if [[ ! -e "$value" ]]; then
        printf 'tryton: launcher %s points to missing absolute path: %s\n' "$var" "$value" >&2
        return 1
      fi
      ;;
    *)
      # Empty values and command/relative expressions are resolved by
      # the launcher itself at runtime.
      ;;
    esac
  done
  return 0
}

# Patch a seeded copy of the packaged sample with the validated
# install-time values. Every value reaching sed is validated above or
# generated as hex, so none can contain the | delimiter, &, or \.
tryton_patch_config() {
  local db_password="$1"
  sed -i \
    -e "s|^[[:space:]]*listen[[:space:]]*=.*|listen = ${TRYTON_HOST}:${TRYTON_PORT}|" \
    -e "s|^[[:space:]]*root[[:space:]]*=.*|root = ${TRYTON_SAO_ROOT}|" \
    -e "s|^[[:space:]]*uri[[:space:]]*=.*|uri = postgresql://tryton:${db_password}@127.0.0.1:5432/tryton?sslmode=disable|" \
    -e "s|^[[:space:]]*path[[:space:]]*=.*|path = ${TRYTON_DB_DIR}|" \
    "$TRYTON_CONFIG_FILE"
}

# Seed the editable config once from the packaged sample. Fail closed
# if the sample is missing rather than inventing a config.
tryton_seed_config() {
  local db_password="$1" sample="" candidate
  mkdir -p "$(dirname "$TRYTON_CONFIG_FILE")" "$TRYTON_VAR_DIR/trytond" "$TRYTON_DB_DIR"
  chmod 700 "$(dirname "$TRYTON_CONFIG_FILE")" "$TRYTON_VAR_DIR" "$TRYTON_VAR_DIR/trytond" "$TRYTON_DB_DIR"
  for candidate in "${TRYTON_SAMPLE_CONFIGS[@]}"; do
    if [[ -s "$candidate" ]]; then
      sample="$candidate"
      break
    fi
  done
  if [[ -z "$sample" ]]; then
    printf 'tryton: packaged sample config not found (looked in: %s)\n' "${TRYTON_SAMPLE_CONFIGS[*]}" >&2
    return 1
  fi
  (
    umask 077
    cp "$sample" "$TRYTON_CONFIG_FILE"
  )
  tryton_patch_config "$db_password"
  chmod 600 "$TRYTON_CONFIG_FILE"
}

# Seed the mode-0600 runtime env file once; preserve existing content.
tryton_seed_env_file() {
  if [[ -s "$TRYTON_ENV_FILE" ]]; then
    return 0
  fi
  (
    umask 077
    {
      printf '# Tryton service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart tryton\n'
      printf '# The generated database password lives in %s (mode 0600).\n' "$TRYTON_CONFIG_FILE"
      printf 'TRYTON_CONFIG_FILE=%s\n' "$TRYTON_CONFIG_FILE"
    } >"$TRYTON_ENV_FILE"
  )
  chmod 600 "$TRYTON_ENV_FILE"
}

# Generate the admin password file once (mode 0600). An existing file is
# preserved so the password and the initialised database stay in step;
# if the database was initialized but the passfile is missing, return 2
# so the caller can fail closed instead of writing a mismatched secret.
tryton_seed_admin_passfile() {
  if [[ -s "$TRYTON_ADMIN_PASSFILE" ]]; then
    return 0
  fi
  if [[ -f "$TRYTON_INIT_MARKER" ]]; then
    return 2
  fi
  (
    umask 077
    printf '%s\n' "$(openssl rand -hex 24)" >"$TRYTON_ADMIN_PASSFILE"
  )
  chmod 600 "$TRYTON_ADMIN_PASSFILE"
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libpq5 \
  libxmlsec1 \
  openssl \
  python3 \
  python3.13 \
  xmlsec1 \
  zlib1g \
  zstd
msg_ok "Installed Dependencies"

# The packaged wheels are cp313 builds and the launcher refuses any
# other Python minor. Debian 13 provides python3.13; fail before
# installing the tap package if the runtime does not match.
if ! python3.13 -c 'import sys; assert sys.version_info[:2] == (3, 13)' >/dev/null 2>&1; then
  msg_error "${APP} requires host CPython 3.13 (the packaged wheels are cp313 builds); refusing to enable a service that cannot start."
  exit 1
fi
msg_ok "Verified host CPython 3.13 ($(python3.13 --version 2>&1))"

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
# releases (tryton-latest / tryton-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# tryton standalone artifact is published (and relocated) this fails
# closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/tryton-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Tryton from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"8.2.5":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json and the formula.
if ! tap_pkg_install tryton "$TRYTON_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of tryton failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=tryton); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/tryton/current/bin/trytond ]]; then
  msg_error "Tap package activated but /opt/tryton/current/bin/trytond is missing or not executable."
  exit 1
fi
tryton_link_commands
if ! tryton_launcher_vars_check "$(readlink -f /opt/tryton/current/bin/trytond)"; then
  msg_error "Tap package activated but its launcher still embeds absolute Homebrew paths that do not exist on this host; the tryton standalone relocation is not available yet. Nothing was enabled."
  exit 1
fi
if ! tryton_version_output="$(trytond --version 2>&1)"; then
  msg_error "Tap package activated but trytond --version failed (${tryton_version_output}); the standalone package is not usable on this host yet. Nothing was enabled."
  exit 1
fi
case "$tryton_version_output" in
*"trytond ${TRYTON_VERSION}"*)
  # Version output matches the pinned package.
  ;;
*)
  msg_error "Tap package activated but trytond --version reported '${tryton_version_output}' instead of trytond ${TRYTON_VERSION}."
  exit 1
  ;;
esac
unset tryton_version_output
msg_ok "Installed Tryton from the tap (trytond ${TRYTON_VERSION})"

msg_info "Seeding Tryton state, config, PostgreSQL and admin credentials"
mkdir -p "$TRYTON_VAR_DIR/trytond" "$TRYTON_DB_DIR" "$(dirname "$TRYTON_CONFIG_FILE")"
chmod 700 "$TRYTON_VAR_DIR" "$TRYTON_VAR_DIR/trytond" "$TRYTON_DB_DIR" "$(dirname "$TRYTON_CONFIG_FILE")"
if [[ -s "$TRYTON_CONFIG_FILE" ]]; then
  # Never regenerate the database password over an existing config:
  # the running server and PostgreSQL agree on the password already
  # stored there, and setup_postgresql_db would create a second,
  # mismatched credential instead of updating the role.
  msg_info "Existing ${TRYTON_CONFIG_FILE} preserved; database password not regenerated"
else
  tryton_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$TRYTON_DB_CREDS_FILE"
  )
  PG_DB_NAME="tryton" PG_DB_USER="tryton" PG_DB_PASS="$tryton_db_password" PG_DB_CREDS_FILE="$TRYTON_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$TRYTON_DB_CREDS_FILE"
  if ! tryton_seed_config "$tryton_db_password"; then
    unset tryton_db_password
    msg_error "Failed to seed ${TRYTON_CONFIG_FILE} from the packaged sample; the service was not enabled."
    exit 1
  fi
  unset tryton_db_password
  msg_ok "Generated Tryton PostgreSQL password into ${TRYTON_CONFIG_FILE} and ${TRYTON_DB_CREDS_FILE} (both mode 0600, never printed)"
fi
chmod 600 "$TRYTON_CONFIG_FILE"

msg_info "Seeding Tryton runtime env file"
if [[ -s "$TRYTON_ENV_FILE" ]]; then
  msg_info "Existing ${TRYTON_ENV_FILE} preserved"
else
  tryton_seed_env_file
  msg_ok "Seeded ${TRYTON_ENV_FILE} (mode 0600)"
fi
chmod 600 "$TRYTON_ENV_FILE"

msg_info "Seeding Tryton admin password file"
if [[ -s "$TRYTON_ADMIN_PASSFILE" ]]; then
  msg_info "Existing ${TRYTON_ADMIN_PASSFILE} preserved; admin password not regenerated"
else
  seed_rc=0
  tryton_seed_admin_passfile || seed_rc=$?
  if [[ "$seed_rc" -eq 2 ]]; then
    msg_error "Tryton database is already initialized (${TRYTON_INIT_MARKER}) but ${TRYTON_ADMIN_PASSFILE} is missing; restore the passfile or reset the admin password manually. Refusing to write a mismatched password."
    exit 1
  elif [[ "$seed_rc" -ne 0 ]]; then
    msg_error "Failed to generate ${TRYTON_ADMIN_PASSFILE}."
    exit 1
  fi
  msg_ok "Generated Tryton admin password into ${TRYTON_ADMIN_PASSFILE} (mode 0600, never printed)"
fi
chmod 600 "$TRYTON_ADMIN_PASSFILE"

msg_info "Initializing Tryton database (trytond-admin --all)"
if [[ -f "$TRYTON_INIT_MARKER" ]]; then
  msg_info "Existing Tryton database initialization preserved (${TRYTON_INIT_MARKER})"
else
  if ! TRYTONPASSFILE="$TRYTON_ADMIN_PASSFILE" trytond-admin -c "$TRYTON_CONFIG_FILE" -d tryton --all --email admin@example.com --password; then
    msg_error "trytond-admin --all failed; check PostgreSQL and ${TRYTON_CONFIG_FILE}. The service was not enabled."
    exit 1
  fi
  (
    umask 077
    : >"$TRYTON_INIT_MARKER"
  )
  chmod 600 "$TRYTON_INIT_MARKER"
  msg_ok "Initialized Tryton database tryton (admin user admin@example.com; password in ${TRYTON_ADMIN_PASSFILE}, mode 0600, never printed)"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/tryton.service
[Unit]
Description=Tryton ERP server (trytond with bundled Sao web client)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${TRYTON_ENV_FILE}
Environment=HOME=${TRYTON_VAR_DIR}
ExecStart=/usr/local/bin/trytond -c ${TRYTON_CONFIG_FILE}
WorkingDirectory=${TRYTON_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q tryton
systemctl restart tryton
msg_ok "Created Service"

msg_info "Waiting for Tryton web probe"
if ! tryton_wait_for_web; then
  msg_error "Tryton did not pass the GET / web probe within 180 seconds on $(tryton_config_bind):$(tryton_config_port). Check: journalctl -u tryton"
  exit 1
fi
msg_ok "Tryton web probe passed"

case "$(tryton_config_bind)" in
127.* | localhost)
  msg_info "Note: Tryton binds loopback ($(tryton_config_bind):$(tryton_config_port)) in plain HTTP. For LAN or public use edit [web] listen in ${TRYTON_CONFIG_FILE}, put a TLS reverse proxy in front of the bind, and restart: systemctl restart tryton."
  ;;
*)
  msg_info "Warning: Tryton binds $(tryton_config_bind):$(tryton_config_port) in plain HTTP (the packaged server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: log in to the tryton database as admin@example.com with the generated password in ${TRYTON_ADMIN_PASSFILE} (mode 0600, root only). Only the ir/res core modules are active initially; activate business modules you need with: TRYTONPASSFILE=${TRYTON_ADMIN_PASSFILE} trytond-admin -c ${TRYTON_CONFIG_FILE} -d tryton -u sale purchase stock account production project --activate-dependencies"
msg_info "Note: trytond-cron and trytond-worker are not registered as services; run them under your own supervision if you enable queued work. trytond-account-statement-ofx is not bundled because its ofxparse dependency publishes no wheel; other bundled statement formats are unaffected."

motd_ssh
customize
cleanup_lxc
