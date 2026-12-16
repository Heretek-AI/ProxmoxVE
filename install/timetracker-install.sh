#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DRYTRIX/TimeTracker

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# TimeTracker settings. All values can be preset for unattended installs.
#   TIMETRACKER_VERSION  Tap package version (default: 5.24.0, the
#                        upstream tag pinned by homebrew-tap
#                        Formula/timetracker.rb; pkg/packages.json has no
#                        timetracker entry yet)
#   TIMETRACKER_HOST     Loopback bind host written to the env file
#                        (default: var_timetracker_host from the ct
#                        script, else 127.0.0.1, the tap formula service
#                        bind). The packaged launcher patches gunicorn to
#                        bind 127.0.0.1 only, so only 127.0.0.1 and
#                        localhost are accepted; front LAN/public access
#                        with a TLS reverse proxy.
#   TIMETRACKER_PORT     Listen port (default: var_timetracker_port from
#                        the ct script, else 18060, the tap registry
#                        port; upstream Docker default is 8080)
#   TAP_ARCH             Tap package arch (default: linux-x86_64, the
#                        only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE     Tap release base override (default: the
#                        per-package timetracker-latest rolling release)
# The tap package is upstream's app tree, precompiled translations and a
# keg venv python for python@3.13, launched by the upstream start-fixed
# script relayed through libexec/start.py (runs Alembic migrations, seeds
# the Settings/admin rows, then execs gunicorn). No standalone artifact
# is published yet: Formula/timetracker.rb is bottle-only and its caveats
# note the keg venv is bound to the Homebrew prefix and needs a relocate
# step, so install and update fail closed until homebrew-tap publishes
# the standalone timetracker package. Default database is SQLite under
# /opt/timetracker/var/timetracker (upstream's documented local-test
# path; suitable for a single-operator install); point DATABASE_URL at an
# external PostgreSQL in the env file before first start for production.
# SECRET_KEY (32+ characters) is generated once into the mode-0600 env
# file and preserved across reinstalls/updates; the launcher refuses to
# start without it and never prints it.
TIMETRACKER_VERSION="${TIMETRACKER_VERSION:-5.24.0}"
TIMETRACKER_HOST="${TIMETRACKER_HOST:-${var_timetracker_host:-127.0.0.1}}"
TIMETRACKER_PORT="${TIMETRACKER_PORT:-${var_timetracker_port:-18060}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
readonly TIMETRACKER_DEFAULT_PORT="18060"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services timetracker.env). It
# holds the generated SECRET_KEY, so it is mode 0600.
TIMETRACKER_ENV_DIR="/opt/timetracker"
TIMETRACKER_ENV_FILE="${TIMETRACKER_ENV_DIR}/timetracker.env"
TIMETRACKER_VAR_DIR="${TIMETRACKER_ENV_DIR}/var/timetracker"

# The packaged launcher patches upstream's gunicorn bind to loopback
# 127.0.0.1 only; accept only loopback host values so a preset cannot
# pretend the service listens on a LAN address.
timetracker_host_valid() {
  local host="$1"
  case "$host" in
  127.0.0.1 | localhost)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

timetracker_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  return 0
}

if ! timetracker_port_valid "$TIMETRACKER_PORT"; then
  msg_error "Invalid TIMETRACKER_PORT value: $TIMETRACKER_PORT (expected an all-digit port in 1-65535)"
  exit 1
fi
if ! timetracker_host_valid "$TIMETRACKER_HOST"; then
  msg_error "Invalid TIMETRACKER_HOST value: $TIMETRACKER_HOST (the packaged launcher binds loopback 127.0.0.1 only; use 127.0.0.1 or localhost and front LAN access with a TLS reverse proxy)"
  exit 1
fi
if [[ "$TIMETRACKER_VERSION" == "latest" || ! "$TIMETRACKER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$TIMETRACKER_VERSION" == *".."* ]]; then
  msg_error "Invalid TIMETRACKER_VERSION value: $TIMETRACKER_VERSION (expected an exact version such as 5.24.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
timetracker_env_value() {
  local key="$1"
  if [[ -s "$TIMETRACKER_ENV_FILE" ]]; then
    sed -n "s/^${key}=//p" "$TIMETRACKER_ENV_FILE" 2>/dev/null | tail -n 1
  fi
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values when unset or
# malformed.
timetracker_env_host() {
  local host=""
  host="$(timetracker_env_value TIMETRACKER_HOST)"
  if ! timetracker_host_valid "$host"; then
    host="$TIMETRACKER_HOST"
  fi
  printf '%s\n' "$host"
}

timetracker_env_port() {
  local port=""
  port="$(timetracker_env_value PORT)"
  if ! timetracker_port_valid "$port"; then
    port="$TIMETRACKER_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for the validated loopback bind: localhost resolves to
# 127.0.0.1 just like the launcher's literal loopback bind.
timetracker_probe_host() {
  local host="$1"
  case "$host" in
  localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream readiness route. The tap README
# documents GET /_ready on the launcher port as the readiness endpoint;
# it answers HTTP 200 once the app, migrations and seeded admin/settings
# are serving.
timetracker_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

timetracker_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(timetracker_probe_host "$(timetracker_env_host)")"
  port="$(timetracker_env_port)"
  probe_url="http://${probe_host}:${port}/_ready"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if timetracker_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the mode-0600 per-service env file with the generated SECRET_KEY
# (32+ characters; signs sessions/CSRF and, with the optional
# SETTINGS_ENCRYPTION_KEY, encrypts stored secrets). The launcher refuses
# to start without SECRET_KEY. The value is never printed.
timetracker_seed_env() {
  local secret_key="$1" env_dir
  env_dir="$(dirname "$TIMETRACKER_ENV_FILE")"
  mkdir -p "$env_dir"
  chmod 700 "$env_dir"
  (
    umask 077
    {
      printf '# TimeTracker service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart timetracker\n'
      printf '# SECRET_KEY is required (32+ characters) and was generated once at install\n'
      printf '# time; it is preserved across reinstall/update and never regenerated over\n'
      printf '# an existing env file (a new key signs every user out and cannot decrypt\n'
      printf '# stored secrets). Back it up with the state directory and database.\n'
      printf 'SECRET_KEY=%s\n' "$secret_key"
      printf 'PORT=%s\n' "$TIMETRACKER_PORT"
      printf 'TIMETRACKER_HOST=%s\n' "$TIMETRACKER_HOST"
      printf 'TIMETRACKER_VAR=%s\n' "$TIMETRACKER_VAR_DIR"
      printf '# Database: the launcher defaults to SQLite at\n'
      printf '#   TIMETRACKER_VAR/timetracker.db with uploads/backups under TIMETRACKER_VAR/uploads.\n'
      printf '# Upstream production uses PostgreSQL; set DATABASE_URL before first start for\n'
      printf '# production data. Switching DATABASE_URL later starts a fresh empty database.\n'
      printf '#DATABASE_URL=postgresql+psycopg2://timetracker:password@127.0.0.1:5432/timetracker\n'
      printf '# For a proxied HTTPS deployment set these in this file too (the launcher\n'
      printf '# defaults to plain-HTTP loopback values):\n'
      printf '#SESSION_COOKIE_SECURE=true\n'
      printf '#WTF_CSRF_SSL_STRICT=true\n'
      printf '#PREFERRED_URL_SCHEME=https\n'
      printf '# Optional: SETTINGS_ENCRYPTION_KEY, REDIS_URL with REDIS_ENABLED=true, SMTP,\n'
      printf '# OIDC/LDAP/SAML SSO, AI_ENABLED with a provider key, and METRICS_TOKEN.\n'
    } >"$TIMETRACKER_ENV_FILE"
  )
  chmod 600 "$TIMETRACKER_ENV_FILE"
}

timetracker_seed_env_if_missing() {
  if [[ -s "$TIMETRACKER_ENV_FILE" ]]; then
    return 0
  fi
  local secret_key
  secret_key="$(openssl rand -hex 32)"
  timetracker_seed_env "$secret_key"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libcairo2 \
  libgdk-pixbuf-2.0-0 \
  libpango-1.0-0 \
  libpangoft2-1.0-0 \
  libxmlsec1 \
  openssl \
  python3 \
  tesseract-ocr \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (timetracker-latest / timetracker-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the timetracker standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/timetracker-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing TimeTracker from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"5.24.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap Formula/timetracker.rb (v5.24.0); once a standalone
# package entry exists in pkg/packages.json, keep this pin aligned.
if ! tap_pkg_install timetracker "$TIMETRACKER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of timetracker failed (nothing was activated). The standalone timetracker package must be published first: no standalone timetracker package is published yet because homebrew-tap Formula/timetracker.rb is bottle-only and its caveats note the keg venv is bound to the Homebrew prefix and needs a relocate step. Once the standalone artifact is published (homebrew-tap workflow_dispatch 'Build Standalone Packages' with package=timetracker), retry; check TAP_RELEASE_BASE=${TAP_RELEASE_BASE}."
  exit 1
fi
if [[ ! -x /opt/timetracker/current/bin/timetracker ]]; then
  msg_error "Tap package activated but /opt/timetracker/current/bin/timetracker is missing or not executable."
  exit 1
fi
ln -sf /opt/timetracker/current/bin/timetracker /usr/local/bin/timetracker
msg_ok "Installed TimeTracker from the tap"

# The formula's launcher execs the keg venv python (libexec/venv/bin/python)
# on libexec/start.py. A standalone package that still points at a
# Homebrew prefix fails here instead of enabling a dead service.
timetracker_venv_python="/opt/timetracker/current/libexec/venv/bin/python"
if [[ ! -x "$timetracker_venv_python" ]]; then
  msg_error "TimeTracker standalone package has no executable venv python at ${timetracker_venv_python}; the tap keg is not relocated for standalone hosts yet. Refusing to enable a dead service."
  exit 1
fi
if ! timeout 15 "$timetracker_venv_python" -c 'import sys'; then
  msg_error "TimeTracker venv python cannot start on this host (unrelocated Homebrew prefix or missing host library); refusing to enable a dead service."
  exit 1
fi
unset timetracker_venv_python

msg_info "Creating TimeTracker state directory"
mkdir -p "$TIMETRACKER_VAR_DIR" "$TIMETRACKER_VAR_DIR/uploads" "$TIMETRACKER_VAR_DIR/uploads-logos"
chmod 700 "$TIMETRACKER_ENV_DIR" "$TIMETRACKER_VAR_DIR" "$TIMETRACKER_VAR_DIR/uploads" "$TIMETRACKER_VAR_DIR/uploads-logos"
msg_ok "Created state directory"

msg_info "Seeding TimeTracker service environment"
if [[ -s "$TIMETRACKER_ENV_FILE" ]]; then
  # Never regenerate SECRET_KEY over an existing env file: a new key
  # signs every user out and cannot decrypt secrets already stored in
  # the database. The state directory and any PostgreSQL database
  # persist across reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${TIMETRACKER_ENV_FILE} preserved; secrets not regenerated"
else
  timetracker_seed_env_if_missing
  msg_ok "Generated TimeTracker SECRET_KEY into ${TIMETRACKER_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$TIMETRACKER_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/timetracker.service
[Unit]
Description=TimeTracker self-hosted time tracking and invoicing web app
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${TIMETRACKER_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/timetracker
WorkingDirectory=${TIMETRACKER_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q timetracker
systemctl restart timetracker
msg_ok "Created Service"

msg_info "Waiting for TimeTracker readiness probe"
if ! timetracker_wait_for_health; then
  msg_error "TimeTracker did not pass the /_ready probe within 180 seconds on $(timetracker_env_host):$(timetracker_env_port). Check: journalctl -u timetracker"
  exit 1
fi
msg_ok "TimeTracker readiness probe passed"

msg_info "Note: TimeTracker seeds an admin account from ADMIN_USERNAMES (default admin, no password) on first start and runs Alembic migrations automatically on every start; complete the first-login setup promptly on the loopback bind. Keep SECRET_KEY in ${TIMETRACKER_ENV_FILE} (mode 0600) private and back it up with ${TIMETRACKER_VAR_DIR} and any external database; it is preserved across reinstall/update."
msg_info "Note: the service binds loopback 127.0.0.1:$(timetracker_env_port) in plain HTTP by default (the packaged launcher patches gunicorn to loopback and has no TLS listener). Front it with a TLS reverse proxy on your public hostname for LAN or public use, and set SESSION_COOKIE_SECURE=true, WTF_CSRF_SSL_STRICT=true and PREFERRED_URL_SCHEME=https in ${TIMETRACKER_ENV_FILE} for proxied HTTPS; do not expose the plain-HTTP bind raw to the internet."
msg_info "Note: the database defaults to SQLite at ${TIMETRACKER_VAR_DIR}/timetracker.db (upstream local-test path, suitable for a single operator). For production PostgreSQL, set DATABASE_URL in ${TIMETRACKER_ENV_FILE} before first start; switching later starts a fresh empty database. Peppol bridge, Ollama and Redis are not bundled (optional Redis is external); invoice PDFs use WeasyPrint (pango/cairo/gdk-pixbuf) and receipt OCR uses tesseract."

motd_ssh
customize
cleanup_lxc
