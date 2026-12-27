#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MISP/MISP

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

MISP_REPO="MISP/MISP"
MISP_VERSION="${MISP_VERSION:-latest}"
MISP_HOST="${MISP_HOST:-${var_misp_host:-127.0.0.1}}"
MISP_PORT="${MISP_PORT:-${var_misp_port:-18141}}"
MISP_BASE_URL="${MISP_BASE_URL:-${var_misp_base_url:-}}"
MISP_ENV_FILE="/opt/misp/misp.env"
MISP_HOME_DIR="/opt/misp/var/misp"
MISP_SRC_DIR="/opt/misp/src"
MISP_SHARE_DIR="/opt/misp/share/misp"
MISP_CONFIG_HELPER="/opt/misp/misp-config.php"
MISP_ROUTER_FILE="/opt/misp/misp-router.php"
MISP_VERSION_FILE="/opt/misp/version"
MISP_SQL_FILE="${MISP_SHARE_DIR}/POSTGRESQL.sql"
MISP_CREDS_FILE="/root/misp-credentials.txt"
MISP_ADMIN_STATE_FILE="/opt/misp/.admin-init-state"
MISP_ADMIN_PASSWORD_FILE="/opt/misp/.admin-init-password"
MISP_ADMIN_AUTHKEY_FILE="/opt/misp/.admin-init-authkey"

# Preserve operator recovery files created by the previous installer layout.
if [[ ! -f "$MISP_ADMIN_PASSWORD_FILE" && -f /opt/misp/.admin-password ]]; then
  mv -f /opt/misp/.admin-password "$MISP_ADMIN_PASSWORD_FILE" || exit 1
  chmod 600 "$MISP_ADMIN_PASSWORD_FILE"
fi
if [[ ! -f "$MISP_ADMIN_AUTHKEY_FILE" && -f /opt/misp/.admin-authkey ]]; then
  mv -f /opt/misp/.admin-authkey "$MISP_ADMIN_AUTHKEY_FILE" || exit 1
  chmod 600 "$MISP_ADMIN_AUTHKEY_FILE"
fi

misp_bind_valid() {
  local host="$1" o1 o2 o3 o4 oct
  [[ "$host" == "localhost" ]] && return 0
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for oct in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$oct > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

if ! misp_bind_valid "$MISP_HOST"; then
  msg_error "Invalid MISP_HOST value: $MISP_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ ! "$MISP_PORT" =~ ^[0-9]{1,5}$ ]]; then
  msg_error "Invalid MISP_PORT value: $MISP_PORT (expected integer 1-65535)"
  exit 1
fi
MISP_PORT=$((10#$MISP_PORT))
if ((MISP_PORT < 1 || MISP_PORT > 65535)); then
  msg_error "MISP_PORT out of range (1-65535): $MISP_PORT"
  exit 1
fi
if [[ "$MISP_VERSION" != "latest" && (! "$MISP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MISP_VERSION" == *".."*) ]]; then
  msg_error "Invalid MISP_VERSION value: $MISP_VERSION"
  exit 1
fi
if [[ -z "$MISP_BASE_URL" ]]; then
  MISP_BASE_URL="http://127.0.0.1:${MISP_PORT}"
fi

misp_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MISP_ENV_FILE" 2>/dev/null | tail -n 1
}

misp_config_host() {
  local host=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    host="$(misp_env_value MISP_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

misp_config_port() {
  local port=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    port="$(misp_env_value MISP_PORT)"
  fi
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    printf '%s\n' "$MISP_PORT"
    return 0
  fi
  port=$((10#$port))
  if ((port < 1 || port > 65535)); then
    port="$MISP_PORT"
  fi
  printf '%s\n' "$port"
}

misp_wait_for_login() {
  local host port deadline probe_url code
  host="$(misp_config_host)"
  port="$(misp_config_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_url="http://127.0.0.1:${port}/users/login"
    ;;
  *)
    probe_url="${host}:${port}/users/login"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    200 | 301 | 302 | 303)
      return 0
      ;;
    *) ;;
    esac
    sleep 3
  done
  return 1
}

misp_with_env() {
  (
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
      key="${line%%=*}"
      val="${line#*=}"
      if [[ ${#val} -ge 2 && "${val:0:1}" == "'" && "${val: -1}" == "'" ]]; then
        val="${val:1:${#val}-2}"
      elif [[ ${#val} -ge 2 && "${val:0:1}" == '"' && "${val: -1}" == '"' ]]; then
        val="${val:1:${#val}-2}"
      fi
      [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && export "$key=$val"
    done <"$MISP_ENV_FILE"
    "$@"
  )
}

misp_psql() {
  local db_pass
  db_pass="$(misp_env_value MISP_DB_PASSWORD)"
  PGPASSWORD="$db_pass" psql -h 127.0.0.1 -p 5432 -U misp -d misp "$@"
}

misp_write_runtime_files() {
  local src_dir="$1" config_helper="$2" router_file="$3" launcher_path="$4" home_default="$5" version="$6"
  cat >"$config_helper" <<'PHP'
<?php
// Renders app/Config/database.php from the MISP_DB_* environment.
$driver = strtolower(getenv('MISP_DB_DRIVER') ?: 'postgresql');
if (in_array($driver, ['postgres', 'postgresql', 'pgsql'], true)) {
    $datasource = 'Database/PostgresObserverExtended';
    $defaultPort = 5432;
    $encoding = 'utf8';
    $extra = "        'schema' => 'public',\n";
} elseif (in_array($driver, ['mysql', 'mariadb'], true)) {
    $datasource = 'Database/MysqlObserverExtended';
    $defaultPort = 3306;
    $encoding = 'utf8mb4 COLLATE utf8mb4_unicode_ci';
    $extra = '';
} else {
    fwrite(STDERR, "misp: unsupported MISP_DB_DRIVER '{$driver}' (use postgresql or mariadb)\n");
    exit (1);
}
$host = getenv('MISP_DB_HOST') ?: '127.0.0.1';
$portEnv = getenv('MISP_DB_PORT');
$port = ($portEnv === false || $portEnv === '') ? (string) $defaultPort : $portEnv;
$name = getenv('MISP_DB_NAME') ?: 'misp';
$user = getenv('MISP_DB_USER') ?: 'misp';
$password = getenv('MISP_DB_PASSWORD');
if ($password === false || $password === '') {
    fwrite(STDERR, "misp: MISP_DB_PASSWORD is required to render app/Config/database.php\n");
    exit (1);
}
if (!ctype_digit($port) || (int) $port < 1 || (int) $port > 65535) {
    fwrite(STDERR, "misp: MISP_DB_PORT must be a port number 1-65535\n");
    exit (1);
}
$q = function ($value) {
    return "'" . str_replace(["\\", "'"], ["\\\\", "\\'"], (string) $value) . "'";
};
echo "<?php\n";
echo "class DATABASE_CONFIG\n{\n";
echo "    public \$default = array(\n";
echo "        'datasource' => " . $q($datasource) . ",\n";
echo "        'persistent' => false,\n";
echo "        'host' => " . $q($host) . ",\n";
echo "        'login' => " . $q($user) . ",\n";
echo "        'port' => " . (int) $port . ",\n";
echo "        'password' => " . $q($password) . ",\n";
echo "        'database' => " . $q($name) . ",\n";
echo "        'prefix' => '',\n";
echo "        'encoding' => " . $q($encoding) . ",\n";
echo $extra;
echo "        'flags' => array(\n";
echo "            PDO::ATTR_STRINGIFY_FETCHES => true,\n";
echo "        ),\n";
echo "    );\n";
echo "}\n";
PHP

  cat >"$router_file" <<'PHP'
<?php
// PHP built-in server router for CakePHP webroot.
$docroot = $_SERVER['DOCUMENT_ROOT'];
$path = urldecode(parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH) ?: '/');
if (strpos($path, "\0") !== false || preg_match('#(^|/)\.\.(/|$)#', $path)) {
    http_response_code(400);
    exit;
}
if ($path !== '/' && is_file($docroot . $path)) {
    return false;
}
$_SERVER['SCRIPT_FILENAME'] = $docroot . '/index.php';
$_SERVER['SCRIPT_NAME'] = '/index.php';
$_SERVER['PHP_SELF'] = '/index.php';
require $docroot . '/index.php';
PHP

  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

MISP_VERSION="__VERSION__"
MISP_SRC_ROOT="__SRC_DIR__"
MISP_SRC="$MISP_SRC_ROOT/app"
MISP_CONFIG_HELPER="__CONFIG_HELPER__"
MISP_ROUTER="__ROUTER_FILE__"
MISP_VAR_DEFAULT="__HOME_DEFAULT__"
MISP_PHP="${MISP_PHP:-php}"

misp_usage() {
  cat <<'USAGE'
Usage: misp [setup|migrate|cake <args...>|serve|--help|--version]

  (no command) / serve  deploy/refresh app under MISP_HOME and run PHP HTTP server
  setup                 deploy/refresh app and render Config/*.php
  migrate               run cake Admin runUpdates
  cake <args...>        run a CakePHP console command
USAGE
}

misp_fail() {
  printf 'misp: error: %s\n' "$*" >&2
  exit 1
}

misp_install_file() {
  local mode="$1" src="$2" dest="$3"
  if [[ -d "$dest" ]]; then
    misp_fail "cannot install $dest: destination is a directory"
  fi
  install -m "$mode" -T -- "$src" "$dest" || misp_fail "failed to install $dest"
}

misp_require_php() {
  if [[ "$MISP_PHP" == */* ]]; then
    [[ -x "$MISP_PHP" ]] || MISP_PHP="$(command -v php || true)"
  else
    MISP_PHP="$(command -v "$MISP_PHP" || true)"
  fi
  if [[ -z "$MISP_PHP" || ! -x "$MISP_PHP" ]]; then
    misp_fail "PHP CLI not found on PATH."
  fi
  local version major minor
  version="$("$MISP_PHP" -r 'echo PHP_VERSION;' 2>/dev/null || true)"
  major="${version%%.*}"
  minor="${version#*.}"
  minor="${minor%%.*}"
  if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]] || ((major != 8 || minor < 3 || minor > 5)); then
    misp_fail "PHP 8.3-8.5 is required (found ${version:-none})."
  fi
}

misp_setup_locked() {
  local home="$1"
  local app="$home/app"
  local marker="$app/.misp-version"
  local build_marker="$MISP_VERSION"
  if [[ ! -f "$marker" || "$(cat -- "$marker")" != "$build_marker" ]]; then
    mkdir -p -- "$app"
    cp -R -- "$MISP_SRC/." "$app/"
    printf '%s\n' "$build_marker" >"$marker"
  fi
  local meta
  for meta in VERSION.json describeTypes.json db_schema.json; do
    if [[ -f "$MISP_SRC_ROOT/$meta" ]]; then
      misp_install_file 0644 "$MISP_SRC_ROOT/$meta" "$home/$meta"
    fi
  done
  local cfg="$app/Config"
  if [[ ! -f "$cfg/bootstrap.php" ]]; then
    misp_install_file 0644 "$cfg/bootstrap.default.php" "$cfg/bootstrap.php"
  fi
  if [[ ! -f "$cfg/core.php" ]]; then
    misp_install_file 0644 "$cfg/core.default.php" "$cfg/core.php"
  fi
  if [[ ! -f "$cfg/config.php" ]]; then
    misp_install_file 0600 "$cfg/config.default.php" "$cfg/config.php"
  fi
  if [[ ! -f "$cfg/database.php" ]]; then
    [[ -d "$cfg/database.php" ]] && misp_fail "$cfg/database.php is a directory"
    umask 077
    local tmp_db="$cfg/.database.php.$$"
    if ! "$MISP_PHP" "$MISP_CONFIG_HELPER" >"$tmp_db"; then
      rm -f -- "$tmp_db"
      misp_fail "database configuration failed: MISP_DB_PASSWORD is required."
    fi
    chmod 0600 -- "$tmp_db"
    mv -f -T -- "$tmp_db" "$cfg/database.php" || {
      rm -f -- "$tmp_db"
      misp_fail "failed to write $cfg/database.php"
    }
  fi
  mkdir -p -- "$app/tmp/cache/models" "$app/tmp/cache/persistent" "$app/tmp/cache/views" \
              "$app/tmp/logs" "$app/tmp/sessions" "$app/tmp/php"
  chmod 700 -- "$app/tmp/sessions"
  chmod 600 -- "$cfg/database.php" "$cfg/config.php" 2>/dev/null || true
}

misp_setup() {
  misp_require_php
  local home="${MISP_HOME:-$MISP_VAR_DEFAULT}"
  [[ "$home" == /* ]] || misp_fail "MISP_HOME must be an absolute path"
  mkdir -p -- "$home"
  chmod 700 -- "$home"
  local lock_file="$home/.misp-setup.lock"
  [[ -d "$lock_file" ]] && misp_fail "lock path is a directory: $lock_file"
  (
    exec 9>"$lock_file"
    flock -x 9 || misp_fail "cannot acquire setup lock $lock_file"
    misp_setup_locked "$home"
  )
}

misp_export_runtime_env() {
  local app="$1"
  export MISP_SETTING_MISP__osuser="${MISP_SETTING_MISP__osuser:-$(id -un)}"
  export MISP_SETTING_MISP__background_jobs="${MISP_SETTING_MISP__background_jobs:-false}"
  export MISP_SETTING_MISP__tmpdir="${MISP_SETTING_MISP__tmpdir:-$app/tmp}"
}

misp_exec_cake() {
  local app="$1"
  shift
  misp_export_runtime_env "$app"
  exec "$MISP_PHP" -d memory_limit=2048M -d error_reporting="E_ALL & ~E_DEPRECATED" \
    -q "$app/Console/cake.php" -working "$app" "$@"
}

case "${1:-}" in
  -h|--help)
    misp_usage
    exit 0
    ;;
  --version)
    printf 'misp %s (upstream MISP/MISP %s)\n' "$MISP_VERSION" "$MISP_VERSION"
    exit 0
    ;;
  setup)
    shift
    [[ $# -eq 0 ]] || misp_fail "setup takes no arguments"
    misp_setup
    printf 'misp: app deployed under %s/app\n' "${MISP_HOME:-$MISP_VAR_DEFAULT}"
    ;;
  migrate)
    shift
    misp_setup
    misp_exec_cake "${MISP_HOME:-$MISP_VAR_DEFAULT}/app" Admin runUpdates "$@"
    ;;
  cake)
    shift
    [[ $# -gt 0 ]] || misp_fail "cake requires a console command"
    misp_setup
    misp_exec_cake "${MISP_HOME:-$MISP_VAR_DEFAULT}/app" "$@"
    ;;
  ""|serve)
    [[ "${1:-}" == "serve" ]] && shift
    [[ $# -eq 0 ]] || misp_fail "serve takes no arguments"
    misp_setup
    app="${MISP_HOME:-$MISP_VAR_DEFAULT}/app"
    host="${MISP_HOST:-127.0.0.1}"
    port_raw="${MISP_PORT:-18141}"
    port="$port_raw"
    [[ "$host" =~ ^[A-Za-z0-9.:-]+$ ]] || misp_fail "invalid MISP_HOST '$host'"
    [[ "$port" =~ ^0*([0-9]+)$ ]] || misp_fail "invalid MISP_PORT '$port_raw'"
    port="${BASH_REMATCH[1]}"
    if [[ ${#port} -gt 5 ]] || ((10#$port < 1 || 10#$port > 65535)); then
      misp_fail "invalid MISP_PORT '$port_raw'"
    fi
    misp_export_runtime_env "$app"
    exec "$MISP_PHP" -d upload_max_filesize=50M -d post_max_size=50M \
      -d max_execution_time=300 -d max_input_time=300 -d memory_limit=2048M \
      -d error_reporting="E_ALL & ~E_DEPRECATED" -d display_errors=0 \
      -d log_errors=1 -d session.save_path="$app/tmp/sessions" \
      -S "${host}:${port}" -t "$app/webroot" "$MISP_ROUTER"
    ;;
  *)
    misp_usage >&2
    misp_fail "unknown command: $1"
    ;;
esac
EOS
  sed -i \
    -e "s|__VERSION__|${version}|g" \
    -e "s|__SRC_DIR__|${src_dir}|g" \
    -e "s|__CONFIG_HELPER__|${config_helper}|g" \
    -e "s|__ROUTER_FILE__|${router_file}|g" \
    -e "s|__HOME_DEFAULT__|${home_default}|g" \
    "$launcher_path"
  chmod 755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  redis-server \
  unzip
systemctl enable -q --now redis-server
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.3 and extensions"
PHP_VERSION="8.3" PHP_FPM="NO" PHP_APACHE="NO" \
  PHP_MODULE="redis,pgsql,bcmath,gnupg" \
  setup_php
# setup_php already installed php8.3-redis/php8.3-pgsql for the pinned 8.3
# series. Unversioned php-redis/php-pgsql now resolve via the Sury repo to
# the default series (8.6), whose packages are not installable alongside
# the pinned 8.3 CLI (apt exit 100). Pin the versioned packages instead;
# they are idempotent no-ops when setup_php succeeded.
$STD apt install -y php8.3-redis php8.3-pgsql
setup_composer
php_ver="$(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
case "$php_ver" in
8.3.* | 8.4.* | 8.5.*) ;;
*)
  msg_error "MISP requires PHP 8.3-8.5 (found: ${php_ver:-none})"
  exit 1
  ;;
esac
msg_ok "Installed PHP ${php_ver} with required extensions"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Cloning and building MISP from GitHub"
if [[ "$MISP_VERSION" == "latest" ]]; then
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${MISP_REPO}/tags?per_page=30")"
  latest_tag="$(jq -r '.[].name // empty' <<<"$tags_json" \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V \
    | tail -n 1)"
  MISP_VERSION="${latest_tag#v}"
fi
if [[ -z "$MISP_VERSION" ]]; then
  msg_error "Failed to resolve latest MISP release tag from GitHub."
  exit 1
fi

build_work="$(mktemp -d)"
repo_dir="${build_work}/repo"
if ! git clone --branch "v${MISP_VERSION}" --depth 1 --recurse-submodules --shallow-submodules \
  "https://github.com/${MISP_REPO}.git" "$repo_dir"; then
  rm -rf "$build_work"
  msg_error "Failed to clone MISP v${MISP_VERSION}."
  exit 1
fi

if [[ -f "${repo_dir}/app/composer.phar" ]]; then
  (
    cd "${repo_dir}/app"
    HOME="$build_work" COMPOSER_HOME="${build_work}/.composer" COMPOSER_ALLOW_SUPERUSER=1 \
      php composer.phar install --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-progress
  )
else
  (
    cd "${repo_dir}/app"
    HOME="$build_work" COMPOSER_HOME="${build_work}/.composer" COMPOSER_ALLOW_SUPERUSER=1 \
      composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-progress
  )
fi
if [[ ! -f "${repo_dir}/app/Vendor/autoload.php" || ! -f "${repo_dir}/app/Lib/cakephp/lib/Cake/bootstrap.php" ]]; then
  rm -rf "$build_work"
  msg_error "MISP build incomplete (missing app/Vendor/autoload.php or CakePHP submodule)."
  exit 1
fi

rm -rf "${repo_dir}/app/Test" "${repo_dir}/app/composer.phar" "$MISP_SRC_DIR" "$MISP_SHARE_DIR"
mkdir -p "$MISP_SRC_DIR" "$MISP_SHARE_DIR"
cp -a "${repo_dir}/app" "${MISP_SRC_DIR}/app"
[[ -d "${repo_dir}/PyMISP" ]] && cp -a "${repo_dir}/PyMISP" "${MISP_SRC_DIR}/PyMISP"
for meta_file in VERSION.json describeTypes.json db_schema.json; do
  [[ -f "${repo_dir}/${meta_file}" ]] && cp -a "${repo_dir}/${meta_file}" "${MISP_SRC_DIR}/${meta_file}"
done
for meta_file in INSTALL/POSTGRESQL.sql INSTALL/MARIADB.sql INSTALL/MYSQL.sql requirements.txt VERSION.json LICENSE; do
  [[ -f "${repo_dir}/${meta_file}" ]] && cp -a "${repo_dir}/${meta_file}" "${MISP_SHARE_DIR}/"
done
rm -rf "$build_work"
chmod -R a+rX "$MISP_SRC_DIR" "$MISP_SHARE_DIR"

misp_write_runtime_files "$MISP_SRC_DIR" "$MISP_CONFIG_HELPER" "$MISP_ROUTER_FILE" /usr/local/bin/misp "$MISP_HOME_DIR" "$MISP_VERSION"
printf '%s\n' "$MISP_VERSION" >"$MISP_VERSION_FILE"
msg_ok "Installed MISP ${MISP_VERSION} ($(misp --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding MISP runtime environment and PostgreSQL database"
mkdir -p "$(dirname "$MISP_ENV_FILE")" "$MISP_HOME_DIR"
if [[ -s "$MISP_ENV_FILE" ]]; then
  msg_info "Existing ${MISP_ENV_FILE} preserved; secrets not regenerated"
  misp_admin_stage="complete"
  if [[ -s "$MISP_ADMIN_STATE_FILE" ]]; then
    misp_admin_stage="$(head -n 1 "$MISP_ADMIN_STATE_FILE" 2>/dev/null || echo complete)"
  fi
else
  misp_db_password="$(openssl rand -hex 32)"
  misp_security_salt="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$MISP_CREDS_FILE"
  )
  PG_DB_NAME="misp" PG_DB_USER="misp" PG_DB_PASS="$misp_db_password" PG_DB_CREDS_FILE="$MISP_CREDS_FILE" setup_postgresql_db
  chmod 600 "$MISP_CREDS_FILE"
  (
    umask 077
    {
      printf '# MISP runtime environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart misp\n'
      printf 'MISP_DB_DRIVER=postgresql\n'
      printf 'MISP_DB_HOST=127.0.0.1\n'
      printf 'MISP_DB_PORT=5432\n'
      printf 'MISP_DB_NAME=misp\n'
      printf 'MISP_DB_USER=misp\n'
      printf 'MISP_DB_PASSWORD=%s\n' "$misp_db_password"
      printf 'MISP_HOST=%s\n' "$MISP_HOST"
      printf 'MISP_PORT=%s\n' "$MISP_PORT"
      printf 'MISP_HOME=%s\n' "$MISP_HOME_DIR"
      printf 'MISP_SETTING_MISP__baseurl=%s\n' "$MISP_BASE_URL"
      printf 'MISP_SETTING_MISP__background_jobs=false\n'
      printf 'MISP_SETTING_Security__salt=%s\n' "$misp_security_salt"
    } >"$MISP_ENV_FILE"
  )
  chmod 600 "$MISP_ENV_FILE"
  unset misp_db_password misp_security_salt
  (
    umask 077
    printf 'pending\n' >"$MISP_ADMIN_STATE_FILE"
  )
  misp_admin_stage="pending"
  msg_ok "Generated MISP secrets into ${MISP_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$MISP_ENV_FILE"

table_count="$(misp_psql -tAc "SELECT count(*) FROM information_schema.tables WHERE table_schema='public';" 2>/dev/null || echo 0)"
case "${table_count:-0}" in
0)
  msg_info "Importing MISP PostgreSQL schema baseline (${MISP_SQL_FILE})"
  if [[ ! -s "$MISP_SQL_FILE" ]]; then
    msg_error "Missing PostgreSQL baseline SQL at ${MISP_SQL_FILE}."
    exit 1
  fi
  if ! misp_psql -v ON_ERROR_STOP=1 -f "$MISP_SQL_FILE" >/dev/null; then
    msg_error "Importing ${MISP_SQL_FILE} failed; check: journalctl -u postgresql"
    exit 1
  fi
  msg_ok "Imported PostgreSQL schema baseline"
  ;;
*)
  msg_info "MISP schema tables already present (${table_count} tables); skipping baseline import"
  ;;
esac

msg_info "Deploying MISP application layout and running migrations"
if ! misp_with_env /usr/local/bin/misp setup; then
  msg_error "MISP setup failed. Check ${MISP_ENV_FILE} and retry."
  exit 1
fi
if ! misp_with_env /usr/local/bin/misp migrate; then
  msg_error "MISP migrations (cake Admin runUpdates) failed."
  exit 1
fi
msg_ok "MISP application deployed and database migrations applied"

if [[ "$misp_admin_stage" != "complete" ]]; then
  msg_info "Initializing MISP admin account"
  misp_admin_password=""
  if [[ -s "$MISP_ADMIN_PASSWORD_FILE" ]]; then
    misp_admin_password="$(head -n 1 "$MISP_ADMIN_PASSWORD_FILE" 2>/dev/null || true)"
  fi
  if [[ -z "$misp_admin_password" ]]; then
    misp_admin_password="$(openssl rand -hex 24)"
    (
      umask 077
      printf '%s\n' "${misp_admin_password}" >"$MISP_ADMIN_PASSWORD_FILE"
    )
  fi
  chmod 600 "$MISP_ADMIN_PASSWORD_FILE"

  if [[ "$misp_admin_stage" == "pending" ]]; then
    misp_init_output=""
    if ! misp_init_output="$(misp_with_env /usr/local/bin/misp cake User init 2>/dev/null)"; then
      msg_error "MISP User init failed; the admin account was not created."
      exit 1
    fi
    misp_admin_authkey=""
    case "$misp_init_output" in
    *[!A-Za-z0-9]* | '')
      misp_admin_authkey=""
      ;;
    *)
      if [[ ${#misp_init_output} -eq 40 ]]; then
        misp_admin_authkey="$misp_init_output"
      fi
      ;;
    esac
    unset misp_init_output
    (
      umask 077
      if [[ -n "$misp_admin_authkey" ]]; then
        printf '%s\n' "$misp_admin_authkey" >"$MISP_ADMIN_AUTHKEY_FILE"
      else
        rm -f "$MISP_ADMIN_AUTHKEY_FILE"
      fi
      printf 'user_initialized\n' >"$MISP_ADMIN_STATE_FILE"
    )
    unset misp_admin_authkey
    misp_admin_stage="user_initialized"
  fi

  if [[ "$misp_admin_stage" == "user_initialized" ]]; then
    if ! misp_with_env /usr/local/bin/misp cake User change_pw admin@admin.test "$misp_admin_password" >/dev/null 2>&1; then
      msg_error "Setting the initial MISP admin password failed."
      exit 1
    fi
    (
      umask 077
      printf 'password_changed\n' >"$MISP_ADMIN_STATE_FILE"
    )
    misp_admin_stage="password_changed"
  fi

  misp_admin_authkey=""
  if [[ -s "$MISP_ADMIN_AUTHKEY_FILE" ]]; then
    misp_admin_authkey="$(head -n 1 "$MISP_ADMIN_AUTHKEY_FILE" 2>/dev/null || true)"
  fi
  if ! (
    umask 077
    tmp_creds="$(mktemp "${MISP_CREDS_FILE}.XXXXXX")" || exit 1
    trap 'rm -f "$tmp_creds"' EXIT
    chmod 600 "$tmp_creds"
    if [[ -f "$MISP_CREDS_FILE" ]]; then
      sed '/^# MISP operator credentials (generated at install time, mode 0600)\.$/,$d' \
        "$MISP_CREDS_FILE" >"$tmp_creds" || exit 1
    fi
    {
      printf '# MISP operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The live database password and runtime settings live in %s (mode 0600).\n' "$MISP_ENV_FILE"
      printf 'URL=%s/\n' "$MISP_BASE_URL"
      printf 'ADMIN_USERNAME=admin@admin.test\n'
      printf 'ADMIN_PASSWORD=%s\n' "$misp_admin_password"
      if [[ -n "$misp_admin_authkey" ]]; then
        printf 'ADMIN_API_KEY=%s\n' "$misp_admin_authkey"
      fi
      printf 'DB_NAME=misp\nDB_USER=misp\nDB_PASSWORD=%s\n' "$(misp_env_value MISP_DB_PASSWORD)"
    } >>"$tmp_creds" || exit 1
    mv -f "$tmp_creds" "$MISP_CREDS_FILE" || exit 1
    trap - EXIT
  ); then
    msg_error "Writing MISP operator credentials to ${MISP_CREDS_FILE} failed."
    exit 1
  fi
  chmod 600 "$MISP_CREDS_FILE"
  (
    umask 077
    printf 'complete\n' >"$MISP_ADMIN_STATE_FILE"
  )
  rm -f "$MISP_ADMIN_PASSWORD_FILE" "$MISP_ADMIN_AUTHKEY_FILE"
  unset misp_admin_password misp_admin_authkey
  msg_ok "Initialized MISP admin admin@admin.test and wrote operator credentials to ${MISP_CREDS_FILE} (mode 0600, never printed)"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/misp.service
[Unit]
Description=MISP threat intelligence sharing platform
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
EnvironmentFile=${MISP_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/misp
WorkingDirectory=/opt/misp
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q misp
systemctl restart misp
msg_ok "Created Service"

msg_info "Waiting for MISP login probe"
if ! misp_wait_for_login; then
  msg_error "MISP did not pass the /users/login probe within 120 seconds on port $(misp_config_port). Check: journalctl -u misp"
  exit 1
fi
msg_ok "MISP login probe passed"

if [[ "$MISP_BASE_URL" == "http://127.0.0.1:${MISP_PORT}" ]]; then
  msg_info "Note: MISP_SETTING_MISP__baseurl is the loopback placeholder ${MISP_BASE_URL}. For LAN or public use set MISP_SETTING_MISP__baseurl to your public https origin in ${MISP_ENV_FILE} (or preset var_misp_base_url before creating the container) and restart: systemctl restart misp."
fi
case "$(misp_config_host)" in
127.* | localhost)
  msg_info "Note: MISP binds loopback ($(misp_config_host):$(misp_config_port)) in plain HTTP. Front it with your own TLS reverse proxy on your public hostname for LAN or public use; do not expose the port raw to the internet."
  ;;
*)
  msg_info "Warning: MISP binds $(misp_config_host):$(misp_config_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: admin@admin.test has a generated password in ${MISP_CREDS_FILE} (mode 0600) and must change it on first login. Optional settings such as MISP_SETTING_MISP__baseurl and MISP_SETTING_Security__salt live in ${MISP_ENV_FILE} (mode 0600)."

motd_ssh
customize
cleanup_lxc
