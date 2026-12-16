#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Combodo/iTop

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# iTop settings. All values can be preset for unattended installs.
#   ITOP_VERSION       Tap package version (default: 3.3.0-1, the
#                      upstream release zip pinned by the homebrew-tap
#                      formula). Exact version required; "latest" is
#                      rejected because the per-package manifest is
#                      releases-shaped and tap-pkg latest resolution
#                      cannot parse it.
#   ITOP_HOST          Listen address written to the env file as
#                      ITOP_HOST (default: var_itop_host from the ct
#                      script, else 127.0.0.1, the tap formula service
#                      bind. Set 0.0.0.0 or a LAN address only behind a
#                      TLS reverse proxy: nginx speaks plain HTTP.)
#   ITOP_PORT          Listen port (default: var_itop_port from the ct
#                      script, else 18050, the tap registry port)
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the
#                      only arch the standalone pipeline publishes for
#                      this package)
#   TAP_RELEASE_BASE   Tap release base override (default: the
#                      per-package itop-latest rolling release)
# iTop 3.3.0-1 is a PHP ITSM/CMDB web application (AGPL-3.0-only)
# served by the homebrew-tap launcher supervising nginx + php-fpm over
# a pristine web/ tree in the keg. The launcher materializes a mutable
# copy of that tree at ITOP_VAR/web on first start only because iTop
# hardcodes conf/production/, data/, log/, env-*/ and extensions/
# inside APPROOT. This installer provisions the host runtime the
# standalone package expects: Debian 13 php8.4 (iTop 3.3 supports PHP
# 8.2-8.4 only) with the mysqli/simplexml/soap/zip/mbstring/gd/curl
# extensions, nginx, graphviz (dot) and MariaDB (external database,
# not bundled by the package; the wizard collects its details). The
# MariaDB database/user "itop" and password are generated once into
# the mode-0600 env file /opt/itop/itop.env and operator credentials
# file /root/itop-db-credentials.txt, never printed and never
# regenerated over an existing env file.
#
# IMPORTANT GAP: as of 2026-12-16 the open homebrew-tap PR #228
# (feat/itop-standalone) ships Formula/itop.rb as a bottle only and
# deliberately has no pkg/packages.json entry or standalone launcher
# relocation. There is therefore no itop-latest release yet:
# tap_pkg_install fails closed below until the tap registers and
# publishes the standalone package (workflow_dispatch "Build
# Standalone Packages" with package=itop).
ITOP_VERSION="${ITOP_VERSION:-3.3.0-1}"
ITOP_HOST="${ITOP_HOST:-${var_itop_host:-127.0.0.1}}"
ITOP_PORT="${ITOP_PORT:-${var_itop_port:-18050}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable service state outside the versioned tap keg. The env file
# holds the generated database password, so it is mode 0600.
ITOP_ENV_FILE="/opt/itop/itop.env"
ITOP_CREDS_FILE="/root/itop-db-credentials.txt"
ITOP_VAR_DIR="/opt/itop/var/itop"
ITOP_DB_NAME="itop"
ITOP_DB_USER="itop"
ITOP_DB_HOST="127.0.0.1"
ITOP_DB_PORT="3306"
ITOP_GRAPHVIZ_DOT="/usr/bin/dot"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file or the launcher.
itop_host_valid() {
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

itop_port_valid() {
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

if ! itop_port_valid ITOP_PORT "$ITOP_PORT"; then
  exit 1
fi
if ! itop_host_valid "$ITOP_HOST"; then
  msg_error "Invalid ITOP_HOST value: $ITOP_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ITOP_VERSION" == "latest" || ! "$ITOP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ITOP_VERSION" == *".."* ]]; then
  msg_error "Invalid ITOP_VERSION value: $ITOP_VERSION (expected an exact version such as 3.3.0-1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names ITOP_HOST and
# ITOP_PORT here; the database password is never read back this way.
itop_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ITOP_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
itop_config_host() {
  local host=""
  if [[ -s "$ITOP_ENV_FILE" ]]; then
    host="$(itop_env_value ITOP_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9._-]*) host="$ITOP_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

itop_config_port() {
  local port=""
  if [[ -s "$ITOP_ENV_FILE" ]]; then
    port="$(itop_env_value ITOP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ITOP_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ITOP_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
itop_probe_host() {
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

# Bounded root probe: iTop answers GET / with a 2xx or 3xx status once
# the launcher's nginx + php-fpm are serving (before setup the root
# redirects to /setup/). The server speaks plain HTTP only, so curl is
# pinned to HTTP; non-loopback binds stay scheme-less host:port.
itop_health_once() {
  local probe_url="$1" code
  code="$(curl --proto '=http' --proto-redir '=http' -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2?? | 3??)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

itop_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(itop_probe_host "$(itop_config_host)")"
  port="$(itop_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if itop_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Read a KEY="value" constant out of the tap launcher. Only the fixed
# runtime keys below are requested.
itop_launcher_value() {
  local key="$1" launcher="$2"
  awk -F'"' -v key="$key" '$1 == key "=" { print $2; exit }' "$launcher" 2>/dev/null
}

# A relocated launcher names runtime tools either as an absolute path
# (brew build: must exist and be executable) or as a bare command
# (standalone build: must be on PATH). Anything else fails closed.
itop_runtime_present() {
  local value="$1"
  case "$value" in
  '') return 1 ;;
  /*) [[ -x "$value" ]] ;;
  *) command -v "$value" >/dev/null 2>&1 ;;
  esac
}

# Grant the TCP 127.0.0.1 account the setup wizard uses (PHP mysqli
# connecting to 127.0.0.1 over TCP, per the formula caveats). The core
# setup_mariadb_db helper creates only the localhost account. The
# statements travel on stdin so the generated password never appears
# in a process argument list or the client history file.
itop_grant_tcp_db_user() {
  local db_password="$1"
  MYSQL_HISTFILE=/dev/null $STD mariadb -u root <<EOSQL
CREATE USER IF NOT EXISTS '${ITOP_DB_USER}'@'127.0.0.1' IDENTIFIED BY '${db_password}';
GRANT ALL PRIVILEGES ON ${ITOP_DB_NAME}.* TO '${ITOP_DB_USER}'@'127.0.0.1';
FLUSH PRIVILEGES;
EOSQL
}

# Seed the editable service env file once. An existing env file is
# preserved as-is: a new database password would no longer match the
# MariaDB account created at install time, so the password is never
# regenerated over it.
itop_seed_env() {
  local db_password="$1"
  mkdir -p "$(dirname "$ITOP_ENV_FILE")" "$ITOP_VAR_DIR"
  chmod 700 "$ITOP_VAR_DIR"
  if [[ -s "$ITOP_ENV_FILE" ]]; then
    msg_info "Existing ${ITOP_ENV_FILE} preserved; database password not regenerated"
    chmod 600 "$ITOP_ENV_FILE"
    return 0
  fi
  (
    umask 077
    {
      printf '# iTop service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart itop\n'
      printf '# ITOP_HOST/ITOP_PORT are the loopback bind the launcher renders into\n'
      printf '# its nginx config on every start; ITOP_VAR keeps the mutable web tree\n'
      printf '# outside the versioned tap keg.\n'
      printf 'ITOP_HOST=%s\n' "$ITOP_HOST"
      printf 'ITOP_PORT=%s\n' "$ITOP_PORT"
      printf 'ITOP_VAR=%s\n' "$ITOP_VAR_DIR"
      printf '# MariaDB details for the iTop setup wizard. Enter 127.0.0.1 (not\n'
      printf '# localhost) as the database server so PHP mysqli connects over TCP.\n'
      printf 'ITOP_DB_HOST=%s\n' "$ITOP_DB_HOST"
      printf 'ITOP_DB_PORT=%s\n' "$ITOP_DB_PORT"
      printf 'ITOP_DB_NAME=%s\n' "$ITOP_DB_NAME"
      printf 'ITOP_DB_USER=%s\n' "$ITOP_DB_USER"
      printf 'ITOP_DB_PASSWORD=%s\n' "$db_password"
      printf '# Graphviz dot binary to enter in the setup wizard.\n'
      printf 'ITOP_GRAPHVIZ_DOT=%s\n' "$ITOP_GRAPHVIZ_DOT"
    } >"$ITOP_ENV_FILE"
  )
  chmod 600 "$ITOP_ENV_FILE"
  msg_info "Seeded ${ITOP_ENV_FILE} (mode 0600, never printed)"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3 \
  zstd \
  mariadb-client \
  nginx \
  graphviz \
  php8.4-cli \
  php8.4-fpm \
  php8.4-mysql \
  php8.4-xml \
  php8.4-soap \
  php8.4-zip \
  php8.4-mbstring \
  php8.4-gd \
  php8.4-curl
msg_ok "Installed Dependencies"

# The launcher resolves php and php-fpm by name in the standalone
# package. Debian installs php8.4-fpm as /usr/sbin/php-fpm8.4 (and
# php8.4-cli provides the php alternative); add observable command
# names so a relocated launcher using "php"/"php-fpm" finds them.
if ! command -v php >/dev/null 2>&1 && command -v php8.4 >/dev/null 2>&1; then
  ln -sf "$(command -v php8.4)" /usr/local/bin/php
fi
if ! command -v php-fpm >/dev/null 2>&1 && command -v php-fpm8.4 >/dev/null 2>&1; then
  ln -sf "$(command -v php-fpm8.4)" /usr/local/bin/php-fpm
fi
if ! command -v php >/dev/null 2>&1 || ! command -v php-fpm >/dev/null 2>&1 ||
  ! command -v nginx >/dev/null 2>&1 || ! command -v dot >/dev/null 2>&1; then
  msg_error "Host runtime incomplete after apt install: need php, php-fpm, nginx and graphviz dot on PATH."
  exit 1
fi
if [[ ! -x "$ITOP_GRAPHVIZ_DOT" ]]; then
  msg_error "Graphviz dot binary not found at ${ITOP_GRAPHVIZ_DOT}; graphviz package incomplete."
  exit 1
fi

msg_info "Checking PHP 8.4 and required extensions"
itop_php_version="$(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
case "$itop_php_version" in
8.2.* | 8.3.* | 8.4.*)
  ;;
*)
  msg_error "iTop requires PHP 8.2-8.4 (upstream supported range); found ${itop_php_version:-none}."
  exit 1
  ;;
esac
itop_php_mods="$(php -m 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
for itop_ext in mysqli simplexml soap zip mbstring gd curl; do
  case $'\n'"$itop_php_mods"$'\n' in
  *$'\n'"$itop_ext"$'\n'*)
    ;;
  *)
    msg_error "Required PHP extension missing: ${itop_ext} (php8.4 packages incomplete)."
    exit 1
    ;;
  esac
done
unset itop_php_version itop_php_mods itop_ext

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (itop-latest / itop-<version>, both with --latest=false),
# never the repository-wide latest, so point tap-pkg at the
# per-package tag unless the operator preset TAP_RELEASE_BASE; the
# helper keeps a preset value. Until the itop standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/itop-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing iTop from the homebrew-tap standalone release"
if ! tap_pkg_install itop "$ITOP_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of itop failed (nothing was activated). The standalone package must be published first: the homebrew-tap itop formula is currently bottle-only with no pkg/packages.json entry; once registered, run homebrew-tap workflow_dispatch 'Build Standalone Packages' with package=itop. Check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/itop/current/bin/itop ]]; then
  msg_error "Tap package activated but /opt/itop/current/bin/itop is missing or not executable."
  exit 1
fi
if [[ ! -s /opt/itop/current/libexec/web/index.php || ! -s /opt/itop/current/libexec/web/setup/index.php ]]; then
  msg_error "Tap package activated but the pristine iTop web tree at /opt/itop/current/libexec/web is missing index.php or setup/index.php."
  exit 1
fi
ln -sf /opt/itop/current/bin/itop /usr/local/bin/itop

# The brew build bakes Homebrew prefix paths into the launcher; the
# standalone build must relocate the PHP, PHP-FPM and nginx paths to
# host tools. Fail closed instead of writing a service that cannot
# start when the launcher still points at nonexistent brew paths.
itop_launcher_path="$(readlink -f /opt/itop/current/bin/itop)"
for itop_key in ITOP_PHP ITOP_PHP_FPM ITOP_NGINX; do
  itop_value="$(itop_launcher_value "$itop_key" "$itop_launcher_path")"
  if [[ -z "$itop_value" ]]; then
    msg_error "iTop launcher ${itop_launcher_path} is missing ${itop_key}; refusing to enable a dead service."
    exit 1
  fi
  if ! itop_runtime_present "$itop_value"; then
    msg_error "iTop launcher ${itop_key}=${itop_value} is not available on this host; the standalone package is not relocated for standalone hosts yet. Refusing to enable a dead service."
    exit 1
  fi
done
unset itop_launcher_path itop_key itop_value
msg_ok "Installed iTop from the tap ($(itop --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Creating iTop service user"
if ! id -u itop >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /opt/itop --shell /usr/sbin/nologin itop
fi
mkdir -p "$ITOP_VAR_DIR"
chown "itop:itop" "$ITOP_VAR_DIR"
chmod 700 "$ITOP_VAR_DIR"
msg_ok "Created iTop service user"

msg_info "Seeding iTop service environment and MariaDB database"
if [[ -s "$ITOP_ENV_FILE" ]]; then
  # Never regenerate the database password over an existing env file:
  # the running iTop config and the MariaDB account already agree on
  # the password stored there. Preserve the file and its permissions.
  msg_info "Existing ${ITOP_ENV_FILE} preserved; database password not regenerated"
else
  itop_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$ITOP_CREDS_FILE"
  )
  MARIADB_DB_NAME="$ITOP_DB_NAME" MARIADB_DB_USER="$ITOP_DB_USER" MARIADB_DB_PASS="$itop_db_password" \
    MARIADB_DB_CREDS_FILE="$ITOP_CREDS_FILE" setup_mariadb_db
  itop_grant_tcp_db_user "$itop_db_password"
  chmod 600 "$ITOP_CREDS_FILE"
  itop_seed_env "$itop_db_password"
  unset itop_db_password
  msg_ok "Generated iTop database password into ${ITOP_ENV_FILE} and ${ITOP_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ITOP_ENV_FILE"
chown "itop:itop" "$ITOP_VAR_DIR"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/itop.service
[Unit]
Description=iTop ITSM/CMDB web application (nginx + php-fpm)
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
User=itop
Group=itop
EnvironmentFile=${ITOP_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/itop
WorkingDirectory=/opt/itop
Restart=on-failure
RestartSec=5
UMask=0022

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q itop
systemctl restart itop
msg_ok "Created Service"

msg_info "Waiting for iTop loopback health probe"
if ! itop_wait_for_health; then
  msg_error "iTop did not pass the root probe within 120 seconds on $(itop_config_host):$(itop_config_port). Check: journalctl -u itop"
  exit 1
fi
msg_ok "iTop health probe passed"

case "$(itop_config_host)" in
127.* | localhost)
  msg_info "Note: iTop binds loopback ($(itop_config_host):$(itop_config_port)) in plain HTTP. For LAN or public use set ITOP_HOST/ITOP_PORT in ${ITOP_ENV_FILE}, put a TLS reverse proxy in front (nginx has no TLS listener configured), and restart: systemctl restart itop."
  ;;
*)
  msg_info "Warning: iTop binds $(itop_config_host):$(itop_config_port) in plain HTTP (no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: open the setup wizard at /setup/ (the root redirects there on first start). Enter 127.0.0.1 (not localhost) as the database server, database/user ${ITOP_DB_NAME}, the generated password from ${ITOP_ENV_FILE} or ${ITOP_CREDS_FILE} (mode 0600, never printed), the administrator account, and the Graphviz dot path ${ITOP_GRAPHVIZ_DOT}. After setup run: chmod 400 /opt/itop/var/itop/web/conf/production/config-itop.php (make it writable again only for a setup/upgrade run)."
msg_info "Note: /usr/bin/update swaps the pinned 3.3.0-1 tap package and probes with rollback, but the live web tree at /opt/itop/var/itop/web is preserved; apply the tap formula manual upgrade procedure (replace code preserving conf/, data/, log/, extensions/, env-*/ and .itop-tree-complete, then run the upgrade wizard at /setup/) to update the application code."

motd_ssh
customize
cleanup_lxc
