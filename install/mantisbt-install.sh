#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mantisbt/mantisbt

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MantisBT settings. All values can be preset for unattended installs.
#   MANTISBT_VERSION   Tap package version (default: 2.29.0, the
#                      version pinned by homebrew-tap pkg/packages.json
#                      and its formula). The pin is exact; the
#                      releases-shaped manifest does not support
#                      resolving "latest" (see tap_pkg_install below).
#   MANTISBT_HOST      Listen address written to the env file as
#                      MANTISBT_HOST (default: var_mantisbt_host from
#                      the ct script, else 127.0.0.1, the tap formula
#                      service bind. Set 0.0.0.0 or a LAN address only
#                      behind a TLS reverse proxy: the packaged nginx
#                      serves plain HTTP.)
#   MANTISBT_PORT      Listen port (default: var_mantisbt_port from
#                      the ct script, else 18059, the tap registry
#                      port; upstream has no server/port default).
#   TAP_ARCH           Tap package arch (default: linux-x86_64, the
#                      only arch the standalone pipeline publishes
#                      for this package)
#   TAP_RELEASE_BASE   Tap release base override (default: the
#                      per-package mantisbt-latest rolling release)
# The standalone package is a self-locating launcher plus the MantisBT
# 2.29.0 PHP source tree (with composer-populated vendor/), nginx mime
# types and the packaged config_inc.php.sample. Its relocation rewrites
# the baked nginx/php-fpm paths to "nginx"/"php-fpm" from PATH and
# defaults var/ to the versioned keg; the installer overrides MANTISBT_VAR
# to the stable /opt/mantisbt/var/mantisbt tree so config/uploads survive
# tap updates. The host must provide nginx and PHP 8.1-8.5 php-fpm with
# mysqli/pgsql, mbstring, fileinfo and tokenizer; this installer
# provisions PHP 8.4 via the core setup_php helper and nginx via apt.
# MariaDB runs in this container (core setup_mariadb/setup_mariadb_db,
# database and user "mantisbt", upstream's default mysqli driver). The
# database password and crypto master salt are generated once into the
# mode-0600 site config config_inc.php outside the keg and never
# regenerated over an existing config; the one-time schema install is
# still run through the upstream web installer (/admin/install.php).
MANTISBT_VERSION="${MANTISBT_VERSION:-2.29.0}"
MANTISBT_HOST="${MANTISBT_HOST:-${var_mantisbt_host:-127.0.0.1}}"
MANTISBT_PORT="${MANTISBT_PORT:-${var_mantisbt_port:-18059}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable runtime files outside the versioned tap keg.
MANTISBT_ENV_FILE="/opt/mantisbt/mantisbt.env"
MANTISBT_VAR_DIR="/opt/mantisbt/var/mantisbt"
MANTISBT_CONFIG_FILE="${MANTISBT_VAR_DIR}/config/config_inc.php"
MANTISBT_CONFIG_DIR="${MANTISBT_VAR_DIR}/config"
MANTISBT_DB_CREDS_FILE="/root/mantisbt-db-credentials.txt"
MANTISBT_SAMPLE_CONFIGS=("/opt/mantisbt/current/share/mantisbt/config_inc.php.sample" "/opt/mantisbt/current/libexec/app/config/config_inc.php.sample")
MANTISBT_DEFAULT_HOST="127.0.0.1"
MANTISBT_DEFAULT_PORT="18059"
MANTISBT_DB_NAME="mantisbt"
MANTISBT_DB_USER="mantisbt"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. The MantisBT launcher itself accepts only plain
# host characters, so host names and IPv6 literals are refused here.
mantisbt_host_valid() {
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

mantisbt_port_valid() {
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

# Reads one KEY from the runtime env file without printing secrets.
# Callers pass only the fixed non-secret key names below.
mantisbt_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MANTISBT_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated defaults when unset or malformed.
mantisbt_env_host() {
  local host=""
  if [[ -s "$MANTISBT_ENV_FILE" ]]; then
    host="$(mantisbt_env_value MANTISBT_HOST)"
  fi
  case "$host" in
    '' | *[!A-Za-z0-9.-]*)
      host="$MANTISBT_DEFAULT_HOST"
      ;;
    *)
      # Validated bind characters pass through unchanged.
      ;;
  esac
  printf '%s\n' "$host"
}

mantisbt_env_port() {
  local port=""
  if [[ -s "$MANTISBT_ENV_FILE" ]]; then
    port="$(mantisbt_env_value MANTISBT_PORT)"
  fi
  case "$port" in
    '' | *[!0-9]*)
      port="$MANTISBT_DEFAULT_PORT"
      ;;
    *)
      # All-digit port passes through; the range check below applies.
      ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MANTISBT_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mantisbt_probe_host() {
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

# One bounded probe of the PHP/nginx frontend. Before the one-time web
# installer has created the schema, MantisBT answers with a redirect to
# /admin/install.php, so any normal HTTP response (2xx/3xx) proves the
# launcher, nginx and php-fpm are serving; a 4xx/5xx or transport error
# fails the probe.
mantisbt_probe_once() {
  local probe_url="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
    200 | 301 | 302 | 303 | 307 | 308)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

mantisbt_wait_for_probe() {
  local host port probe_host deadline probe_url
  host="$(mantisbt_env_host)"
  port="$(mantisbt_env_port)"
  probe_host="$(mantisbt_probe_host "$host")"
  case "$probe_host" in
    127.0.0.1)
      probe_url="http://127.0.0.1:${port}/"
      ;;
    *)
      probe_url="${probe_host}:${port}/"
      ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if mantisbt_probe_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Returns 0 when every extension MantisBT's admin/check page requires
# is listed in the PHP module output, otherwise prints the first missing
# module and returns 1. Host PHP is 8.1-8.5 (validated separately).
mantisbt_php_modules_ok() {
  local modules="$1" module
  for module in ctype date hash json mbstring pcre reflection session tokenizer fileinfo mysqli pgsql; do
    if ! printf '%s\n' "$modules" | grep -qx "$module"; then
      printf '%s\n' "$module"
      return 1
    fi
  done
  return 0
}

# Fail closed when the activated launcher still carries an absolute
# nginx or php-fpm path that does not exist here (not relocated), or
# when the tool it expects from PATH is missing.
mantisbt_check_launcher_tools() {
  local launcher="$1" var value
  for var in MANTISBT_NGINX MANTISBT_PHP_FPM; do
    value="$(sed -n "s/^${var}=\"\(.*\)\"$/\1/p" "$launcher" | head -n 1)"
    if [[ -z "$value" ]]; then
      msg_error "MantisBT launcher is missing ${var}; refusing to enable a dead service."
      return 1
    fi
    if [[ "$value" == */* ]]; then
      if [[ ! -x "$value" ]]; then
        msg_error "MantisBT launcher ${var} points at nonexistent executable ${value}; refusing to enable a dead service."
        return 1
      fi
    elif ! command -v "$value" >/dev/null 2>&1; then
      msg_error "MantisBT launcher ${var} executable '${value}' is not on PATH; refusing to enable a dead service."
      return 1
    fi
  done
  return 0
}

# Seed the runtime env file once with validated bind settings. Existing
# file is preserved (operator edits, including a public bind) and never
# overwritten on reinstall.
mantisbt_seed_env_file() {
  if [[ -s "$MANTISBT_ENV_FILE" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$MANTISBT_ENV_FILE")"
  (
    umask 077
    {
      printf '# MantisBT launcher environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart mantisbt\n'
      printf '# MANTISBT_VAR keeps config and uploads outside the versioned tap keg.\n'
      printf 'MANTISBT_HOST=%s\n' "$MANTISBT_HOST"
      printf 'MANTISBT_PORT=%s\n' "$MANTISBT_PORT"
      printf 'MANTISBT_VAR=%s\n' "$MANTISBT_VAR_DIR"
    } >"$MANTISBT_ENV_FILE"
  )
  chmod 600 "$MANTISBT_ENV_FILE"
}

# Patch the seeded copy of the packaged sample (or builtin fallback)
# with the generated database password and crypto salt. Values reaching
# sed are validated or hex-generated, so none contains the | delimiter,
# an &, or a backslash.
mantisbt_patch_config() {
  local db_password="$1" crypto_salt="$2"
  sed -i \
    -e "s|^\$g_hostname[[:space:]]*=.*|\$g_hostname      = 'localhost';|" \
    -e "s|^\$g_db_username[[:space:]]*=.*|\$g_db_username   = '${MANTISBT_DB_USER}';|" \
    -e "s|^\$g_db_password[[:space:]]*=.*|\$g_db_password   = '${db_password}';|" \
    -e "s|^\$g_database_name[[:space:]]*=.*|\$g_database_name = '${MANTISBT_DB_NAME}';|" \
    -e "s|^\$g_db_type[[:space:]]*=.*|\$g_db_type       = 'mysqli';|" \
    -e "s|^\$g_crypto_master_salt[[:space:]]*=.*|\$g_crypto_master_salt = '${crypto_salt}';|" \
    "$MANTISBT_CONFIG_FILE"
}

# Seed the editable site config once, outside the versioned keg. Prefers
# the packaged sample from the tap keg (share/mantisbt is the pristine
# pkgshare sample; libexec/app/config ships the upstream source sample);
# falls back to a builtin template matching the sample when neither
# ships. An existing config is preserved and never overwritten.
mantisbt_seed_config() {
  local db_password="$1" crypto_salt="$2" sample="" candidate
  if [[ -s "$MANTISBT_CONFIG_FILE" ]]; then
    return 0
  fi
  mkdir -p "$MANTISBT_CONFIG_DIR" "$MANTISBT_VAR_DIR/uploads" \
    "$MANTISBT_VAR_DIR/run/php-fpm" "$MANTISBT_VAR_DIR/run/nginx/logs"
  for candidate in "${MANTISBT_SAMPLE_CONFIGS[@]}"; do
    if [[ -s "$candidate" ]]; then
      sample="$candidate"
      break
    fi
  done
  (
    umask 077
    if [[ -n "$sample" ]]; then
      cp "$sample" "$MANTISBT_CONFIG_FILE"
    else
      cat >"$MANTISBT_CONFIG_FILE" <<'EOF'
<?php
# MantisBT site configuration seeded by the ProxmoxVE installer from the
# packaged sample; edit database credentials, crypto salt and public URL.
$g_hostname      = 'localhost';
$g_db_username   = 'mantisdbuser';
$g_db_password   = '';
$g_database_name = 'bugtracker';
$g_db_type       = 'mysqli';
$g_crypto_master_salt = '';
$g_allow_signup = ON;
$g_allow_anonymous_login = OFF;
$g_anonymous_account = '';
EOF
    fi
  )
  mantisbt_patch_config "$db_password" "$crypto_salt"
  chmod 600 "$MANTISBT_CONFIG_FILE"
}

if ! mantisbt_port_valid MANTISBT_PORT "$MANTISBT_PORT"; then
  exit 1
fi
if ! mantisbt_host_valid "$MANTISBT_HOST"; then
  msg_error "Invalid MANTISBT_HOST value: $MANTISBT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$MANTISBT_VERSION" == "latest" || ! "$MANTISBT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MANTISBT_VERSION" == *".."* ]]; then
  msg_error "Invalid MANTISBT_VERSION value: $MANTISBT_VERSION (expected an exact version such as 2.29.0)"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  openssl \
  zstd
# The standalone launcher spawns nginx and php-fpm itself on the tap
# port; stop the distro defaults so they do not hold port 80 / a spare
# FPM pool.
systemctl disable --now nginx 2>/dev/null || true
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.4 and required extensions"
PHP_VERSION="8.4"
PHP_FPM="YES"
setup_php
systemctl disable --now "php${PHP_VERSION}-fpm" 2>/dev/null || true
php_version="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null || true)"
case "$php_version" in
  8.1 | 8.2 | 8.3 | 8.4 | 8.5)
    # MantisBT 2.29.0 requires PHP >= 8.1.0 and supports up to 8.5.
    ;;
  *)
    msg_error "MantisBT requires PHP 8.1-8.5 (found: ${php_version:-none})"
    exit 1
    ;;
esac
php_modules="$(php -m 2>/dev/null || true)"
if ! missing_php_module="$(mantisbt_php_modules_ok "$php_modules")"; then
  msg_error "MantisBT requires PHP extensions ctype, date, hash, json, mbstring, pcre, reflection, session, tokenizer, fileinfo, mysqli and pgsql (missing: ${missing_php_module})"
  exit 1
fi
# The packaged launcher invokes "php-fpm" from PATH (relocation rewrites
# the keg path to the bare name); Debian/Sury installs version-suffixed
# binaries, so link the detected one into /usr/local/bin when needed.
if ! command -v php-fpm >/dev/null 2>&1; then
  for candidate in php-fpm8.5 php-fpm8.4 php-fpm8.3 php-fpm8.2 php-fpm8.1; do
    if command -v "$candidate" >/dev/null 2>&1; then
      ln -sf "$(command -v "$candidate")" /usr/local/bin/php-fpm
      break
    elif [[ -x "/usr/sbin/${candidate}" ]]; then
      ln -sf "/usr/sbin/${candidate}" /usr/local/bin/php-fpm
      break
    fi
  done
fi
if ! command -v php-fpm >/dev/null 2>&1; then
  msg_error "php-fpm binary not found on PATH; the MantisBT launcher requires it."
  exit 1
fi
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx binary not found on PATH; the MantisBT launcher requires it."
  exit 1
fi
unset php_modules missing_php_module
msg_ok "Installed PHP ${php_version} with required extensions"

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
# releases (mantisbt-latest / mantisbt-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the mantisbt standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mantisbt-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing MantisBT from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"2.29.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install mantisbt "$MANTISBT_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of mantisbt failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=mantisbt); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/mantisbt/current/bin/mantisbt ]]; then
  msg_error "Tap package activated but /opt/mantisbt/current/bin/mantisbt is missing or not executable."
  exit 1
fi
mantisbt_launcher="$(readlink -f /opt/mantisbt/current/bin/mantisbt)"
if ! mantisbt_check_launcher_tools "$mantisbt_launcher"; then
  exit 1
fi
unset mantisbt_launcher
ln -sf /opt/mantisbt/current/bin/mantisbt /usr/local/bin/mantisbt
msg_ok "Installed MantisBT from the tap ($(mantisbt --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding MantisBT runtime env, site config and MariaDB database"
mantisbt_seed_env_file
if [[ -s "$MANTISBT_CONFIG_FILE" ]]; then
  # Never regenerate secrets over an existing config: the running app
  # and MariaDB agree on the stored password, and a new crypto salt
  # invalidates data encrypted with the old one.
  msg_info "Existing ${MANTISBT_CONFIG_FILE} preserved; database password and crypto salt not regenerated"
else
  mantisbt_db_password="$(openssl rand -hex 32)"
  mantisbt_crypto_salt="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$MANTISBT_DB_CREDS_FILE"
  )
  MARIADB_DB_NAME="$MANTISBT_DB_NAME" MARIADB_DB_USER="$MANTISBT_DB_USER" \
    MARIADB_DB_PASS="$mantisbt_db_password" MARIADB_DB_CREDS_FILE="$MANTISBT_DB_CREDS_FILE" \
    setup_mariadb_db
  chmod 600 "$MANTISBT_DB_CREDS_FILE"
  mantisbt_seed_config "$mantisbt_db_password" "$mantisbt_crypto_salt"
  unset mantisbt_db_password mantisbt_crypto_salt
  msg_ok "Generated MantisBT database password and crypto salt into the mode-0600 config (never printed)"
fi
chmod 600 "$MANTISBT_ENV_FILE"
chmod 600 "$MANTISBT_CONFIG_FILE"
msg_ok "Seeded MantisBT runtime env and site config"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/mantisbt.service
[Unit]
Description=MantisBT bug tracker (nginx + PHP-FPM via standalone launcher)
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
EnvironmentFile=${MANTISBT_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/mantisbt
WorkingDirectory=/opt/mantisbt
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q mantisbt
systemctl restart mantisbt
msg_ok "Created Service"

msg_info "Waiting for MantisBT frontend probe"
if ! mantisbt_wait_for_probe; then
  msg_error "MantisBT did not answer the frontend probe within 120 seconds on $(mantisbt_env_host):$(mantisbt_env_port). Check: journalctl -u mantisbt"
  exit 1
fi
msg_ok "MantisBT frontend probe passed"

case "$(mantisbt_env_host)" in
  127.* | localhost)
    msg_info "Note: MantisBT binds loopback ($(mantisbt_env_host):$(mantisbt_env_port)) in plain HTTP. For LAN or public use set MANTISBT_HOST/MANTISBT_PORT in ${MANTISBT_ENV_FILE}, put a TLS reverse proxy in front (the packaged nginx has no TLS listener configured), set \$g_path in ${MANTISBT_CONFIG_FILE} to the public URL, and restart: systemctl restart mantisbt."
    ;;
  *)
    msg_info "Warning: MantisBT binds $(mantisbt_env_host):$(mantisbt_env_port) in plain HTTP (the packaged nginx has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
    ;;
esac
msg_info "Note: MariaDB runs in this container (database and user ${MANTISBT_DB_NAME}); the generated database password and crypto master salt live only in ${MANTISBT_CONFIG_FILE} and /root/mantisbt-db-credentials.txt (both mode 0600, root only) and are never printed."
msg_info "Note: one-time schema setup: open /admin/check/index.php, then run /admin/install.php and click Install/Upgrade. It creates the default administrator account with password root -- change it immediately. Afterwards remove /opt/mantisbt/current/libexec/app/admin (or block /admin/ at your reverse proxy); a tap update restores it, so repeat after every upgrade."
msg_info "Note: updates via /usr/bin/update swap the exact pinned tap version 2.29.0 (mantisbt-latest release must be published first; tap_pkg_update latest fails closed on the releases-shaped manifest) and roll back if restart or the frontend probe fails."

motd_ssh
customize
cleanup_lxc
