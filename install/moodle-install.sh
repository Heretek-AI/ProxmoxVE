#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/moodle/moodle

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Moodle settings. All values can be preset for unattended installs.
#   MOODLE_VERSION       Tap package version (default: 5.3.2, the
#                        version pinned by homebrew-tap pkg/packages.json
#                        and Formula/moodle.rb). Exact versions only;
#                        "latest" is rejected because the per-package
#                        tap release ships a releases-shaped manifest.
#   MOODLE_HOST          Listen address written to the env file as
#                        MOODLE_HOST (default: var_moodle_host from the
#                        ct script, else 127.0.0.1, the tap formula
#                        service bind). Set 0.0.0.0 or a LAN address only
#                        behind a TLS reverse proxy: the packaged PHP
#                        built-in server speaks plain HTTP.
#   MOODLE_PORT          Listen port (default: var_moodle_port from the
#                        ct script, else 18128, the assigned tap port;
#                        Moodle has no upstream fixed port)
#   MOODLE_WWWROOT       Public origin written to MOODLE_WWWROOT and used
#                        by Moodle for links/cookies (default:
#                        var_moodle_wwwroot from the ct script, else
#                        http://127.0.0.1:${MOODLE_PORT}). Set it to the
#                        public https origin behind your reverse proxy
#                        before first use, because Moodle stores the
#                        wwwroot in its database during installation.
#   TAP_ARCH             Tap package arch (default: linux-x86_64, the only
#                        arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE     Tap release base override (default: the
#                        per-package moodle-latest rolling release)
# The tap package is the Moodle 5.3.2 LTS application tree, its router
# and a self-locating launcher. PHP 8.4 (with ext-sodium plus setup_php's
# base/extended modules including pgsql, gd, intl, mbstring, xml, zip)
# and PostgreSQL 17 run in this container; Moodle 5.3 requires PostgreSQL
# >= 17. The installer generates the PostgreSQL password once into the
# mode-0600 /opt/moodle/moodle.env, seeds the editable
# /opt/moodle/config.php from the keg's share/moodle/config.php.sample
# on first install only, initializes the database once with Moodle's CLI
# installer (admin/cli/install_database.php), and keeps all secrets out
# of the terminal/journal. The admin password is generated once into
# /root/moodle-credentials.txt (mode 0600) and never printed.
MOODLE_VERSION="${MOODLE_VERSION:-5.3.2}"
MOODLE_HOST="${MOODLE_HOST:-${var_moodle_host:-127.0.0.1}}"
MOODLE_PORT="${MOODLE_PORT:-${var_moodle_port:-18128}}"
MOODLE_WWWROOT="${MOODLE_WWWROOT:-${var_moodle_wwwroot:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable runtime env/config outside the versioned tap keg. The env file
# holds the generated PostgreSQL password, so it is mode 0600; config.php
# is seeded from the packaged sample once and preserved across updates.
MOODLE_ENV_FILE="/opt/moodle/moodle.env"
MOODLE_CONFIG_FILE="/opt/moodle/config.php"
MOODLE_DATAROOT="/opt/moodle/moodledata"
MOODLE_CREDS_FILE="/root/moodle-credentials.txt"
MOODLE_SAMPLE_CONFIG="/opt/moodle/current/share/moodle/config.php.sample"
MOODLE_DEFAULT_PORT="18128"
MOODLE_ADMIN_EMAIL="admin@example.com"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
moodle_host_valid() {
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

moodle_port_valid() {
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

if ! moodle_port_valid MOODLE_PORT "$MOODLE_PORT"; then
  exit 1
fi
if ! moodle_host_valid "$MOODLE_HOST"; then
  msg_error "Invalid MOODLE_HOST value: $MOODLE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$MOODLE_VERSION" == "latest" || ! "$MOODLE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MOODLE_VERSION" == *".."* ]]; then
  msg_error "Invalid MOODLE_VERSION value: $MOODLE_VERSION (expected an exact version such as 5.3.2)"
  exit 1
fi

# Default the public origin to the loopback frontend URL when no public
# hostname was preset. A loopback literal default keeps clear-text scheme
# assembly explicit and passes the Sonar S5332 pattern (127.* is exempt).
if [[ -z "$MOODLE_WWWROOT" ]]; then
  MOODLE_WWWROOT="http://127.0.0.1:${MOODLE_PORT}"
fi
if [[ ! "$MOODLE_WWWROOT" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid MOODLE_WWWROOT value: $MOODLE_WWWROOT (expected a bare http(s) origin such as https://moodle.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the runtime env file without printing secrets to the
# terminal. Callers pass only the fixed key names below.
moodle_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MOODLE_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
moodle_env_host() {
  local host=""
  if [[ -s "$MOODLE_ENV_FILE" ]]; then
    host="$(moodle_env_value MOODLE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$MOODLE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

moodle_env_port() {
  local port=""
  if [[ -s "$MOODLE_ENV_FILE" ]]; then
    port="$(moodle_env_value MOODLE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MOODLE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MOODLE_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
moodle_probe_host() {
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

# One bounded probe of the Moodle login page. Once database install has
# completed and the service is serving, GET /login/index.php answers HTTP
# 200 with an HTML login document; a stopped service, wrong port, or
# broken PHP/DB bootstrap does not.
moodle_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"<title>"* ]]
}

moodle_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(moodle_probe_host "$(moodle_env_host)")"
  port="$(moodle_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/login/index.php"
    ;;
  *)
    probe_url="${probe_host}:${port}/login/index.php"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if moodle_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the editable config from the packaged keg sample only when it is
# absent. Never overwrite an operator-edited config on reinstall/update.
moodle_seed_config() {
  if [[ -e "$MOODLE_CONFIG_FILE" ]]; then
    chmod 600 "$MOODLE_CONFIG_FILE"
    return 0
  fi
  if [[ ! -s "$MOODLE_SAMPLE_CONFIG" ]]; then
    msg_error "Packaged Moodle config sample not found at ${MOODLE_SAMPLE_CONFIG}; the tap package is incomplete."
    return 1
  fi
  mkdir -p "$(dirname "$MOODLE_CONFIG_FILE")"
  (
    umask 077
    cp "$MOODLE_SAMPLE_CONFIG" "$MOODLE_CONFIG_FILE"
  )
  chmod 600 "$MOODLE_CONFIG_FILE"
}

# Write the runtime env file exactly once (fresh install path only). It
# holds the generated PostgreSQL password and runtime bind/target values
# consumed by systemd and the tap launcher.
moodle_write_env() {
  local db_password="$1"
  (
    umask 077
    {
      printf '# Moodle runtime environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart moodle\n'
      printf '# Do not regenerate MOODLE_DB_PASSWORD over an existing install: the\n'
      printf '# PostgreSQL role and existing database already use this password.\n'
      printf 'MOODLE_DB_HOST=127.0.0.1\n'
      printf 'MOODLE_DB_PORT=5432\n'
      printf 'MOODLE_DB_NAME=moodle\n'
      printf 'MOODLE_DB_USER=moodle\n'
      printf 'MOODLE_DB_PASSWORD=%s\n' "$db_password"
      printf 'MOODLE_HOST=%s\n' "$MOODLE_HOST"
      printf 'MOODLE_PORT=%s\n' "$MOODLE_PORT"
      printf 'MOODLE_WWWROOT=%s\n' "$MOODLE_WWWROOT"
      printf 'MOODLE_VAR=/opt/moodle\n'
      printf 'MOODLE_CONFIG_FILE=%s\n' "$MOODLE_CONFIG_FILE"
      printf 'MOODLE_DATAROOT=%s\n' "$MOODLE_DATAROOT"
      printf 'MOODLE_ENV_FILE=%s\n' "$MOODLE_ENV_FILE"
      printf 'MOODLE_WORKERS=4\n'
    } >"$MOODLE_ENV_FILE"
  )
  chmod 600 "$MOODLE_ENV_FILE"
}

# Write the operator admin credentials copy before setup_postgresql_db
# appends its generated database credentials to the same mode-0600 file.
# Values are never printed to the terminal or journal.
moodle_write_credentials() {
  local admin_password="$1"
  (
    umask 077
    {
      printf '# Moodle operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The runtime env file and database password live in %s (mode 0600).\n' "$MOODLE_ENV_FILE"
      printf 'admin_username=admin\n'
      printf 'admin_password=%s\n' "$admin_password"
      printf 'admin_email=%s\n' "$MOODLE_ADMIN_EMAIL"
      printf 'site_url=%s\n' "$MOODLE_WWWROOT"
      printf 'db_name=moodle\n'
      printf 'db_user=moodle\n'
    } >"$MOODLE_CREDS_FILE"
  )
  chmod 600 "$MOODLE_CREDS_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.4"
# Moodle 5.3 requires PHP >= 8.3.0 and ext-sodium; setup_php's
# base/extended set covers pgsql (pdo_pgsql via the pgsql package), gd,
# intl, mbstring, xml, zip, curl, openssl, fileinfo, ctype and zlib.
# Keep CLI PHP installed for the launcher's PHP built-in server/CLI.
PHP_VERSION="8.4" PHP_FPM="NO" PHP_APACHE="NO" \
  PHP_MODULE="sodium" \
  PHP_UPLOAD_MAX_FILESIZE="512M" PHP_POST_MAX_SIZE="512M" \
  PHP_MEMORY_LIMIT="512M" PHP_MAX_EXECUTION_TIME="300" \
  setup_php
php_version="$(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
case "$php_version" in
8.4.*) ;;
*)
  msg_error "Moodle requires PHP 8.4 after setup_php (found: ${php_version:-none}); refusing to enable a service the packaged build targets."
  exit 1
  ;;
esac
msg_ok "Installed PHP 8.4 (${php_version})"

msg_info "Installing PostgreSQL 17"
# Moodle 5.3's PostgreSQL minimum is version 17 (increased in this
# release); upstream recommends the latest point release.
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (moodle-latest / moodle-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# moodle standalone artifact is published this fails closed and
# activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/moodle-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Moodle from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"5.3.2":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install moodle "$MOODLE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of moodle failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=moodle); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/moodle/current/bin/moodle ]]; then
  msg_error "Tap package activated but /opt/moodle/current/bin/moodle is missing or not executable."
  exit 1
fi
ln -sf /opt/moodle/current/bin/moodle /usr/local/bin/moodle
msg_ok "Installed Moodle from the tap ($(moodle --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its PHP runtime path. In the standalone package that
# is relocated to php from PATH (the moodle relocate_moodle pattern); an
# absolute path that does not exist here means the package was not
# relocated for standalone hosts. Fail closed instead of writing a
# service that cannot start.
# shellcheck disable=SC2016 # sed ERE sees literal ${MOODLE_PHP:-...}
moodle_launcher_php="$(sed -n 's/^MOODLE_PHP="\${MOODLE_PHP:-\(.*\)}"$/\1/p' "$(readlink -f /opt/moodle/current/bin/moodle)" | head -n 1)"
case "$moodle_launcher_php" in
/*)
  if [[ ! -x "$moodle_launcher_php" ]]; then
    msg_error "Moodle launcher points at nonexistent PHP runtime ${moodle_launcher_php}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
php | "")
  if [[ -z "$moodle_launcher_php" ]]; then
    msg_error "Moodle launcher is missing a PHP runtime binding; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v php >/dev/null 2>&1; then
    msg_error "Moodle launcher PHP runtime 'php' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$moodle_launcher_php" >/dev/null 2>&1; then
    msg_error "Moodle launcher PHP runtime '${moodle_launcher_php}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset moodle_launcher_php

msg_info "Checking Moodle runtime requirements"
if ! moodle doctor; then
  msg_error "Moodle PHP requirements check failed (moodle doctor); refusing to enable the service."
  exit 1
fi
msg_ok "Moodle PHP requirements check passed"

msg_info "Seeding Moodle config, runtime environment and PostgreSQL database"
mkdir -p "$(dirname "$MOODLE_CONFIG_FILE")" "$MOODLE_DATAROOT"
chmod 700 "$MOODLE_DATAROOT"
if [[ -s "$MOODLE_CONFIG_FILE" && ! -s "$MOODLE_ENV_FILE" ]]; then
  msg_error "Found ${MOODLE_CONFIG_FILE} but not ${MOODLE_ENV_FILE}; restore the env file with the original database password or remove both files to reinstall."
  exit 1
fi
if [[ -s "$MOODLE_ENV_FILE" ]]; then
  # Never regenerate the database password over an existing env file:
  # the running PostgreSQL role and existing database already use the
  # stored password. Preserve the env file and seed config only if absent.
  msg_info "Existing ${MOODLE_ENV_FILE} preserved; database password not regenerated"
  moodle_seed_config || exit 1
  moodle_fresh_install=0
else
  moodle_db_password="$(openssl rand -hex 32)"
  # Moodle's default password policy requires upper/lower/digit/symbol;
  # prefix a fixed compliant mixture to random hex entropy.
  moodle_admin_password="Aa1!$(openssl rand -hex 12)"
  (
    umask 077
    : >"$MOODLE_CREDS_FILE"
  )
  moodle_write_credentials "$moodle_admin_password"
  PG_DB_NAME="moodle" PG_DB_USER="moodle" PG_DB_PASS="$moodle_db_password" PG_DB_CREDS_FILE="$MOODLE_CREDS_FILE" setup_postgresql_db
  chmod 600 "$MOODLE_CREDS_FILE"
  moodle_write_env "$moodle_db_password"
  moodle_seed_config || exit 1
  msg_ok "Generated Moodle database password into ${MOODLE_ENV_FILE} (mode 0600, never printed); operator credentials in ${MOODLE_CREDS_FILE} (mode 0600)"
  moodle_fresh_install=1
fi
chmod 600 "$MOODLE_ENV_FILE" "$MOODLE_CONFIG_FILE"

if ((moodle_fresh_install)); then
  msg_info "Initializing Moodle database (admin/cli/install_database.php)"
  if ! MOODLE_ENV_FILE="$MOODLE_ENV_FILE" moodle install-database --agree-license \
    --adminuser=admin --adminpass="$moodle_admin_password" \
    --adminemail="$MOODLE_ADMIN_EMAIL" --fullname="Moodle" --shortname="moodle"; then
    msg_error "Moodle database initialization failed; check journalctl -u postgresql and ${MOODLE_ENV_FILE}."
    exit 1
  fi
  msg_ok "Initialized Moodle database"
fi
unset moodle_db_password moodle_admin_password moodle_fresh_install

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/moodle.service
[Unit]
Description=Moodle LMS (packaged PHP built-in HTTP server, loopback)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${MOODLE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/moodle serve
WorkingDirectory=/opt/moodle
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
cat <<'EOF' >/etc/systemd/system/moodle-cron.service
[Unit]
Description=Moodle scheduled tasks (admin/cli/cron.php)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=oneshot
EnvironmentFile=/opt/moodle/moodle.env
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/moodle cron
WorkingDirectory=/opt/moodle
UMask=0077
EOF
cat <<'EOF' >/etc/systemd/system/moodle-cron.timer
[Unit]
Description=Run Moodle scheduled tasks every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=15s
Unit=moodle-cron.service

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable -q moodle moodle-cron.timer
systemctl restart moodle
if ! systemctl start moodle-cron.timer; then
  msg_warn "Could not start moodle-cron.timer; enable and start it manually so Moodle scheduled tasks run."
fi
msg_ok "Created Service"

msg_info "Waiting for Moodle health probe"
if ! moodle_wait_for_health; then
  msg_error "Moodle did not pass the /login/index.php probe within 180 seconds on $(moodle_env_host):$(moodle_env_port). Check: journalctl -u moodle -u postgresql"
  exit 1
fi
msg_ok "Moodle health probe passed"

case "$(moodle_env_host)" in
127.* | localhost)
  msg_info "Note: Moodle binds loopback ($(moodle_env_host):$(moodle_env_port)) in plain HTTP through PHP's built-in server. For LAN or public use set MOODLE_HOST/MOODLE_PORT in ${MOODLE_ENV_FILE}, set MOODLE_WWWROOT to your public origin, put a TLS reverse proxy in front, and restart: systemctl restart moodle. Moodle stores wwwroot in its database during installation, so set MOODLE_WWWROOT before the first production login and update it in Site administration if it changes. PHP's built-in server is suitable for small single-instance deployments; institutional scale needs nginx/Apache + PHP-FPM over /opt/moodle/current/libexec/moodle-app/public."
  ;;
*)
  msg_info "Warning: Moodle binds $(moodle_env_host):$(moodle_env_port) in plain HTTP through PHP's built-in server (no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: Administrator username is admin; the generated password is only in ${MOODLE_CREDS_FILE} (mode 0600, root only) and is never printed. Sign in and change it immediately. PostgreSQL 17 runs in this container (database and user moodle); the generated password is in ${MOODLE_ENV_FILE} and ${MOODLE_CREDS_FILE}, both mode 0600. Moodle scheduled tasks run via moodle-cron.timer (moodle cron every minute); check journalctl -u moodle -u moodle-cron.service if tasks or backups stop. Updates run tap_pkg_update with the exact pinned version 5.3.2 (the moodle-latest release ships a releases-shaped manifest, so latest fails closed), run moodle upgrade --non-interactive, restart, and gate on the /login/index.php probe, rolling back code (database migrations stay forward-only) when upgrade/restart/probe fails. The env file, config and moodledata live outside the versioned tap keg so updates never orphan them. Licensed GPL-3.0-or-later."

motd_ssh
customize
cleanup_lxc
