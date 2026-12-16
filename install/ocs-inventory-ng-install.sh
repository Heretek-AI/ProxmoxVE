#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ocsinventory-ng.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OCS Inventory NG 3.x server settings. All values can be preset for
# unattended installs.
#   OCS_INVENTORY_NG_VERSION       Tap package version (default: 3.1.0,
#                                  the version pinned by homebrew-tap
#                                  pkg/packages.json and its formula). Must
#                                  be an exact version; "latest" is refused
#                                  because the per-package release manifest
#                                  is releases-shaped (see tap-pkg note).
#   OCS_INVENTORY_NG_HOST          Listen address written to the env file
#                                  as OCS_INVENTORY_NG_HOST (default:
#                                  var_ocs_inventory_ng_host from the ct
#                                  script, else 127.0.0.1, the tap formula
#                                  service bind. Set 0.0.0.0 or a LAN
#                                  address only behind a TLS reverse proxy:
#                                  the packaged nginx/gunicorn stack speaks
#                                  plain HTTP.)
#   OCS_INVENTORY_NG_PORT          Listen port (default: var_ocs_inventory_ng_port
#                                  from the ct script, else 18120, the tap
#                                  registry port; upstream compose defaults
#                                  are frontend :8080 and backend :80/:443)
#   OCS_INVENTORY_NG_PUBLIC_URL    Public origin written as
#                                  FRONTEND_REDIRECT (default:
#                                  http://127.0.0.1:<port>; used for SSO
#                                  redirects and logout only, no trailing
#                                  slash)
#   TAP_ARCH                       Tap package arch (default: linux-x86_64,
#                                  the only arch the standalone pipeline
#                                  publishes for this package)
#   TAP_RELEASE_BASE               Tap release base override (default: the
#                                  per-package ocs-inventory-ng-latest
#                                  rolling release)
# The tap package stages the Django REST backend (gunicorn on a private
# unix socket) and the prebuilt Vue console (nginx on the single loopback
# port). PostgreSQL 15 is provisioned in this container via the core
# setup_postgresql/setup_postgresql_db helpers (database ocsdb, user
# ocsuser), mirroring upstream's compose postgres:15.15. The installer
# generates the database password, Django SECRET_KEY, Fernet
# FIELD_ENCRYPTION_KEY and admin password once into the mode-0600 env file
# and never regenerates them over an existing env file; FIELD_ENCRYPTION_KEY
# encrypts stored LDAP/OIDC secrets and must be backed up. The launcher
# loads the env file without shell-sourcing it. Django migrations are
# applied once via the launcher before the service is enabled (the
# migration creates a default admin/admin superuser, which the installer
# immediately replaces with the generated password), and a bounded
# GET /api-check/ probe gates install and update.
OCS_INVENTORY_NG_VERSION="${OCS_INVENTORY_NG_VERSION:-3.1.0}"
OCS_INVENTORY_NG_HOST="${OCS_INVENTORY_NG_HOST:-${var_ocs_inventory_ng_host:-127.0.0.1}}"
OCS_INVENTORY_NG_PORT="${OCS_INVENTORY_NG_PORT:-${var_ocs_inventory_ng_port:-18120}}"
OCS_INVENTORY_NG_PUBLIC_URL="${OCS_INVENTORY_NG_PUBLIC_URL:-}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's etc/ocs-inventory-ng env file). It
# holds the database password, Django secret and Fernet encryption key,
# so it is mode 0600.
OCS_INVENTORY_NG_ENV_FILE="/opt/ocs-inventory-ng/ocs-inventory-ng.env"
OCS_INVENTORY_NG_CREDS_FILE="/root/ocs-inventory-ng-credentials.txt"
OCS_INVENTORY_NG_VAR_DIR="/opt/ocs-inventory-ng/var"
OCS_INVENTORY_NG_SERVICE="ocs-inventory-ng"

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals other than ::1) never reaches the env file.
ocs_inventory_ng_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | ::1 | localhost)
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

ocs_inventory_ng_port_valid() {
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

if ! ocs_inventory_ng_port_valid OCS_INVENTORY_NG_PORT "$OCS_INVENTORY_NG_PORT"; then
  exit 1
fi
if ! ocs_inventory_ng_host_valid "$OCS_INVENTORY_NG_HOST"; then
  msg_error "Invalid OCS_INVENTORY_NG_HOST value: $OCS_INVENTORY_NG_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, localhost, or ::1)"
  exit 1
fi
if [[ "$OCS_INVENTORY_NG_VERSION" == "latest" || ! "$OCS_INVENTORY_NG_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$OCS_INVENTORY_NG_VERSION" == *".."* ]]; then
  msg_error "Invalid OCS_INVENTORY_NG_VERSION value: $OCS_INVENTORY_NG_VERSION (expected an exact version such as 3.1.0)"
  exit 1
fi

# Default the public origin to the loopback origin when no public hostname
# was preset. A bare IP keeps this default free of any clear-text scheme in
# variable position; FRONTEND_REDIRECT needs the full origin, so attach the
# scheme exactly once here.
if [[ -z "$OCS_INVENTORY_NG_PUBLIC_URL" ]]; then
  OCS_INVENTORY_NG_PUBLIC_URL="http://127.0.0.1:${OCS_INVENTORY_NG_PORT}"
fi
if [[ ! "$OCS_INVENTORY_NG_PUBLIC_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid OCS_INVENTORY_NG_PUBLIC_URL value: $OCS_INVENTORY_NG_PUBLIC_URL (expected a bare http(s) origin such as https://inventory.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only fixed key names; values are never echoed.
ocs_inventory_ng_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OCS_INVENTORY_NG_ENV_FILE" 2>/dev/null | tail -n 1
}

ocs_inventory_ng_env_host() {
  local host=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    host="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$OCS_INVENTORY_NG_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

ocs_inventory_ng_env_port() {
  local port=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    port="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OCS_INVENTORY_NG_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$OCS_INVENTORY_NG_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
ocs_inventory_ng_probe_host() {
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

# One bounded probe of the upstream health route. In OCS Inventory 3.1.0
# GET /api-check/ answers HTTP 200 with JSON {"message":"API is online!"}
# without authentication; the probe checks both status and body.
ocs_inventory_ng_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"API is online!"* ]]
}

ocs_inventory_ng_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(ocs_inventory_ng_probe_host "$(ocs_inventory_ng_env_host)")"
  port="$(ocs_inventory_ng_env_port)"
  probe_url="http://${probe_host}:${port}/api-check/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if ocs_inventory_ng_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run the keg-local Django migrations through the relocated launcher. The
# launcher loads the mode-0600 env file itself (DB_* credentials) and
# never prints them; the var/env overrides pin the stable /opt paths
# outside the versioned tap keg.
ocs_inventory_ng_run_migrate() {
  if [[ ! -x /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng ]]; then
    msg_error "OCS Inventory NG launcher not found under /opt/ocs-inventory-ng/current; the tap package was not activated."
    return 1
  fi
  if [[ ! -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    msg_error "OCS Inventory NG env file ${OCS_INVENTORY_NG_ENV_FILE} not found; reinstall the container."
    return 1
  fi
  OCS_INVENTORY_NG_VAR="$OCS_INVENTORY_NG_VAR_DIR" \
    OCS_INVENTORY_NG_ENV_FILE="$OCS_INVENTORY_NG_ENV_FILE" \
    /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng migrate
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (migrate, restart, or probe failure).
ocs_inventory_ng_rollback_and_probe() {
  if tap_pkg_rollback ocs-inventory-ng; then
    ln -sf /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng /usr/local/bin/ocs-inventory-ng
    systemctl restart "$OCS_INVENTORY_NG_SERVICE" || true
    if ocs_inventory_ng_wait_for_health; then
      msg_error "Rolled back to the previous OCS Inventory NG version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api-check/ probe; check journalctl -u ocs-inventory-ng"
    fi
  else
    msg_error "Rollback failed; check journalctl -u ocs-inventory-ng"
  fi
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  fping \
  jq \
  libldap2 \
  libsasl2-2 \
  nginx \
  nmap \
  openssl \
  python3 \
  python3.13 \
  zstd
msg_ok "Installed Dependencies"
# The distro nginx unit must not hold port 80; the OCS Inventory launcher
# starts its own nginx instance with a generated config on the tap port.
systemctl disable -q --now nginx 2>/dev/null || true

if ! command -v python3.13 >/dev/null 2>&1; then
  msg_error "CPython 3.13 (python3.13) was not provisioned; refusing to enable a service whose cp313 extension modules cannot load."
  exit 1
fi
msg_ok "Verified CPython 3.13 ($(python3.13 --version 2>&1))"

msg_info "Installing PostgreSQL 15"
PG_VERSION="15" setup_postgresql
msg_ok "Installed PostgreSQL 15"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (ocs-inventory-ng-latest / ocs-inventory-ng-<version>, never
# the repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset
# value. Until the ocs-inventory-ng standalone artifact is published this
# fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/ocs-inventory-ng-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing OCS Inventory NG from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest" resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"3.1.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install ocs-inventory-ng "$OCS_INVENTORY_NG_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of ocs-inventory-ng failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=ocs-inventory-ng); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng ]]; then
  msg_error "Tap package activated but /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng is missing or not executable."
  exit 1
fi
ln -sf /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng /usr/local/bin/ocs-inventory-ng
msg_ok "Installed OCS Inventory NG from the tap ($(ocs-inventory-ng --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating OCS Inventory NG state directory"
mkdir -p "$OCS_INVENTORY_NG_VAR_DIR"
chmod 700 "$OCS_INVENTORY_NG_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding OCS Inventory NG configuration and PostgreSQL database"
ocs_inventory_ng_fresh_env=0
if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role, a new SECRET_KEY invalidates
  # signed sessions/tokens, and a new FIELD_ENCRYPTION_KEY cannot decrypt
  # LDAP/OIDC secrets already stored in the database. PostgreSQL and its role
  # persist across reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${OCS_INVENTORY_NG_ENV_FILE} preserved; secrets not regenerated"
else
  ocs_inventory_ng_fresh_env=1
  ocs_db_password="$(openssl rand -hex 32)"
  ocs_secret_key="$(openssl rand -hex 32)"
  ocs_field_encryption_key="$(python3 -c 'import base64, os; print(base64.urlsafe_b64encode(os.urandom(32)).decode())')"
  ocs_admin_password="$(openssl rand -hex 24)"
  # Pre-create the credentials file mode 0600 so the helper's append never
  # lands in a world-readable file, then enforce the mode again after the
  # helper has written the generated password into it.
  (
    umask 077
    : >"$OCS_INVENTORY_NG_CREDS_FILE"
  )
  PG_DB_NAME="ocsdb" PG_DB_USER="ocsuser" PG_DB_PASS="$ocs_db_password" PG_DB_CREDS_FILE="$OCS_INVENTORY_NG_CREDS_FILE" setup_postgresql_db
  chmod 600 "$OCS_INVENTORY_NG_CREDS_FILE"
  (
    umask 077
    {
      printf '# OCS Inventory NG service environment (loaded by the launcher, mode 0600).\n'
      printf '# Apply edits with: systemctl restart ocs-inventory-ng\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# DB_PASSWORD breaks the matching PostgreSQL role, and a new\n'
      printf '# FIELD_ENCRYPTION_KEY cannot decrypt LDAP/OIDC secrets stored encrypted\n'
      printf '# in the database. Back up this file with the PostgreSQL data.\n'
      printf 'DEBUG=False\n'
      printf 'TOKEN_TTL=10\n'
      printf 'TOKEN_AUTO_REFRESH=True\n'
      printf 'FRONTEND_REDIRECT=%s\n' "$OCS_INVENTORY_NG_PUBLIC_URL"
      printf 'DB_ENGINE=django.db.backends.postgresql\n'
      printf 'DB_NAME=ocsdb\n'
      printf 'DB_USER=ocsuser\n'
      printf 'DB_PASSWORD=%s\n' "$ocs_db_password"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'SECRET_KEY=%s\n' "$ocs_secret_key"
      printf 'FIELD_ENCRYPTION_KEY=%s\n' "$ocs_field_encryption_key"
      printf 'OCS_INVENTORY_NG_HOST=%s\n' "$OCS_INVENTORY_NG_HOST"
      printf 'OCS_INVENTORY_NG_PORT=%s\n' "$OCS_INVENTORY_NG_PORT"
      printf 'OCS_ADMIN_PASSWORD=%s\n' "$ocs_admin_password"
    } >"$OCS_INVENTORY_NG_ENV_FILE"
  )
  unset ocs_db_password ocs_secret_key ocs_field_encryption_key ocs_admin_password
  msg_ok "Generated OCS Inventory NG secrets into ${OCS_INVENTORY_NG_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OCS_INVENTORY_NG_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Values are read back from the env file and written
# without ever being printed to the terminal or journal.
if [[ ! -s "$OCS_INVENTORY_NG_CREDS_FILE" ]] || ! grep -q '^DB_PASSWORD=' "$OCS_INVENTORY_NG_CREDS_FILE" 2>/dev/null; then
  ocs_ops_db_password="$(ocs_inventory_ng_env_value DB_PASSWORD)"
  ocs_ops_secret_key="$(ocs_inventory_ng_env_value SECRET_KEY)"
  ocs_ops_field_key="$(ocs_inventory_ng_env_value FIELD_ENCRYPTION_KEY)"
  ocs_ops_admin_password="$(ocs_inventory_ng_env_value OCS_ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# OCS Inventory NG operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$OCS_INVENTORY_NG_ENV_FILE"
      printf 'DB_NAME=ocsdb\n'
      printf 'DB_USER=ocsuser\n'
      printf 'DB_PASSWORD=%s\n' "$ocs_ops_db_password"
      printf 'SECRET_KEY=%s\n' "$ocs_ops_secret_key"
      printf 'FIELD_ENCRYPTION_KEY=%s\n' "$ocs_ops_field_key"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$ocs_ops_admin_password"
      printf '# Never rotate FIELD_ENCRYPTION_KEY without rotating stored secrets first.\n'
    } >>"$OCS_INVENTORY_NG_CREDS_FILE"
  )
  unset ocs_ops_db_password ocs_ops_secret_key ocs_ops_field_key ocs_ops_admin_password
  msg_ok "Wrote operator credentials to ${OCS_INVENTORY_NG_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OCS_INVENTORY_NG_CREDS_FILE"

msg_info "Running OCS Inventory NG database migrations"
if ! ocs_inventory_ng_run_migrate; then
  msg_error "Django migrations failed; the service was not enabled. Fix the database/env cause and re-run the installer (migrations are idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "OCS Inventory NG database migrations applied"

# Upstream's initial user migration creates admin/admin; replace that
# default password with the generated one from the env file (read by the
# launcher from OCS_ADMIN_PASSWORD, never passed on the command line).
msg_info "Replacing the default admin admin password"
if ! OCS_INVENTORY_NG_VAR="$OCS_INVENTORY_NG_VAR_DIR" \
  OCS_INVENTORY_NG_ENV_FILE="$OCS_INVENTORY_NG_ENV_FILE" \
  /opt/ocs-inventory-ng/current/bin/ocs-inventory-ng manage shell -c \
  'import os; from django.contrib.auth.models import User; u = User.objects.get(username="admin"); u.set_password(os.environ["OCS_ADMIN_PASSWORD"]); u.email = "admin@localhost"; u.save(); print("admin password updated")'; then
  msg_error "Could not replace the default admin password; refusing to leave admin/admin active. Check the Django error above, then re-run the installer."
  exit 1
fi
msg_ok "Default admin password replaced (recorded in ${OCS_INVENTORY_NG_CREDS_FILE})"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/ocs-inventory-ng.service
[Unit]
Description=OCS Inventory NG asset inventory server (Django API + Vue console)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
Environment=OCS_INVENTORY_NG_VAR=${OCS_INVENTORY_NG_VAR_DIR}
Environment=OCS_INVENTORY_NG_ENV_FILE=${OCS_INVENTORY_NG_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/ocs-inventory-ng
WorkingDirectory=/opt/ocs-inventory-ng
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/ocs-inventory-ng-automation.service
[Unit]
Description=OCS Inventory NG automation tasks (IpDiscover, compliance, deployments)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=oneshot
Environment=OCS_INVENTORY_NG_VAR=${OCS_INVENTORY_NG_VAR_DIR}
Environment=OCS_INVENTORY_NG_ENV_FILE=${OCS_INVENTORY_NG_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/ocs-inventory-ng automation
WorkingDirectory=/opt/ocs-inventory-ng
UMask=0077
TimeoutStartSec=0
EOF
cat <<EOF >/etc/systemd/system/ocs-inventory-ng-automation.timer
[Unit]
Description=Run OCS Inventory NG automation tasks every minute
Documentation=https://github.com/OCSInventory-NG/OCSInventory-Server-Backend-Rework

[Timer]
Unit=ocs-inventory-ng-automation.service
OnCalendar=minutely
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable -q ocs-inventory-ng ocs-inventory-ng-automation.timer
systemctl restart ocs-inventory-ng
systemctl restart ocs-inventory-ng-automation.timer
msg_ok "Created Service"

msg_info "Waiting for OCS Inventory NG health probe"
if ! ocs_inventory_ng_wait_for_health; then
  msg_error "OCS Inventory NG did not pass the /api-check/ probe within 180 seconds on $(ocs_inventory_ng_env_host):$(ocs_inventory_ng_env_port). Check: journalctl -u ocs-inventory-ng"
  exit 1
fi
msg_ok "OCS Inventory NG health probe passed"

case "$(ocs_inventory_ng_env_host)" in
127.* | ::1 | localhost)
  msg_info "Note: OCS Inventory NG binds loopback ($(ocs_inventory_ng_env_host):$(ocs_inventory_ng_env_port)) in plain HTTP. For LAN or public use set OCS_INVENTORY_NG_HOST/OCS_INVENTORY_NG_PORT in ${OCS_INVENTORY_NG_ENV_FILE}, put a TLS reverse proxy in front (the packaged nginx/gunicorn stack has no TLS listener configured), and restart: systemctl restart ocs-inventory-ng."
  ;;
*)
  msg_info "Warning: OCS Inventory NG binds $(ocs_inventory_ng_env_host):$(ocs_inventory_ng_env_port) in plain HTTP (no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$OCS_INVENTORY_NG_PUBLIC_URL" == "http://127.0.0.1:${OCS_INVENTORY_NG_PORT}" ]]; then
  msg_info "Note: FRONTEND_REDIRECT is the loopback default ${OCS_INVENTORY_NG_PUBLIC_URL}. For real inventory agents or SSO behind a public hostname, set OCS_INVENTORY_NG_PUBLIC_URL (var OCS_INVENTORY_NG_PUBLIC_URL) to your public origin before creating the container or edit it in ${OCS_INVENTORY_NG_ENV_FILE} and restart."
fi
if [[ "$ocs_inventory_ng_fresh_env" -eq 1 ]]; then
  msg_info "Note: admin login uses username admin with the generated password recorded in ${OCS_INVENTORY_NG_CREDS_FILE} (mode 0600, root only; never printed). PostgreSQL 15 runs in this container (database ocsdb, user ocsuser); back up the env file and database together."
else
  msg_info "Note: existing ${OCS_INVENTORY_NG_ENV_FILE} preserved; the admin password was re-asserted from OCS_ADMIN_PASSWORD in that file. PostgreSQL 15 runs in this container (database ocsdb, user ocsuser)."
fi
msg_info "Note: automation jobs run from the enabled ocs-inventory-ng-automation.timer every minute (manage.py automation). IpDiscover needs nmap or fping (installed). Media/logs/extensions live under ${OCS_INVENTORY_NG_VAR_DIR}, outside the versioned tap keg."

motd_ssh
customize
cleanup_lxc
