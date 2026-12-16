#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/LibreBooking/librebooking

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# LibreBooking settings. All values can be preset for unattended installs.
#   LIBREBOOKING_VERSION   Tap package version (default: 8.0.0, the version
#                          pinned by homebrew-tap pkg/packages.json and
#                          its formula; must be an exact version, not
#                          "latest")
#   LIBREBOOKING_HOST      Listen address written to the env file as
#                          LIBREBOOKING_HOST (default: var_librebooking_host
#                          from the ct script, else 127.0.0.1, the tap
#                          formula service bind; upstream speaks plain
#                          HTTP. Set 0.0.0.0 or a LAN address only behind
#                          a TLS reverse proxy.)
#   LIBREBOOKING_PORT      Listen port (default: var_librebooking_port
#                          from the ct script, else 18157, the tap
#                          registry port)
#   TAP_ARCH               Tap package arch (default: linux-x86_64, the
#                          only arch the standalone pipeline publishes
#                          for this package)
#   TAP_RELEASE_BASE       Tap release base override (default: the
#                          per-package librebooking-latest rolling
#                          release)
# The tap package is a self-locating shell launcher plus the pristine
# PHP/nginx application tree (composer vendor included), a text keg with
# no ELF. The launcher supervises nginx + php-fpm, binds
# 127.0.0.1:18157 by default and materializes a mutable app tree under
# LIBREBOOKING_VAR/app. This installer provisions the host pieces the
# package expects: PHP 8.4 (with upstream's required extensions), nginx,
# MariaDB (external to the package) and a dedicated librebooking service
# user. Upstream supports Apache >= 2.4 and says nginx "may work" with
# equivalent rewrite/access rules; the package's rendered nginx config
# replicates the shipped .htaccess semantics. The database is NOT
# pre-imported: open /Web/install/ with the generated install password to
# run the wizard and create the admin account.
LIBREBOOKING_VERSION="${LIBREBOOKING_VERSION:-8.0.0}"
LIBREBOOKING_HOST="${LIBREBOOKING_HOST:-${var_librebooking_host:-127.0.0.1}}"
LIBREBOOKING_PORT="${LIBREBOOKING_PORT:-${var_librebooking_port:-18157}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
LIBREBOOKING_DB_NAME="librebooking"
LIBREBOOKING_DB_USER="librebooking"
# Stable service environment outside the versioned tap keg (the
# standalone analogue of the formula's brew-service env file). It holds
# the generated database and install-wizard passwords, so it is mode
# 0600 and never rewritten over an existing file.
LIBREBOOKING_ENV_FILE="/opt/librebooking/librebooking.env"
LIBREBOOKING_VAR_DIR="/opt/librebooking/var/librebooking"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The launcher accepts only [A-Za-z0-9._-] hosts,
# so IPv6 literals are refused here too. Anything else never reaches
# the env file.
librebooking_host_valid() {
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

librebooking_port_valid() {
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

if ! librebooking_port_valid LIBREBOOKING_PORT "$LIBREBOOKING_PORT"; then
  exit 1
fi
if ! librebooking_host_valid "$LIBREBOOKING_HOST"; then
  msg_error "Invalid LIBREBOOKING_HOST value: $LIBREBOOKING_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$LIBREBOOKING_VERSION" == "latest" || ! "$LIBREBOOKING_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$LIBREBOOKING_VERSION" == *".."* ]]; then
  msg_error "Invalid LIBREBOOKING_VERSION value: $LIBREBOOKING_VERSION (expected an exact version such as 8.0.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
librebooking_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$LIBREBOOKING_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
librebooking_env_host() {
  local host=""
  if [[ -s "$LIBREBOOKING_ENV_FILE" ]]; then
    host="$(librebooking_env_value LIBREBOOKING_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$LIBREBOOKING_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

librebooking_env_port() {
  local port=""
  if [[ -s "$LIBREBOOKING_ENV_FILE" ]]; then
    port="$(librebooking_env_value LIBREBOOKING_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$LIBREBOOKING_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$LIBREBOOKING_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
librebooking_probe_host() {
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

# One bounded probe of the packaged static asset under /Web/. Nginx
# serves /Web/favicon.ico directly from the live app tree (no PHP/DB
# dependency), so this checks that the rendered nginx config is serving
# after the launcher started both nginx and php-fpm; if php-fpm exits
# the launcher exits too and systemd reports the failure.
librebooking_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

librebooking_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(librebooking_probe_host "$(librebooking_env_host)")"
  port="$(librebooking_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/Web/favicon.ico"
    ;;
  *)
    # Specific LAN bind: curl defaults to plain HTTP, no literal scheme
    # with an interpolated remote host (Sonar S5332).
    probe_url="${probe_host}:${port}/Web/favicon.ico"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if librebooking_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Patch the database credentials and install-wizard password in a
# seeded config.php. Called only on a freshly seeded copy, so operator
# edits to an existing config.php are never touched. Values are hex
# (generated by openssl rand -hex 32) or fixed safe identifiers, so
# none can carry the sed delimiter or quotes.
librebooking_patch_config() {
  local config_file="$1" db_user="$2" db_pass="$3" install_pass="$4"
  sed -i \
    -e "s|'user' => '[^']*'|'user' => '${db_user}'|" \
    -e "s|'password' => '[^']*'|'password' => '${db_pass}'|" \
    -e "s|'install.password' => '[^']*'|'install.password' => '${install_pass}'|" \
    "$config_file"
}

# Seed the editable config.php from the packaged config.dist.php only
# when absent; never overwrite an operator-edited config.php. The file
# holds the generated database password and install-wizard password, so
# it is mode 0600.
librebooking_seed_config() {
  local app_root="$1" db_user="$2" db_pass="$3" install_pass="$4"
  local config_file="$app_root/config/config.php"
  local dist_file="$app_root/config/config.dist.php"
  if [[ -s "$config_file" ]]; then
    return 0
  fi
  if [[ ! -s "$dist_file" ]]; then
    return 1
  fi
  (
    umask 077
    cp "$dist_file" "$config_file"
  )
  librebooking_patch_config "$config_file" "$db_user" "$db_pass" "$install_pass"
  chmod 600 "$config_file"
}

# Seed the upstream LB_* .env file only when absent: log directory and
# the loopback/public script URL. Defaults to plain HTTP matching the
# loopback launcher bind; behind a TLS reverse proxy update
# LB_SCRIPT_URL to https://<host>/Web. Existing operator edits are
# preserved.
librebooking_seed_dotenv() {
  local app_root="$1" host="$2" port="$3" var_dir="$4"
  local env_file="$app_root/.env"
  local url_host="$host"
  if [[ -s "$env_file" ]]; then
    return 0
  fi
  case "$url_host" in
  0.0.0.0 | ::) url_host="127.0.0.1" ;;
  *) ;;
  esac
  (
    umask 077
    {
      printf "LB_LOGGING_FOLDER='%s/log'\n" "$var_dir"
      printf "LB_SCRIPT_URL='http://%s:%s/Web'\n" "$url_host" "$port"
    } >"$env_file"
  )
  chmod 600 "$env_file"
}

# Write the per-service env file once, mode 0600. Existing file is
# never overwritten so generated passwords survive reinstalls and
# updates. Values are validated host/port/path or generated hex.
librebooking_write_env_file() {
  local env_file="$1" host="$2" port="$3" var_dir="$4" db_pass="$5" install_pass="$6" db_user="$7" db_name="$8"
  local tmp_file="${env_file}.tmp.$$"
  if [[ -s "$env_file" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$env_file")"
  (
    umask 077
    {
      printf '# LibreBooking service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Operator-editable host/port/var; generated secrets below are preserved\n'
      printf '# across reinstalls and updates. Apply edits with: systemctl restart librebooking\n'
      printf 'LIBREBOOKING_HOST=%s\n' "$host"
      printf 'LIBREBOOKING_PORT=%s\n' "$port"
      printf 'LIBREBOOKING_VAR=%s\n' "$var_dir"
      printf 'LIBREBOOKING_DB_NAME=%s\n' "$db_name"
      printf 'LIBREBOOKING_DB_USER=%s\n' "$db_user"
      printf 'LIBREBOOKING_DB_PASSWORD=%s\n' "$db_pass"
      printf 'LIBREBOOKING_INSTALL_PASSWORD=%s\n' "$install_pass"
    } >"$tmp_file"
  )
  chmod 600 "$tmp_file"
  mv -f "$tmp_file" "$env_file"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd \
  nginx \
  php8.4-cli \
  php8.4-fpm \
  php8.4-mysql \
  php8.4-mbstring \
  php8.4-xml \
  php8.4-curl \
  php8.4-intl \
  php8.4-ldap \
  php8.4-gd
if [[ ! -x /usr/bin/php8.4 || ! -x /usr/sbin/php-fpm8.4 ]]; then
  msg_error "PHP 8.4 CLI/FPM binaries are missing after package install (/usr/bin/php8.4, /usr/sbin/php-fpm8.4)."
  exit 1
fi
# The standalone launcher resolves php, php-fpm and nginx from PATH;
# publish stable names for the Debian 8.4 binaries. Stop the distro
# default nginx/php-fpm services: the packaged launcher runs its own
# instances with its own rendered configs.
ln -sf /usr/bin/php8.4 /usr/local/bin/php
ln -sf /usr/sbin/php-fpm8.4 /usr/local/bin/php-fpm
systemctl disable --now nginx php8.4-fpm >/dev/null 2>&1 || true
msg_ok "Installed Dependencies (PHP 8.4, nginx, MariaDB client tooling ready)"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (librebooking-latest / librebooking-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the librebooking standalone artifact is published
# this fails closed and activates nothing. The versioned release tag
# librebooking-${LIBREBOOKING_VERSION} can be selected by presetting
# TAP_RELEASE_BASE instead of the rolling tag.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/librebooking-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing LibreBooking from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"8.0.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install librebooking "$LIBREBOOKING_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of librebooking failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=librebooking); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/librebooking/current/bin/librebooking ]]; then
  msg_error "Tap package activated but /opt/librebooking/current/bin/librebooking is missing or not executable."
  exit 1
fi
ln -sf /opt/librebooking/current/bin/librebooking /usr/local/bin/librebooking
chmod -R a+rX /opt/librebooking/versions 2>/dev/null || true
msg_ok "Installed LibreBooking from the tap ($(librebooking --version 2>/dev/null || printf 'version probe failed'))"

# The standalone relocation rewrites the launcher's baked Homebrew
# php/php-fpm/nginx paths to PATH-resolved names. Fail closed if the
# package was not relocated or a required tool is absent instead of
# enabling a service that cannot start.
launcher_path="$(readlink -f /opt/librebooking/current/bin/librebooking)"
if [[ ! -s "$launcher_path" ]]; then
  msg_error "LibreBooking launcher not found at ${launcher_path}; refusing to continue."
  exit 1
fi
for launcher_key in LIBREBOOKING_PHP LIBREBOOKING_PHP_FPM LIBREBOOKING_NGINX; do
  launcher_value="$(sed -n "s/^${launcher_key}=\"\(.*\)\"$/\1/p" "$launcher_path" | head -n 1)"
  if [[ -z "$launcher_value" ]]; then
    msg_error "LibreBooking launcher is missing ${launcher_key}; refusing to enable a dead service."
    exit 1
  fi
  case "$launcher_value" in
  /*)
    if [[ ! -x "$launcher_value" ]]; then
      msg_error "LibreBooking launcher ${launcher_key} points at nonexistent ${launcher_value}; the standalone package is not relocated for this host."
      exit 1
    fi
    ;;
  *)
    if ! command -v "$launcher_value" >/dev/null 2>&1; then
      msg_error "LibreBooking launcher ${launcher_key} tool '${launcher_value}' is not on PATH."
      exit 1
    fi
    ;;
  esac
done
unset launcher_path launcher_key launcher_value

msg_info "Creating LibreBooking service user"
if ! id -u librebooking >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --home-dir "$LIBREBOOKING_VAR_DIR" --shell /usr/sbin/nologin librebooking
fi
mkdir -p "$LIBREBOOKING_VAR_DIR"
chown librebooking:librebooking "$LIBREBOOKING_VAR_DIR"
chmod 750 "$LIBREBOOKING_VAR_DIR"
msg_ok "Created librebooking system user"

msg_info "Generating LibreBooking secrets and MariaDB database"
if [[ -s "$LIBREBOOKING_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the matching MariaDB role and a new install password
  # invalidates the operator's wizard secret. The database and role
  # persist across reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${LIBREBOOKING_ENV_FILE} preserved; secrets not regenerated"
else
  librebooking_db_password="$(openssl rand -hex 32)"
  librebooking_install_password="$(openssl rand -hex 32)"
  librebooking_write_env_file "$LIBREBOOKING_ENV_FILE" "$LIBREBOOKING_HOST" "$LIBREBOOKING_PORT" "$LIBREBOOKING_VAR_DIR" "$librebooking_db_password" "$librebooking_install_password" "$LIBREBOOKING_DB_USER" "$LIBREBOOKING_DB_NAME"
  MARIADB_DB_NAME="$LIBREBOOKING_DB_NAME" MARIADB_DB_USER="$LIBREBOOKING_DB_USER" MARIADB_DB_PASS="$librebooking_db_password" setup_mariadb_db
  # The app connects over TCP to 127.0.0.1, which MariaDB treats as a
  # distinct host from the socket-created 'localhost' account; create
  # the TCP account explicitly with the same generated password.
  mariadb -u root <<SQL
CREATE DATABASE IF NOT EXISTS \`${LIBREBOOKING_DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${LIBREBOOKING_DB_USER}'@'127.0.0.1' IDENTIFIED BY '${librebooking_db_password}';
ALTER USER '${LIBREBOOKING_DB_USER}'@'127.0.0.1' IDENTIFIED BY '${librebooking_db_password}';
GRANT ALL PRIVILEGES ON \`${LIBREBOOKING_DB_NAME}\`.* TO '${LIBREBOOKING_DB_USER}'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL
  unset librebooking_db_password librebooking_install_password
  msg_ok "Generated LibreBooking secrets into ${LIBREBOOKING_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$LIBREBOOKING_ENV_FILE"

librebooking_db_user="$(librebooking_env_value LIBREBOOKING_DB_USER)"
librebooking_db_password="$(librebooking_env_value LIBREBOOKING_DB_PASSWORD)"
librebooking_install_password="$(librebooking_env_value LIBREBOOKING_INSTALL_PASSWORD)"
librebooking_active_host="$(librebooking_env_host)"
librebooking_active_port="$(librebooking_env_port)"
librebooking_active_var="$(librebooking_env_value LIBREBOOKING_VAR)"
case "$librebooking_active_var" in
'' | *[!A-Za-z0-9._/-]*) librebooking_active_var="$LIBREBOOKING_VAR_DIR" ;;
*) ;;
esac
if [[ -z "$librebooking_db_user" || -z "$librebooking_db_password" || -z "$librebooking_install_password" ]]; then
  msg_error "LibreBooking env file ${LIBREBOOKING_ENV_FILE} is missing generated database/install credentials; restore it or reinstall cleanly."
  exit 1
fi

msg_info "Materializing LibreBooking app tree and seeding configuration"
app_root="$librebooking_active_var/app"
if [[ ! -f "$app_root/Web/index.php" ]]; then
  if [[ -e "$app_root" ]]; then
    msg_error "${app_root} exists but has no Web/index.php; refusing to overwrite a partial LibreBooking tree (back it up or remove it first)."
    exit 1
  fi
  mkdir -p "$librebooking_active_var"
  cp -a /opt/librebooking/current/libexec/app "$app_root"
fi
mkdir -p "$app_root/tpl_c" \
  "$app_root/cache" \
  "$app_root/configs" \
  "$app_root/uploads/reservation" \
  "$app_root/Web/uploads/images" \
  "$app_root/Web/uploads/tos" \
  "$librebooking_active_var/log" \
  "$librebooking_active_var/run"
if [[ ! -s "$app_root/config/config.php" ]]; then
  if ! librebooking_seed_config "$app_root" "$librebooking_db_user" "$librebooking_db_password" "$librebooking_install_password"; then
    msg_error "Packaged config.dist.php is missing at ${app_root}/config/config.dist.php; cannot seed config.php."
    exit 1
  fi
  msg_info "Seeded ${app_root}/config/config.php from config.dist.php (generated database password and install-wizard password; update admin.email, then remove install.password after completing the wizard)"
fi
librebooking_seed_dotenv "$app_root" "$librebooking_active_host" "$librebooking_active_port" "$librebooking_active_var"
chown -R librebooking:librebooking "$librebooking_active_var"
chmod 600 "$app_root/config/config.php" "$app_root/.env" 2>/dev/null || true
unset librebooking_db_password librebooking_install_password
msg_ok "Seeded LibreBooking configuration and app tree (existing edits preserved)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/librebooking.service
[Unit]
Description=LibreBooking resource scheduling and reservation system
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
User=librebooking
Group=librebooking
EnvironmentFile=${LIBREBOOKING_ENV_FILE}
ExecStart=/usr/local/bin/librebooking
WorkingDirectory=${librebooking_active_var}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q librebooking
systemctl restart librebooking
msg_ok "Created Service"

msg_info "Waiting for LibreBooking static asset probe"
if ! librebooking_wait_for_health; then
  msg_error "LibreBooking did not serve /Web/favicon.ico within 120 seconds on $(librebooking_env_host):$(librebooking_env_port). Check: journalctl -u librebooking"
  exit 1
fi
msg_ok "LibreBooking probe passed"

if [[ "$librebooking_active_host" == "0.0.0.0" ]]; then
  msg_info "Note: LibreBooking is bound to 0.0.0.0:${librebooking_active_port} in plain HTTP (the service has no TLS listener). Put a TLS reverse proxy in front of it and/or restrict access to a trusted network."
elif [[ "$librebooking_active_host" == "127.0.0.1" || "$librebooking_active_host" == "localhost" ]]; then
  msg_info "Note: LibreBooking binds loopback 127.0.0.1:${librebooking_active_port} by default. Front it with your own TLS reverse proxy before exposing it beyond this host; set LIBREBOOKING_HOST in ${LIBREBOOKING_ENV_FILE} and restart the service if needed."
else
  msg_info "Warning: LibreBooking binds ${librebooking_active_host}:${librebooking_active_port} in plain HTTP (no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
fi
msg_info "Note: finish setup at http://127.0.0.1:${librebooking_active_port}/Web/install/ using the generated install password in ${LIBREBOOKING_ENV_FILE} (LIBREBOOKING_INSTALL_PASSWORD). The database (MariaDB, database/user ${LIBREBOOKING_DB_NAME}/${LIBREBOOKING_DB_USER}) is provisioned but the schema is not pre-imported; create the admin account in the wizard (or import database_schema SQL manually in upstream order), then remove 'install.password' from ${app_root}/config/config.php and restart the service."
msg_info "Note: the generated database and install passwords live only in ${LIBREBOOKING_ENV_FILE} (mode 0600) and the seeded config.php (mode 0600); they are never printed by this installer and are preserved across reinstalls/updates. Back them up with the MariaDB data."
msg_info "Note: LibreBooking is GPL-3.0-only. Upstream is tested on Apache >= 2.4; the packaged nginx config replicates the shipped .htaccess routing/access rules and is not upstream-tested. Background jobs (reminders/cleanup) are not wired automatically."

motd_ssh
customize
cleanup_lxc
