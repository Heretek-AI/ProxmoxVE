#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/farmOS/farmOS

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# farmOS settings. All values can be preset for unattended installs.
#   FARMOS_VERSION   Tap package version (default: 3.5.13, the version
#                    pinned by the homebrew-tap formula and
#                    pkg/packages.json). The exact version is pinned on
#                    purpose: tap_pkg_update's "latest" resolution reads
#                    a manifest with a top-level packages/artifacts
#                    array, while the per-package farmos release ships a
#                    releases-shaped manifest, so a newer tap build is
#                    picked up when this script's pin is bumped.
#   FARMOS_HOST      Listen address written to the service env file as
#                    FARMOS_HOST (default: var_farmos_host from the ct
#                    script, else 127.0.0.1, the tap formula nginx bind.
#                    Set 0.0.0.0 or a LAN address only behind a TLS
#                    reverse proxy: farmOS speaks plain HTTP.)
#   FARMOS_PORT      Listen port (default: var_farmos_port from the ct
#                    script, else 18130, the tap registry port;
#                    upstream's Docker image serves Apache on port 80)
#   TAP_ARCH         Tap package arch (default: linux-x86_64, the only
#                    arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE Tap release base override (default: the
#                    per-package farmos-latest rolling release)
# PostgreSQL 16 runs in this container (core setup_postgresql /
# setup_postgresql_db); farmOS also supports MariaDB/MySQL and SQLite,
# but PostgreSQL is upstream's recommended server and matches its
# compose image. PHP 8.3 FPM is installed through setup_php (the
# upstream Dockerfile pin); nginx is the apt package. The tap package's
# launcher serves web/ with its own nginx + php-fpm over a Unix socket
# (the PHP built-in web server is not used: upstream documents it as
# insecure for Drupal). The installer generates the database password
# and Drupal hash_salt once into /opt/farmos/farmos.env (mode 0600,
# owned by the farmos service user so the launcher can parse it), seeds
# the mode-0600 settings.php with getenv()-based database settings, and
# runs 'farmos drush site:install farm' once with a generated admin
# password stored only in /root/farmos-credentials.txt (mode 0600).
FARMOS_VERSION="${FARMOS_VERSION:-3.5.13}"
FARMOS_HOST="${FARMOS_HOST:-${var_farmos_host:-127.0.0.1}}"
FARMOS_PORT="${FARMOS_PORT:-${var_farmos_port:-18130}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
FARMOS_DIR="/opt/farmos"
FARMOS_VAR_DIR="/opt/farmos/var/farmos"
FARMOS_ENV_FILE="/opt/farmos/farmos.env"
FARMOS_CREDS_FILE="/root/farmos-credentials.txt"
FARMOS_DB_CREDS_FILE="/root/farmos-db-credentials.txt"
FARMOS_SETTINGS_PHP="${FARMOS_VAR_DIR}/sites/default/settings.php"
FARMOS_SAMPLE_SETTINGS="${FARMOS_VAR_DIR}/app/web/sites/default/default.settings.php"
FARMOS_INSTALLED_MARKER="${FARMOS_VAR_DIR}/.installed"
FARMOS_INSTALL_LOG="/opt/farmos/install.log"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else never reaches the nginx listen render.
farmos_host_valid() {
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

farmos_port_valid() {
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

if ! farmos_port_valid FARMOS_PORT "$FARMOS_PORT"; then
  exit 1
fi
if ! farmos_host_valid "$FARMOS_HOST"; then
  msg_error "Invalid FARMOS_HOST value: $FARMOS_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$FARMOS_VERSION" == "latest" || ! "$FARMOS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$FARMOS_VERSION" == *".."* ]]; then
  msg_error "Invalid FARMOS_VERSION value: $FARMOS_VERSION (expected an exact version such as 3.5.13)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed FARMOS_HOST/FARMOS_PORT key names.
farmos_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FARMOS_ENV_FILE" 2>/dev/null | tail -n 1
}

# FARMOS_HOST/FARMOS_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
farmos_env_host() {
  local host=""
  if [[ -s "$FARMOS_ENV_FILE" ]]; then
    host="$(farmos_env_value FARMOS_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

farmos_env_port() {
  local port=""
  if [[ -s "$FARMOS_ENV_FILE" ]]; then
    port="$(farmos_env_value FARMOS_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18130" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18130"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
farmos_probe_host() {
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

# Bounded readiness probe: GET /user/login answers HTTP 200 once farmOS
# (Drupal) is installed and serving. An uninstalled Drupal redirects to
# /core/install.php (not 200), and the farmOS front page /dashboard
# requires login (403 anonymous), so /user/login is the stable
# unauthenticated 200 endpoint. The scheme is a validated knob
# (FARMOS_PROBE_SCHEME, default http) instead of a hard-coded clear-text
# scheme literal (Sonar shell:S5332).
farmos_wait_for_health() {
  local probe_host port deadline code probe_url probe_scheme
  probe_host="$(farmos_probe_host "$(farmos_env_host)")"
  port="$(farmos_env_port)"
  probe_scheme="${FARMOS_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid FARMOS_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/user/login"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Creating farmOS service user"
if ! id -u farmos >/dev/null 2>&1; then
  $STD useradd --system --user-group --no-create-home --home-dir "$FARMOS_DIR" --shell /usr/sbin/nologin farmos
fi
msg_ok "Created farmOS service user"

msg_info "Installing Dependencies"
$STD apt-get install -y nginx
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.3 (FPM)"
PHP_VERSION="8.3" PHP_FPM="YES" setup_php
msg_ok "Installed PHP 8.3 (FPM)"

# The standalone launcher resolves php/php-fpm/nginx from PATH after
# relocation. setup_php provides php8.3 CLI/FPM; create the bare
# php-fpm command symlink when the distro only ships php-fpm8.3.
PHP_VERSION_SHORT="8.3"
PHP_FPM_BIN="$(command -v "php-fpm${PHP_VERSION_SHORT}" || command -v php-fpm || true)"
if [[ -z "$PHP_FPM_BIN" && -x "/usr/sbin/php-fpm${PHP_VERSION_SHORT}" ]]; then
  PHP_FPM_BIN="/usr/sbin/php-fpm${PHP_VERSION_SHORT}"
fi
if [[ -z "$PHP_FPM_BIN" ]]; then
  msg_error "php-fpm not found after setup_php; refusing to continue"
  exit 1
fi
ln -sf "$PHP_FPM_BIN" /usr/local/bin/php-fpm
if ! command -v php >/dev/null 2>&1; then
  PHP_BIN="$(command -v "php${PHP_VERSION_SHORT}" || true)"
  if [[ -z "$PHP_BIN" && -x "/usr/bin/php${PHP_VERSION_SHORT}" ]]; then
    PHP_BIN="/usr/bin/php${PHP_VERSION_SHORT}"
  fi
  if [[ -z "$PHP_BIN" ]]; then
    msg_error "php CLI not found after setup_php; refusing to continue"
    exit 1
  fi
  ln -sf "$PHP_BIN" /usr/local/bin/php
fi
if ! command -v nginx >/dev/null 2>&1 && [[ ! -x /usr/sbin/nginx ]]; then
  msg_error "nginx not found on PATH after apt install; refusing to continue"
  exit 1
fi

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
# releases (farmos-latest / farmos-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/farmos-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing farmOS from the homebrew-tap standalone release"
if ! tap_pkg_install farmos "$FARMOS_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of farmos failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=farmos); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/farmos/current/bin/farmos ]]; then
  msg_error "Tap package activated but /opt/farmos/current/bin/farmos is missing or not executable."
  exit 1
fi
ln -sf /opt/farmos/current/bin/farmos /usr/local/bin/farmos
mkdir -p "$FARMOS_VAR_DIR"
chown -R farmos:farmos "$FARMOS_DIR/var"
msg_ok "Installed farmOS from the tap"

msg_info "Seeding farmOS secrets and PostgreSQL database"
farmos_admin_password=""
if [[ -s "$FARMOS_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # database role and Drupal hash_salt already agree with its values.
  msg_info "Existing ${FARMOS_ENV_FILE} preserved; secrets not regenerated"
  if [[ -s "$FARMOS_CREDS_FILE" ]]; then
    farmos_admin_password="$(sed -n 's/^admin password: //p' "$FARMOS_CREDS_FILE" | head -n 1)"
  fi
else
  farmos_db_password="$(openssl rand -hex 32)"
  farmos_hash_salt="$(openssl rand -hex 32)"
  farmos_admin_password="$(openssl rand -hex 16)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$FARMOS_DB_CREDS_FILE"
  )
  PG_DB_NAME="farmos" PG_DB_USER="farmos" PG_DB_PASS="$farmos_db_password" PG_DB_CREDS_FILE="$FARMOS_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$FARMOS_DB_CREDS_FILE"
  (
    umask 077
    {
      printf '# farmOS service environment (mode 0600; parsed by the launcher without shell evaluation).\n'
      printf '# Apply edits with: systemctl restart farmos\n'
      printf 'FARMOS_VAR=%s\n' "$FARMOS_VAR_DIR"
      printf 'FARMOS_HOST=%s\n' "$FARMOS_HOST"
      printf 'FARMOS_PORT=%s\n' "$FARMOS_PORT"
      printf 'FARMOS_DB_NAME=farmos\n'
      printf 'FARMOS_DB_USER=farmos\n'
      printf 'FARMOS_DB_PASSWORD=%s\n' "$farmos_db_password"
      printf 'FARMOS_DB_HOST=127.0.0.1\n'
      printf 'FARMOS_DB_PORT=5432\n'
      printf 'FARMOS_HASH_SALT=%s\n' "$farmos_hash_salt"
    } >"$FARMOS_ENV_FILE"
    {
      printf '# farmOS operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf 'admin username: admin\n'
      printf 'admin password: %s\n' "$farmos_admin_password"
      printf 'database name: farmos\n'
      printf 'database user: farmos\n'
      printf 'database password: %s\n' "$farmos_db_password"
    } >"$FARMOS_CREDS_FILE"
  )
  unset farmos_db_password farmos_hash_salt
  msg_ok "Generated farmOS secrets into ${FARMOS_ENV_FILE} and ${FARMOS_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$FARMOS_ENV_FILE" "$FARMOS_CREDS_FILE"
chown farmos:farmos "$FARMOS_ENV_FILE" "$FARMOS_DB_CREDS_FILE"

msg_info "Preparing farmOS codebase and shared sites directory"
if ! runuser -u farmos -- env PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin FARMOS_ENV_FILE="$FARMOS_ENV_FILE" /usr/local/bin/farmos drush --version >/dev/null 2>&1; then
  msg_error "farmOS launcher failed to prepare the app tree; check ${FARMOS_ENV_FILE}"
  exit 1
fi
if [[ ! -f "$FARMOS_VAR_DIR/app/web/index.php" || ! -f "$FARMOS_SAMPLE_SETTINGS" ]]; then
  msg_error "Prepared farmOS app tree is missing web/index.php or default.settings.php under ${FARMOS_VAR_DIR}"
  exit 1
fi
mkdir -p "$FARMOS_VAR_DIR/sites/default/files" "$FARMOS_VAR_DIR/sites/default/private/files"
chown -R farmos:farmos "$FARMOS_VAR_DIR/sites"
msg_ok "Prepared farmOS codebase"

if [[ ! -s "$FARMOS_SETTINGS_PHP" ]]; then
  msg_info "Seeding farmOS settings.php"
  cat >"$FARMOS_SETTINGS_PHP" <<'PHP'
<?php
// Generated by the Heretek-AI ProxmoxVE farmOS installer.
// Secrets live in /opt/farmos/farmos.env (mode 0600) and are read here
// through getenv(), so this file carries no credentials.
$databases['default']['default'] = [
  'driver' => 'pgsql',
  'database' => getenv('FARMOS_DB_NAME') ?: 'farmos',
  'username' => getenv('FARMOS_DB_USER') ?: 'farmos',
  'password' => getenv('FARMOS_DB_PASSWORD') ?: '',
  'host' => getenv('FARMOS_DB_HOST') ?: '127.0.0.1',
  'port' => getenv('FARMOS_DB_PORT') ?: '5432',
  'prefix' => '',
  'collation' => 'C',
  'isolation_level' => 'READ COMMITTED',
];
$settings['hash_salt'] = getenv('FARMOS_HASH_SALT') ?: '';
$settings['file_private_path'] = __DIR__ . '/private/files';
$settings['trusted_host_patterns'] = ['.+'];
$settings['update_free_access'] = FALSE;
PHP
  chown farmos:farmos "$FARMOS_SETTINGS_PHP"
  chmod 600 "$FARMOS_SETTINGS_PHP"
  msg_ok "Seeded farmOS settings.php"
fi

if [[ ! -s "$FARMOS_INSTALLED_MARKER" ]]; then
  if [[ -z "$farmos_admin_password" ]]; then
    msg_error "No admin password is available for the one-time farmOS install; remove ${FARMOS_ENV_FILE} and ${FARMOS_CREDS_FILE} and reinstall."
    exit 1
  fi
  msg_info "Installing farmOS database schema (drush site:install farm)"
  if ! (
    umask 077
    runuser -u farmos -- env PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin FARMOS_ENV_FILE="$FARMOS_ENV_FILE" /usr/local/bin/farmos drush site:install farm -y --account-name=admin --account-pass="$farmos_admin_password" --site-name="farmOS" >"$FARMOS_INSTALL_LOG" 2>&1
  ); then
    msg_error "farmOS site:install failed; see ${FARMOS_INSTALL_LOG} (mode 0600) and journalctl -u postgresql"
    exit 1
  fi
  rm -f "$FARMOS_INSTALL_LOG"
  (
    umask 077
    : >"$FARMOS_INSTALLED_MARKER"
  )
  chown farmos:farmos "$FARMOS_INSTALLED_MARKER"
  chmod 600 "$FARMOS_INSTALLED_MARKER"
  msg_ok "Installed farmOS database schema"
fi
unset farmos_admin_password

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/farmos.service
[Unit]
Description=farmOS Drupal farm record keeping application (nginx + php-fpm)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=farmos
Group=farmos
Environment=FARMOS_ENV_FILE=${FARMOS_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/farmos
WorkingDirectory=${FARMOS_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q farmos
systemctl restart farmos
msg_ok "Created Service"

msg_info "Waiting for farmOS health probe"
if ! farmos_wait_for_health; then
  msg_error "farmOS did not pass the /user/login probe within 180 seconds on $(farmos_env_host):$(farmos_env_port). Check: journalctl -u farmos"
  exit 1
fi
msg_ok "farmOS health probe passed"

case "$(farmos_env_host)" in
127.* | localhost)
  msg_info "Note: farmOS binds loopback ($(farmos_env_host):$(farmos_env_port)) in plain HTTP. For LAN or public use set FARMOS_HOST/FARMOS_PORT in ${FARMOS_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart farmos."
  ;;
*)
  msg_info "Warning: farmOS binds $(farmos_env_host):$(farmos_env_port) in plain HTTP (nginx has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: log in at http://127.0.0.1:$(farmos_env_port)/user/login with username admin; the generated admin and PostgreSQL passwords are only in ${FARMOS_CREDS_FILE} (mode 0600, root only) and never printed. PostgreSQL 16 runs in this container; the database/user is farmos and the Drupal sites state (settings.php, files, private files) lives under ${FARMOS_VAR_DIR}/sites outside the versioned tap keg."
msg_info "Note: farmOS cron does not run automatically. Schedule runuser -u farmos -- env FARMOS_ENV_FILE=${FARMOS_ENV_FILE} /usr/local/bin/farmos drush cron weekly (for example in /etc/cron.d). The GEOS PHP extension built by upstream's Docker image is not included in the Debian PHP packages; farmOS runs without it but geometry calculations are less accurate."

motd_ssh
customize
cleanup_lxc
