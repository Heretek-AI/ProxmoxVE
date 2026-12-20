#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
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

MOODLE_REPO="moodle/moodle"
MOODLE_VERSION="${MOODLE_VERSION:-latest}"
MOODLE_DEFAULT_PORT="18128"
MOODLE_HOST="${MOODLE_HOST:-${var_moodle_host:-127.0.0.1}}"
MOODLE_PORT="${MOODLE_PORT:-${var_moodle_port:-$MOODLE_DEFAULT_PORT}}"
MOODLE_WWWROOT="${MOODLE_WWWROOT:-${var_moodle_wwwroot:-}}"
MOODLE_ADMIN_EMAIL="${MOODLE_ADMIN_EMAIL:-admin@example.com}"
MOODLE_ENV_FILE="/opt/moodle/moodle.env"
MOODLE_APP_DIR="/opt/moodle/app"
MOODLE_SHARE_DIR="/opt/moodle/share/moodle"
MOODLE_ROUTER_FILE="/opt/moodle/moodle-router.php"
MOODLE_CONFIG_FILE="/opt/moodle/config.php"
MOODLE_DATAROOT="/opt/moodle/moodledata"
MOODLE_SAMPLE_CONFIG="${MOODLE_SHARE_DIR}/config.php.sample"
MOODLE_VERSION_FILE="/opt/moodle/version"
MOODLE_CREDS_FILE="/root/moodle-credentials.txt"

moodle_host_valid() {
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

moodle_port_valid() {
  local name="$1" val="$2"
  if [[ ! "$val" =~ ^[0-9]+$ ]] || ((val < 1 || val > 65535)); then
    msg_error "${name} out of range (1-65535): ${val}"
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
if [[ "$MOODLE_VERSION" != "latest" && (! "$MOODLE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MOODLE_VERSION" == *".."*) ]]; then
  msg_error "Invalid MOODLE_VERSION value: $MOODLE_VERSION"
  exit 1
fi

if [[ -z "$MOODLE_WWWROOT" ]]; then
  MOODLE_WWWROOT="http://127.0.0.1:${MOODLE_PORT}"
fi
if [[ ! "$MOODLE_WWWROOT" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid MOODLE_WWWROOT value: $MOODLE_WWWROOT (expected a bare http(s) origin such as https://moodle.example.com, no path or trailing slash)"
  exit 1
fi

moodle_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MOODLE_ENV_FILE" 2>/dev/null | tail -n 1
}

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

moodle_seed_config() {
  if [[ -e "$MOODLE_CONFIG_FILE" ]]; then
    chmod 600 "$MOODLE_CONFIG_FILE"
    return 0
  fi
  if [[ ! -s "$MOODLE_SAMPLE_CONFIG" ]]; then
    msg_error "Moodle config sample not found at ${MOODLE_SAMPLE_CONFIG}; installation is incomplete."
    return 1
  fi
  mkdir -p "$(dirname "$MOODLE_CONFIG_FILE")"
  (
    umask 077
    cp "$MOODLE_SAMPLE_CONFIG" "$MOODLE_CONFIG_FILE"
  )
  chmod 600 "$MOODLE_CONFIG_FILE"
}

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

moodle_write_runtime_files() {
  local app_dir="$1" share_dir="$2" router_file="$3" launcher_path="$4" version="$5"
  mkdir -p "$share_dir"
  cat >"${share_dir}/config.php.sample" <<'PHP'
<?php
// Moodle configuration (editable, persisted across upgrades).
unset($CFG);
global $CFG;
$CFG = new stdClass();

$CFG->dbtype = 'pgsql';
$CFG->dblibrary = 'native';
$CFG->dbhost = getenv('MOODLE_DB_HOST') ?: '127.0.0.1';
$CFG->dbname = getenv('MOODLE_DB_NAME') ?: 'moodle';
$CFG->dbuser = getenv('MOODLE_DB_USER') ?: 'moodle';
$CFG->dbpass = getenv('MOODLE_DB_PASSWORD') ?: 'change-me';
$CFG->prefix = 'mdl_';
$CFG->dboptions = [
    'dbpersist' => false,
    'dbsocket' => false,
    'dbport' => getenv('MOODLE_DB_PORT') ?: '5432',
];

$CFG->wwwroot = getenv('MOODLE_WWWROOT') ?: 'http://127.0.0.1:18128';
$CFG->dataroot = getenv('MOODLE_DATAROOT') ?: __DIR__ . '/moodledata';
$CFG->directorypermissions = 02770;
$CFG->admin = 'admin';

$moodle_app_dir = getenv('MOODLE_APP_DIR');
if ($moodle_app_dir === false || $moodle_app_dir === '') {
    fwrite(STDERR, "MOODLE_APP_DIR is not set; run Moodle through /usr/local/bin/moodle.\n");
    exit (1);
}
require_once($moodle_app_dir . '/lib/setup.php');
PHP

  cat >"${app_dir}/config.php" <<'PHP'
<?php
// Root config stub redirecting to the persistent editable config outside the app tree.
$moodle_app_dir = getenv('MOODLE_APP_DIR');
if ($moodle_app_dir === false || $moodle_app_dir === '') {
    putenv('MOODLE_APP_DIR=' . __DIR__);
}
$moodle_config = getenv('MOODLE_CONFIG_FILE');
if ($moodle_config === false || $moodle_config === '') {
    $moodle_config = '/opt/moodle/config.php';
}
if (!is_file($moodle_config)) {
    fwrite(STDERR, "MOODLE_CONFIG_FILE does not exist: {$moodle_config}\n");
    exit (1);
}
require $moodle_config;
PHP

  cat >"$router_file" <<'PHP'
<?php
// Router for PHP built-in HTTP server serving /opt/moodle/app/public.
$docroot = $_SERVER['DOCUMENT_ROOT'];
$realRoot = realpath($docroot);
if ($realRoot === false) {
    http_response_code(500);
    exit;
}
$uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH) ?: '/';
$decoded = rawurldecode($uri);
if (str_contains($decoded, "\0")) {
    http_response_code(400);
    exit;
}
foreach (explode('/', trim($decoded, '/')) as $segment) {
    if ($segment !== '' && $segment[0] === '.') {
        http_response_code(404);
        exit;
    }
}
if ($decoded === '/') {
    $decoded = '/index.php';
}
$full = realpath($docroot . $decoded);
if ($full !== false && str_starts_with($full, $realRoot . DIRECTORY_SEPARATOR) && is_file($full)) {
    if (preg_match('#^(.+?\.php)(/.*)?$#', $decoded, $matches)) {
        if (($matches[2] ?? '') === '') {
            return false;
        }
        $_SERVER['SCRIPT_FILENAME'] = $full;
        $_SERVER['SCRIPT_NAME'] = $matches[1];
        $_SERVER['PHP_SELF'] = $matches[1] . $matches[2];
        $_SERVER['PATH_INFO'] = $matches[2];
        $_SERVER['ORIG_PATH_INFO'] = $matches[2];
        chdir(dirname($full));
        require $full;
        return true;
    }
    return false;
}
if (preg_match('#^(.+?\.php)(/.*)?$#', $decoded, $matches)) {
    $script = realpath($docroot . $matches[1]);
    if ($script !== false && str_starts_with($script, $realRoot . DIRECTORY_SEPARATOR) && is_file($script)) {
        $_SERVER['SCRIPT_FILENAME'] = $script;
        $_SERVER['SCRIPT_NAME'] = $matches[1];
        $_SERVER['PHP_SELF'] = $matches[1] . ($matches[2] ?? '');
        $_SERVER['PATH_INFO'] = $matches[2] ?? '';
        $_SERVER['ORIG_PATH_INFO'] = $_SERVER['PATH_INFO'];
        chdir(dirname($script));
        require $script;
        return true;
    }
}
$_SERVER['SCRIPT_FILENAME'] = $realRoot . '/r.php';
$_SERVER['SCRIPT_NAME'] = '/r.php';
$_SERVER['PHP_SELF'] = '/r.php';
chdir($realRoot);
require $realRoot . '/r.php';
return true;
PHP

  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

MOODLE_VERSION="__VERSION__"
MOODLE_PHP="${MOODLE_PHP:-php}"
MOODLE_APP="__APP_DIR__"
MOODLE_ROUTER="__ROUTER_FILE__"
MOODLE_SAMPLE="__SAMPLE_CONFIG__"
MOODLE_VAR_DEFAULT="/opt/moodle"

case "${1:-}" in
  -h|--help)
    cat <<'USAGE'
Usage: moodle [serve|cron|upgrade|install-database|purge-caches|checks|cli <script.php> [args...]|doctor|--help|--version]

  serve / (no arg)  run Moodle via PHP built-in HTTP server
  cron              run admin/cli/cron.php
  upgrade           run admin/cli/upgrade.php
  install-database  run admin/cli/install_database.php
  purge-caches      run admin/cli/purge_caches.php
  checks            run admin/cli/checks.php
  cli <script.php>  run a script in admin/cli/
  doctor            verify PHP runtime and required extensions
USAGE
    exit 0
    ;;
  --version)
    printf 'moodle %s (upstream moodle %s)\n' "$MOODLE_VERSION" "$MOODLE_VERSION"
    exit 0
    ;;
esac

if [[ "${1:-}" == "doctor" ]]; then
  if ! command -v "$MOODLE_PHP" >/dev/null 2>&1 && [[ ! -x "$MOODLE_PHP" ]]; then
    printf 'moodle: PHP runtime not found: %s\n' "$MOODLE_PHP" >&2
    exit 1
  fi
  exec "$MOODLE_PHP" -d max_input_vars=5000 -r '
    $required = ["iconv", "mbstring", "curl", "openssl", "ctype", "zip", "zlib", "gd", "simplexml", "spl", "pcre", "dom", "xml", "xmlreader", "intl", "json", "hash", "fileinfo", "sodium", "pgsql"];
    if (version_compare(PHP_VERSION, "8.3.0", "<")) {
        fwrite(STDERR, "PHP " . PHP_VERSION . " is older than Moodle 5.3 minimum 8.3.0\n");
        exit (1);
    }
    $missing = array_values(array_filter($required, fn ($e) => !extension_loaded($e)));
    if ($missing) {
        fwrite(STDERR, "missing required PHP extensions: " . implode(", ", $missing) . "\n");
        exit (1);
    }
    echo "PHP " . PHP_VERSION . " Moodle requirements OK\n";
  '
fi

if [[ -n "${MOODLE_ENV_FILE:-}" ]]; then
  if [[ ! -f "$MOODLE_ENV_FILE" ]]; then
    printf 'moodle: MOODLE_ENV_FILE is not a regular file: %s\n' "$MOODLE_ENV_FILE" >&2
    exit 1
  fi
  env_mode="$(stat -c '%a' -- "$MOODLE_ENV_FILE" 2>/dev/null || true)"
  if [[ -z "$env_mode" || "${env_mode: -2}" != "00" ]]; then
    printf 'moodle: MOODLE_ENV_FILE must not be group/world accessible (chmod 600 %s)\n' "$MOODLE_ENV_FILE" >&2
    exit 1
  fi
  while IFS= read -r env_line || [[ -n "$env_line" ]]; do
    env_line="${env_line%$'\r'}"
    [[ -z "$env_line" || "$env_line" == \#* ]] && continue
    if [[ "$env_line" != *=* ]]; then
      printf 'moodle: invalid line in %s (expected KEY=value)\n' "$MOODLE_ENV_FILE" >&2
      exit 1
    fi
    env_key="${env_line%%=*}"
    env_val="${env_line#*=}"
    if [[ ! "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      printf 'moodle: invalid variable name in %s: %s\n' "$MOODLE_ENV_FILE" "$env_key" >&2
      exit 1
    fi
    export "$env_key=$env_val"
  done <"$MOODLE_ENV_FILE"
  unset env_mode env_line env_key env_val
fi

MOODLE_VAR="${MOODLE_VAR:-$MOODLE_VAR_DEFAULT}"
MOODLE_CONFIG_FILE="${MOODLE_CONFIG_FILE:-$MOODLE_VAR/config.php}"
MOODLE_DATAROOT="${MOODLE_DATAROOT:-$MOODLE_VAR/moodledata}"
MOODLE_HOST="${MOODLE_HOST:-127.0.0.1}"
MOODLE_PORT="${MOODLE_PORT:-18128}"
MOODLE_WWWROOT="${MOODLE_WWWROOT:-http://127.0.0.1:${MOODLE_PORT}}"

case "$MOODLE_PORT" in
  '' | *[!0-9]*)
    printf 'moodle: invalid MOODLE_PORT: %s\n' "$MOODLE_PORT" >&2
    exit 1
    ;;
  *)
    if ((MOODLE_PORT < 1 || MOODLE_PORT > 65535)); then
      printf 'moodle: MOODLE_PORT out of range (1-65535): %s\n' "$MOODLE_PORT" >&2
      exit 1
    fi
    ;;
esac
case "$MOODLE_HOST" in
  '' | *[!A-Za-z0-9.:-]*)
    printf 'moodle: invalid MOODLE_HOST: %s\n' "$MOODLE_HOST" >&2
    exit 1
    ;;
  *) ;;
esac
if [[ ! -d "$MOODLE_APP" || ! -f "$MOODLE_APP/public/index.php" ]]; then
  printf 'moodle: application tree not found at %s\n' "$MOODLE_APP" >&2
  exit 1
fi
if [[ ! -e "$MOODLE_CONFIG_FILE" ]]; then
  if [[ ! -s "$MOODLE_SAMPLE" ]]; then
    printf 'moodle: config sample not found at %s\n' "$MOODLE_SAMPLE" >&2
    exit 1
  fi
  mkdir -p -- "$(dirname -- "$MOODLE_CONFIG_FILE")"
  (
    umask 077
    cp -- "$MOODLE_SAMPLE" "$MOODLE_CONFIG_FILE"
  )
  chmod 600 -- "$MOODLE_CONFIG_FILE"
fi

export MOODLE_APP_DIR="$MOODLE_APP"
export MOODLE_CONFIG_FILE MOODLE_DATAROOT MOODLE_WWWROOT
export MOODLE_HOST MOODLE_PORT

MOODLE_PHP_ARGS=(
  -d max_input_vars=5000
  -d memory_limit=512M
  -d upload_max_filesize=512M
  -d post_max_size=512M
  -d max_execution_time=300
)

run_moodle_cli() {
  local script="$1"
  shift
  if [[ ! -f "$script" ]]; then
    printf 'moodle: CLI script not found: %s\n' "$script" >&2
    exit 1
  fi
  exec "$MOODLE_PHP" "${MOODLE_PHP_ARGS[@]}" "$script" "$@"
}

ensure_dataroot() {
  if [[ ! -d "$MOODLE_DATAROOT" ]]; then
    mkdir -p -- "$MOODLE_DATAROOT"
    chmod 700 -- "$MOODLE_DATAROOT"
  fi
}

command="${1:-serve}"
[[ $# -gt 0 ]] && shift

case "$command" in
  serve)
    ensure_dataroot
    bind="$MOODLE_HOST:$MOODLE_PORT"
    case "$MOODLE_HOST" in
      *:*)
        [[ "$MOODLE_HOST" != \[*\] ]] && bind="[${MOODLE_HOST}]:${MOODLE_PORT}"
        ;;
      *) ;;
    esac
    export PHP_CLI_SERVER_WORKERS="${MOODLE_WORKERS:-4}"
    exec "$MOODLE_PHP" "${MOODLE_PHP_ARGS[@]}" -S "$bind" -t "$MOODLE_APP/public" "$MOODLE_ROUTER"
    ;;
  cron)
    ensure_dataroot
    run_moodle_cli "$MOODLE_APP/admin/cli/cron.php" "$@"
    ;;
  upgrade)
    ensure_dataroot
    run_moodle_cli "$MOODLE_APP/admin/cli/upgrade.php" "$@"
    ;;
  install-database)
    ensure_dataroot
    run_moodle_cli "$MOODLE_APP/admin/cli/install_database.php" "$@"
    ;;
  purge-caches)
    ensure_dataroot
    run_moodle_cli "$MOODLE_APP/admin/cli/purge_caches.php" "$@"
    ;;
  checks)
    ensure_dataroot
    run_moodle_cli "$MOODLE_APP/admin/cli/checks.php" "$@"
    ;;
  cli)
    if [[ $# -lt 1 ]]; then
      printf 'moodle: cli requires a script name under admin/cli/\n' >&2
      exit 2
    fi
    cli_rel="$1"
    shift
    case "$cli_rel" in
      */* | '' | .*)
        printf 'moodle: cli script must be a plain admin/cli/*.php filename\n' >&2
        exit 2
        ;;
      *) ;;
    esac
    cli_path="$MOODLE_APP/admin/cli/$cli_rel"
    cli_real="$(readlink -f -- "$cli_path" 2>/dev/null || true)"
    cli_root="$(readlink -f -- "$MOODLE_APP/admin/cli")"
    case "$cli_real" in
      "$cli_root"/*) ;;
      *)
        printf 'moodle: CLI script not found under admin/cli/: %s\n' "$cli_rel" >&2
        exit 2
        ;;
    esac
    ensure_dataroot
    run_moodle_cli "$cli_real" "$@"
    ;;
  *)
    printf 'moodle: unknown command: %s (try moodle --help)\n' "$command" >&2
    exit 2
    ;;
esac
EOS
  sed -i \
    -e "s|__VERSION__|${version}|g" \
    -e "s|__APP_DIR__|${app_dir}|g" \
    -e "s|__ROUTER_FILE__|${router_file}|g" \
    -e "s|__SAMPLE_CONFIG__|${share_dir}/config.php.sample|g" \
    "$launcher_path"
  chmod 755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  tar
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.4"
PHP_VERSION="8.4" PHP_FPM="NO" PHP_APACHE="NO" \
  PHP_MODULE="sodium" \
  PHP_UPLOAD_MAX_FILESIZE="512M" PHP_POST_MAX_SIZE="512M" \
  PHP_MEMORY_LIMIT="512M" PHP_MAX_EXECUTION_TIME="300" \
  setup_php
php_version="$(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
case "$php_version" in
8.4.*) ;;
*)
  msg_error "Moodle requires PHP 8.4 after setup_php (found: ${php_version:-none}); refusing to enable a broken service."
  exit 1
  ;;
esac
msg_ok "Installed PHP 8.4 (${php_version})"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Fetching and deploying Moodle from GitHub"
if [[ "$MOODLE_VERSION" == "latest" ]]; then
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${MOODLE_REPO}/tags?per_page=30")"
  latest_tag="$(jq -r '.[].name // empty' <<<"$tags_json" \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V \
    | tail -n 1)"
  MOODLE_VERSION="${latest_tag#v}"
fi
if [[ -z "$MOODLE_VERSION" ]]; then
  msg_error "Failed to resolve latest Moodle release tag from GitHub."
  exit 1
fi

build_work="$(mktemp -d)"
archive="${build_work}/moodle.tar.gz"
tarball_url="https://github.com/${MOODLE_REPO}/archive/refs/tags/v${MOODLE_VERSION}.tar.gz"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
  rm -rf "$build_work"
  msg_error "Failed to download Moodle ${MOODLE_VERSION} archive."
  exit 1
fi
rm -rf "$MOODLE_APP_DIR"
mkdir -p "$MOODLE_APP_DIR" "$MOODLE_SHARE_DIR"
tar -xzf "$archive" -C "$MOODLE_APP_DIR" --strip-components=1
rm -rf "$build_work"
if [[ ! -f "${MOODLE_APP_DIR}/public/index.php" ]]; then
  msg_error "Moodle archive missing public/index.php."
  exit 1
fi

moodle_write_runtime_files "$MOODLE_APP_DIR" "$MOODLE_SHARE_DIR" "$MOODLE_ROUTER_FILE" /usr/local/bin/moodle "$MOODLE_VERSION"
chmod -R a+rX "$MOODLE_APP_DIR" "$MOODLE_SHARE_DIR"
printf '%s\n' "$MOODLE_VERSION" >"$MOODLE_VERSION_FILE"
msg_ok "Installed Moodle ${MOODLE_VERSION} ($(moodle --version 2>/dev/null || printf 'version probe failed'))"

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
  msg_info "Existing ${MOODLE_ENV_FILE} preserved; database password not regenerated"
  moodle_seed_config || exit 1
  moodle_fresh_install=0
else
  moodle_db_password="$(openssl rand -hex 32)"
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
Description=Moodle LMS (PHP built-in HTTP server, loopback)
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
  msg_info "Note: Moodle binds loopback ($(moodle_env_host):$(moodle_env_port)) in plain HTTP through PHP's built-in server. For LAN or public use set MOODLE_HOST/MOODLE_PORT in ${MOODLE_ENV_FILE}, set MOODLE_WWWROOT to your public origin, put a TLS reverse proxy in front, and restart: systemctl restart moodle."
  ;;
*)
  msg_info "Warning: Moodle binds $(moodle_env_host):$(moodle_env_port) in plain HTTP through PHP's built-in server (no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: Administrator username is admin; the generated password is only in ${MOODLE_CREDS_FILE} (mode 0600, root only) and is never printed. Sign in and change it immediately. PostgreSQL 17 runs in this container (database and user moodle). Moodle scheduled tasks run via moodle-cron.timer (moodle cron every minute)."

motd_ssh
customize
cleanup_lxc
