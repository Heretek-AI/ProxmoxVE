#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.com/esaqa/psono/psono-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Psono settings. All values can be preset for unattended installs.
#   PSONO_VERSION   Tap package version (default: 7.5.16, the version
#                   pinned by homebrew-tap pkg/packages.json and its
#                   formula). Keep the pin in step with the tap package;
#                   the per-package release ships a releases-shaped
#                   manifest, so tap_pkg_update's "latest" resolution
#                   fails closed and the updater pins this exact version.
#   PSONO_HOST      Listen address written to the env file as PSONO_HOST
#                   (default: var_psono_host from the ct script, else
#                   127.0.0.1, the tap formula service bind. Set 0.0.0.0
#                   or a LAN address only behind a TLS reverse proxy: the
#                   Daphne server speaks plain HTTP.)
#   PSONO_PORT      Listen port (default: var_psono_port from the ct
#                   script, else 18115, the tap registry port; upstream's
#                   Docker default is 80)
#   TAP_ARCH        Tap package arch (default: linux-x86_64, the only arch
#                   the standalone pipeline publishes for this package)
#   TAP_RELEASE_BASE Tap release base override (default: the per-package
#                   psono-latest rolling release)
# The tap package is the self-locating psono launcher plus the Psono
# Django/Daphne sources, the pinned CPython 3.14 dependency closure and the
# pristine settings sample. It requires CPython 3.14 on PATH as python3.14
# (the packaged wheels and compiled scrypt extension are cp314 builds),
# provisioned below via setup_uv. PostgreSQL 16 is external to the package
# and runs in this container via the core setup_postgresql helpers
# (database and user "psono", pgcrypto and ltree extensions created up
# front), mirroring upstream's PostgreSQL deployment. The PostgreSQL
# password and the six Psono server secrets are generated once into the
# mode-0600 /opt/psono/psono.env file and an operator copy at
# /root/psono-credentials.txt; they are never printed or regenerated over
# an existing env file. The editable Psono settings file
# /opt/psono/.psono_server/settings.yaml (mode 0600) is seeded once from
# the keg sample only when absent; the installer uses PSONO_* env
# overrides for the generated secrets and database URL, so the settings
# file stays operator-editable. The Psono API server only is packaged: the
# web client (psono-client), admin client, browser extensions and mobile
# apps are separate upstream projects and are not bundled.
PSONO_VERSION="${PSONO_VERSION:-7.5.16}"
PSONO_HOST="${PSONO_HOST:-${var_psono_host:-127.0.0.1}}"
PSONO_PORT="${PSONO_PORT:-${var_psono_port:-18115}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state outside the versioned tap keg. PSONO_HOME is the parent
# directory Psono expects to contain .psono_server/settings.yaml; the env
# file holds the generated secrets and database URL (mode 0600).
PSONO_INSTALL_DIR="/opt/psono"
PSONO_HOME_DIR="/opt/psono"
PSONO_ENV_FILE="/opt/psono/psono.env"
PSONO_SETTINGS_DIR="/opt/psono/.psono_server"
PSONO_SETTINGS_FILE="/opt/psono/.psono_server/settings.yaml"
PSONO_SAMPLE_SETTINGS="/opt/psono/current/share/psono/settings.yaml"
PSONO_CREDS_FILE="/root/psono-credentials.txt"
PSONO_SITE_PACKAGES="/opt/psono/current/libexec/site-packages"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
psono_host_valid() {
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

psono_port_valid() {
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

if ! psono_port_valid PSONO_PORT "$PSONO_PORT"; then
  exit 1
fi
if ! psono_host_valid "$PSONO_HOST"; then
  msg_error "Invalid PSONO_HOST value: $PSONO_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$PSONO_VERSION" == "latest" || ! "$PSONO_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PSONO_VERSION" == *".."* ]]; then
  msg_error "Invalid PSONO_VERSION value: $PSONO_VERSION (expected an exact version such as 7.5.16)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
psono_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PSONO_ENV_FILE" 2>/dev/null | tail -n 1
}

# PSONO_HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
psono_env_host() {
  local host=""
  if [[ -s "$PSONO_ENV_FILE" ]]; then
    host="$(psono_env_value PSONO_HOST)"
  fi
  case "$host" in
    '' | *[!A-Za-z0-9.:-]*) host="$PSONO_HOST" ;;
    *) ;;
  esac
  printf '%s\n' "$host"
}

psono_env_port() {
  local port=""
  if [[ -s "$PSONO_ENV_FILE" ]]; then
    port="$(psono_env_value PSONO_PORT)"
  fi
  case "$port" in
    '' | *[!0-9]*) port="$PSONO_PORT" ;;
    *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PSONO_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
psono_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0 | :: | 127.* | localhost)
      printf '%s\n' "127.0.0.1"
      ;;
    ::1)
      printf '%s\n' "[::1]"
      ;;
    *)
      printf '%s\n' "$host"
      ;;
  esac
}

# One bounded probe of the upstream health route. GET /healthcheck/
# answers HTTP 200 with JSON {"db_read":{"healthy":true},
# "db_sync":{"healthy":true},"time_sync":{"healthy":true},...} when the
# database answers, all migrations are applied (db_sync) and the clock
# check passes (HEALTHCHECK_TIME_SYNC_ENABLED is disabled in the env
# file so the probe does not depend on outbound NTP). Any other result
# (including HTTP 400 from an unhealthy database/migration state) keeps
# the loop going until the deadline.
psono_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"db_read"'* && "$body" == *'"db_sync"'* && "$body" == *'"healthy":true'* ]]
}

psono_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(psono_probe_host "$(psono_env_host)")"
  port="$(psono_env_port)"
  probe_url="http://${probe_host}:${port}/healthcheck/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if psono_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run 'psono migrate' (manage.py presetup + migrate, idempotent) with the
# env file loaded verbatim: parse KEY=value lines and export each value
# without sourcing or evaluating shell code, so the bcrypt salt's dollar signs
# characters reach Psono unchanged. The launcher never prints secrets.
psono_run_migrations() {
  local launcher="$1"
  if [[ ! -x "$launcher" ]]; then
    msg_error "Psono launcher not found at ${launcher}; the tap package was not activated."
    return 1
  fi
  if [[ ! -s "$PSONO_ENV_FILE" ]]; then
    msg_error "Psono env file ${PSONO_ENV_FILE} not found; reinstall Psono."
    return 1
  fi
  (
    local key value line
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ -z "$line" || "$line" == \#* ]] && continue
      if [[ "$line" != *=* ]]; then
        printf 'psono: invalid line in %s (expected KEY=value)\n' "$PSONO_ENV_FILE" >&2
        exit 1
      fi
      key="${line%%=*}"
      value="${line#*=}"
      if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        printf 'psono: invalid variable name in %s: %s\n' "$PSONO_ENV_FILE" "$key" >&2
        exit 1
      fi
      export "$key=$value"
    done <"$PSONO_ENV_FILE"
    "$launcher" migrate
  )
}

# Seed the editable Psono settings once from the packaged upstream sample
# (never overwriting an operator-edited file). The sample's placeholder
# HOST_URL and ALLOWED_DOMAINS are adjusted for the initial loopback
# install; POSTGRES URL and secrets are overridden by the env file, and
# PSONO_TEMPLATES is exported by the launcher. The file is mode 0600
# because the launcher refuses group/world-readable settings and the
# sample carries secret placeholders until replaced.
psono_seed_settings() {
  local sample="$1" target="$2" host_url="$3"
  mkdir -p -- "$(dirname -- "$target")" || return 1
  chmod 700 -- "$(dirname -- "$target")" || return 1
  if [[ -s "$target" ]]; then
    chmod 600 -- "$target"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    printf 'psono: packaged settings sample not found at %s; cannot seed %s\n' "$sample" "$target" >&2
    return 1
  fi
  (
    umask 077
    cp -- "$sample" "$target"
  ) || return 1
  chmod 600 -- "$target"
  sed -i \
    -e "s|^HOST_URL:.*|HOST_URL: '${host_url}'|" \
    -e "s|^ALLOWED_DOMAINS:.*|ALLOWED_DOMAINS: ['*']|" \
    "$target"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.14 via uv"
PYTHON_VERSION="3.14" setup_uv
psono_python_bin="$(uv python find 3.14 2>/dev/null || true)"
if [[ -z "$psono_python_bin" || ! -x "$psono_python_bin" ]]; then
  msg_error "CPython 3.14 not found after setup_uv (uv python find 3.14 returned: ${psono_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.14 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$psono_python_bin" /usr/local/bin/python3.14
unset psono_python_bin
psono_python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$psono_python_minor" != "3.14" ]]; then
  msg_error "Psono requires CPython 3.14.x (found: ${psono_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset psono_python_minor
msg_ok "Installed CPython 3.14 ($(python3.14 --version 2>/dev/null))"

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
# releases (psono-latest / psono-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# psono standalone artifact is published this fails closed and activates
# nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/psono-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Psono from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,"releases":{...}}), so
# resolving "latest" finds no entry and fails closed. Keep the pin in step
# with homebrew-tap pkg/packages.json.
if ! tap_pkg_install psono "$PSONO_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of psono failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=psono); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/psono/current/bin/psono ]]; then
  msg_error "Tap package activated but /opt/psono/current/bin/psono is missing or not executable."
  exit 1
fi
ln -sf /opt/psono/current/bin/psono /usr/local/bin/psono
msg_ok "Installed Psono from the tap ($(psono --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Python path. In the standalone package that is
# relocated to "python3.14" from PATH; an absolute path that does not
# exist here (or a missing python3.14 on PATH) would make the service
# dead on arrival. Fail closed before creating state.
psono_launcher_python="$(sed -n 's/^PSONO_PYTHON="\(.*\)"$/\1/p' "$(readlink -f /opt/psono/current/bin/psono)" | head -n 1)"
case "$psono_launcher_python" in
  /*)
    if [[ ! -x "$psono_launcher_python" ]]; then
      msg_error "Psono launcher points at nonexistent Python runtime ${psono_launcher_python}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
      exit 1
    fi
    ;;
  python3.14 | "")
    if [[ -z "$psono_launcher_python" ]]; then
      msg_error "Psono launcher is missing PSONO_PYTHON; refusing to enable a dead service."
      exit 1
    fi
    if ! command -v python3.14 >/dev/null 2>&1; then
      msg_error "Psono launcher Python runtime 'python3.14' is not on PATH."
      exit 1
    fi
    ;;
  *)
    if ! command -v "$psono_launcher_python" >/dev/null 2>&1; then
      msg_error "Psono launcher Python runtime '${psono_launcher_python}' is not on PATH."
      exit 1
    fi
    ;;
esac
unset psono_launcher_python

msg_info "Seeding Psono service environment, settings and PostgreSQL database"
if [[ -s "$PSONO_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role, a new SECRET_KEY signs
  # every session out, a new PRIVATE_KEY cannot read existing encrypted
  # data, and a new EMAIL_SECRET_SALT/DB_SECRET changes email hashes and
  # encrypted database columns. PostgreSQL and its role persist across
  # reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${PSONO_ENV_FILE} preserved; secrets not regenerated"
else
  mkdir -p "$PSONO_INSTALL_DIR"
  chmod 700 "$PSONO_INSTALL_DIR"
  psono_db_password="$(openssl rand -hex 32)"
  psono_secret_key="$(openssl rand -hex 32)"
  psono_activation_secret="$(openssl rand -hex 32)"
  psono_db_secret="$(openssl rand -hex 32)"
  if ! psono_email_salt="$(PYTHONPATH="$PSONO_SITE_PACKAGES" python3.14 -c 'import bcrypt; print(bcrypt.gensalt().decode())')" || [[ -z "$psono_email_salt" ]]; then
    msg_error "Could not generate the bcrypt EMAIL_SECRET_SALT from the tap package (bcrypt is missing or broken)."
    exit 1
  fi
  if ! psono_key_lines="$(PYTHONPATH="$PSONO_SITE_PACKAGES" python3.14 -c 'from nacl.public import PrivateKey; import nacl.encoding; box = PrivateKey.generate(); print(box.encode(encoder=nacl.encoding.HexEncoder).decode()); print(box.public_key.encode(encoder=nacl.encoding.HexEncoder).decode())')" || [[ -z "$psono_key_lines" ]]; then
    msg_error "Could not generate the Psono server keypair from the tap package (PyNaCl is missing or broken)."
    exit 1
  fi
  psono_private_key="$(printf '%s\n' "$psono_key_lines" | sed -n '1p')"
  psono_public_key="$(printf '%s\n' "$psono_key_lines" | sed -n '2p')"
  unset psono_key_lines
  if [[ -z "$psono_private_key" || -z "$psono_public_key" ]]; then
    msg_error "Generated Psono keypair is empty; refusing to continue."
    exit 1
  fi
  # Pre-create the credentials files mode 0600 so the helpers' writes
  # never land in a world-readable file, then enforce the mode again.
  (
    umask 077
    : >"$PSONO_CREDS_FILE"
  )
  PG_DB_NAME="psono" PG_DB_USER="psono" PG_DB_PASS="$psono_db_password" PG_DB_EXTENSIONS="pgcrypto,ltree" PG_DB_CREDS_FILE="$PSONO_CREDS_FILE" setup_postgresql_db
  chmod 600 "$PSONO_CREDS_FILE"
  psono_database_url="postgresql://psono:${psono_db_password}@127.0.0.1:5432/psono"
  (
    umask 077
    {
      printf '# Psono service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart psono\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# database password breaks the matching PostgreSQL role, a new SECRET_KEY\n'
      printf '# signs every session out, and new PRIVATE_KEY/DB_SECRET/EMAIL_SECRET_SALT\n'
      printf '# values cannot decrypt or look up existing stored data.\n'
      printf 'PSONO_HOME=%s\n' "$PSONO_HOME_DIR"
      printf 'PSONO_HOST=%s\n' "$PSONO_HOST"
      printf 'PSONO_PORT=%s\n' "$PSONO_PORT"
      printf 'PSONO_DATABASE_URL=%s\n' "$psono_database_url"
      printf 'PSONO_SECRET_KEY=%s\n' "$psono_secret_key"
      printf 'PSONO_ACTIVATION_LINK_SECRET=%s\n' "$psono_activation_secret"
      printf 'PSONO_DB_SECRET=%s\n' "$psono_db_secret"
      printf 'PSONO_EMAIL_SECRET_SALT=%s\n' "$psono_email_salt"
      printf 'PSONO_PRIVATE_KEY=%s\n' "$psono_private_key"
      printf 'PSONO_PUBLIC_KEY=%s\n' "$psono_public_key"
      printf '# The health endpoint otherwise queries an external NTP server; keep\n'
      printf '# the local /healthcheck/ probe independent of outbound NTP.\n'
      printf 'PSONO_HEALTHCHECK_TIME_SYNC_ENABLED=false\n'
    } >"$PSONO_ENV_FILE"
  )
  (
    umask 077
    {
      printf '# Psono operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can decrypt server data.\n'
      printf '# The same values live in %s (mode 0600).\n' "$PSONO_ENV_FILE"
      printf 'PSONO_DATABASE_URL=%s\n' "$psono_database_url"
      printf 'PSONO_SECRET_KEY=%s\n' "$psono_secret_key"
      printf 'PSONO_ACTIVATION_LINK_SECRET=%s\n' "$psono_activation_secret"
      printf 'PSONO_DB_SECRET=%s\n' "$psono_db_secret"
      printf 'PSONO_EMAIL_SECRET_SALT=%s\n' "$psono_email_salt"
      printf 'PSONO_PRIVATE_KEY=%s\n' "$psono_private_key"
      printf 'PSONO_PUBLIC_KEY=%s\n' "$psono_public_key"
    } >>"$PSONO_CREDS_FILE"
  )
  unset psono_db_password psono_secret_key psono_activation_secret psono_db_secret psono_email_salt psono_private_key psono_public_key psono_database_url
  msg_ok "Generated Psono secrets into ${PSONO_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PSONO_ENV_FILE"

if ! psono_seed_settings "$PSONO_SAMPLE_SETTINGS" "$PSONO_SETTINGS_FILE" "http://127.0.0.1:${PSONO_PORT}"; then
  msg_error "Could not seed ${PSONO_SETTINGS_FILE} from ${PSONO_SAMPLE_SETTINGS}; the service was not enabled."
  exit 1
fi
msg_ok "Psono settings ready at ${PSONO_SETTINGS_FILE} (mode 0600)"

if [[ ! -s "$PSONO_CREDS_FILE" ]]; then
  msg_error "Operator credentials file ${PSONO_CREDS_FILE} is empty; reinstall Psono."
  exit 1
fi
chmod 600 "$PSONO_CREDS_FILE"

msg_info "Running Psono database migrations (presetup + migrate)"
if ! psono_run_migrations /opt/psono/current/bin/psono; then
  msg_error "Psono migrations failed; the service was not enabled. Fix the database/env cause and re-run the installer (presetup and migrations are idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "Psono database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/psono.service
[Unit]
Description=Psono password manager API server (Django/Daphne ASGI)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${PSONO_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/psono
WorkingDirectory=/opt/psono
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q psono
systemctl restart psono
msg_ok "Created Service"

msg_info "Waiting for Psono health probe"
if ! psono_wait_for_health; then
  msg_error "Psono did not pass the /healthcheck/ probe within 180 seconds on $(psono_env_host):$(psono_env_port). Check: journalctl -u psono"
  exit 1
fi
msg_ok "Psono health probe passed"

case "$(psono_env_host)" in
  127.* | localhost)
    msg_info "Note: Psono binds loopback ($(psono_env_host):$(psono_env_port)) in plain HTTP. For LAN or public use set PSONO_HOST/PSONO_PORT in ${PSONO_ENV_FILE}, put a TLS reverse proxy on your public hostname in front of it (the packaged Daphne server has no TLS listener), and restart: systemctl restart psono."
    ;;
  *)
    msg_info "Warning: Psono binds $(psono_env_host):$(psono_env_port) in plain HTTP (the packaged Daphne server has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
    ;;
esac
msg_info "Note: ${APP} is the API server only (Apache-2.0). The web client (psono-client), admin client, browser extensions and mobile apps are separate upstream projects and are not bundled; PostgreSQL 16 runs in this container (database and user psono) and its generated password plus the Psono secrets live only in ${PSONO_ENV_FILE} and ${PSONO_CREDS_FILE} (both mode 0600, never printed). Edit HOST_URL, ALLOWED_DOMAINS, WEB_CLIENT_URL, EMAIL_* and other options in ${PSONO_SETTINGS_FILE} (${PSONO_ENV_FILE} overrides the Psono secrets and database URL). No user is seeded: after setting EMAIL_*/WEB_CLIENT_URL create the first account through registration, or bootstrap an active account with 'psono manage createuser <username> <password> <email>' (note the password on that command line is visible locally) and change it afterwards."
msg_info "Note: updates pin the exact tap version 7.5.16 in this script because the per-package psono-latest release ships a releases-shaped manifest that tap_pkg_update's 'latest' resolution cannot read; bump the pin in step with homebrew-tap pkg/packages.json. Until the standalone psono artifact is published, install and update fail closed. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback psono && systemctl restart psono"

motd_ssh
customize
cleanup_lxc
