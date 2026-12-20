#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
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

MANTISBT_REPO="mantisbt/mantisbt"
MANTISBT_VERSION="${MANTISBT_VERSION:-latest}"
MANTISBT_DEFAULT_HOST="127.0.0.1"
MANTISBT_DEFAULT_PORT="18059"
MANTISBT_HOST="${MANTISBT_HOST:-${var_mantisbt_host:-$MANTISBT_DEFAULT_HOST}}"
MANTISBT_PORT="${MANTISBT_PORT:-${var_mantisbt_port:-$MANTISBT_DEFAULT_PORT}}"
MANTISBT_ENV_FILE="/opt/mantisbt/mantisbt.env"
MANTISBT_VAR_DIR="/opt/mantisbt/var/mantisbt"
MANTISBT_APP_DIR="/opt/mantisbt/app"
MANTISBT_SHARE_DIR="/opt/mantisbt/share/mantisbt"
MANTISBT_MIME_FILE="/opt/mantisbt/nginx-mime.types"
MANTISBT_VERSION_FILE="/opt/mantisbt/version"
MANTISBT_CONFIG_DIR="${MANTISBT_VAR_DIR}/config"
MANTISBT_CONFIG_FILE="${MANTISBT_VAR_DIR}/config/config_inc.php"
MANTISBT_DB_CREDS_FILE="/root/mantisbt-db-credentials.txt"
MANTISBT_DB_NAME="mantisbt"
MANTISBT_DB_USER="mantisbt"
MANTISBT_SAMPLE_CONFIGS=(
  "${MANTISBT_SHARE_DIR}/config_inc.php.sample"
  "${MANTISBT_APP_DIR}/config/config_inc.php.sample"
)

mantisbt_host_valid() {
  local host="$1"
  local o1 o2 o3 o4 oct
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

mantisbt_port_valid() {
  local name="$1" val="$2"
  if [[ ! "$val" =~ ^[0-9]+$ ]] || ((val < 1 || val > 65535)); then
    msg_error "Invalid $name value: $val (expected an integer between 1 and 65535)"
    return 1
  fi
  return 0
}

mantisbt_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MANTISBT_ENV_FILE" 2>/dev/null | tail -n 1
}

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
      printf '# MANTISBT_VAR keeps config and uploads outside the app tree.\n'
      printf 'MANTISBT_HOST=%s\n' "$MANTISBT_HOST"
      printf 'MANTISBT_PORT=%s\n' "$MANTISBT_PORT"
      printf 'MANTISBT_VAR=%s\n' "$MANTISBT_VAR_DIR"
    } >"$MANTISBT_ENV_FILE"
  )
  chmod 600 "$MANTISBT_ENV_FILE"
}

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

mantisbt_write_mime_types() {
  local mime_file="$1"
  mkdir -p "$(dirname "$mime_file")"
  cat >"$mime_file" <<'MIME'
types {
    text/html html htm shtml;
    text/css css;
    text/javascript js mjs;
    text/markdown md;
    text/plain txt;
    text/xml xml;
    application/json json;
    application/ld+json jsonld;
    application/manifest+json webmanifest;
    application/pdf pdf;
    application/wasm wasm;
    application/octet-stream bin exe dll deb dmg iso img msi;
    image/gif gif;
    image/jpeg jpeg jpg;
    image/png png;
    image/svg+xml svg;
    image/webp webp;
    image/x-icon ico;
    image/avif avif;
    font/woff woff;
    font/woff2 woff2;
    font/ttf ttf;
    font/otf otf;
    audio/mpeg mp3;
    audio/ogg ogg;
    video/mp4 mp4;
    video/webm webm;
}
MIME
}

mantisbt_write_launcher() {
  local launcher_path="$1" app_dir="$2" mime_file="$3" var_default="$4" version="$5"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

MANTISBT_VERSION="__VERSION__"
MANTISBT_APP_SRC="__APP_DIR__"
MANTISBT_MIME_FILE="__MIME_FILE__"
MANTISBT_NGINX="nginx"
MANTISBT_PHP_FPM="php-fpm"
MANTISBT_VAR_DEFAULT="__VAR__"

case "${1:-}" in
  -h|--help)
    cat <<'USAGE'
Usage: mantisbt

Serves MantisBT (mantisbt/mantisbt) with nginx and php-fpm in the foreground.
Binds MANTISBT_HOST/MANTISBT_PORT (defaults 127.0.0.1/18059).
USAGE
    exit 0
    ;;
  --version)
    printf 'mantisbt %s (upstream mantisbt/mantisbt %s)\n' \
      "$MANTISBT_VERSION" "$MANTISBT_VERSION"
    exit 0
    ;;
  "")
    ;;
  *)
    printf 'mantisbt: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

MANTISBT_APP="$MANTISBT_APP_SRC"
MANTISBT_VAR="${MANTISBT_VAR:-$MANTISBT_VAR_DEFAULT}"
MANTISBT_PORT="${MANTISBT_PORT:-18059}"
MANTISBT_HOST="${MANTISBT_HOST:-127.0.0.1}"
if [[ ! "$MANTISBT_PORT" =~ ^[0-9]+$ ]] \
  || [[ ! "$MANTISBT_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'mantisbt: error: invalid MANTISBT_HOST/MANTISBT_PORT\n' >&2
  exit 1
fi

resolve_executable() {
  local tool="$1" dir
  if [[ "$tool" == */* ]]; then
    printf '%s\n' "$tool"
    return 0
  fi
  if command -v "$tool" >/dev/null 2>&1; then
    command -v "$tool"
    return 0
  fi
  for dir in /usr/sbin /usr/local/sbin /sbin; do
    if [[ -x "$dir/$tool" && ! -d "$dir/$tool" ]]; then
      printf '%s\n' "$dir/$tool"
      return 0
    fi
  done
  return 1
}

resolve_php_fpm() {
  local candidate found
  if [[ "$MANTISBT_PHP_FPM" == "php-fpm" ]]; then
    for candidate in php-fpm8.5 php-fpm8.4 php-fpm8.3 php-fpm8.2 php-fpm8.1; do
      if command -v "$candidate" >/dev/null 2>&1; then
        command -v "$candidate"
        return 0
      fi
    done
    for candidate in php-fpm8.5 php-fpm8.4 php-fpm8.3 php-fpm8.2 php-fpm8.1; do
      if found="$(resolve_executable "$candidate" 2>/dev/null)"; then
        printf '%s\n' "$found"
        return 0
      fi
    done
  fi
  if found="$(resolve_executable "$MANTISBT_PHP_FPM" 2>/dev/null)"; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

if ! resolved_tool="$(resolve_executable "$MANTISBT_NGINX")"; then
  printf 'mantisbt: error: executable not found on PATH: %s\n' "$MANTISBT_NGINX" >&2
  exit 1
fi
MANTISBT_NGINX="$resolved_tool"
if ! resolved_tool="$(resolve_php_fpm)"; then
  printf 'mantisbt: error: executable not found on PATH: %s\n' "$MANTISBT_PHP_FPM" >&2
  exit 1
fi
MANTISBT_PHP_FPM="$resolved_tool"

create_var_ancestors() {
  local var_parent="$1" prefix="" component
  local -a components
  IFS='/' read -ra components <<< "$var_parent"
  for component in "${components[@]}"; do
    if [[ -z "$component" ]]; then
      [[ -z "$prefix" ]] && prefix="/"
      continue
    fi
    if [[ "$component" == "." && -z "$prefix" ]]; then
      prefix="."
      continue
    fi
    if [[ "$prefix" == "/" ]]; then
      prefix="/$component"
    elif [[ -n "$prefix" ]]; then
      prefix="$prefix/$component"
    else
      prefix="$component"
    fi
    [[ -e "$prefix" || -L "$prefix" ]] && continue
    mkdir -- "$prefix"
    chmod 755 -- "$prefix"
  done
}
if [[ "$(id -u)" -eq 0 ]]; then
  create_var_ancestors "$(dirname -- "$MANTISBT_VAR")"
fi

mkdir -p "$MANTISBT_VAR/config" "$MANTISBT_VAR/uploads" \
  "$MANTISBT_VAR/run/nginx/logs" "$MANTISBT_VAR/run/nginx/tmp/client_body" \
  "$MANTISBT_VAR/run/nginx/tmp/proxy" "$MANTISBT_VAR/run/nginx/tmp/fastcgi" \
  "$MANTISBT_VAR/run/nginx/tmp/uwsgi" "$MANTISBT_VAR/run/nginx/tmp/scgi" \
  "$MANTISBT_VAR/run/php-fpm/upload-tmp" "$MANTISBT_VAR/run/php-fpm/sessions"
if [[ ! -f "$MANTISBT_VAR/config/config_inc.php" ]]; then
  cp "$MANTISBT_APP/config/config_inc.php.sample" "$MANTISBT_VAR/config/config_inc.php"
  chmod 600 "$MANTISBT_VAR/config/config_inc.php"
fi
MANTISBT_APP_DIR="$(cd "$MANTISBT_APP" && pwd -P)"
MANTISBT_VAR_DIR="$(cd "$MANTISBT_VAR" && pwd -P)"

fpm_user="$(id -un)"
fpm_group="$(id -gn)"
nginx_user_directive=""
if [[ "$(id -u)" -eq 0 ]]; then
  fpm_user="nobody"
  fpm_group="$(id -gn nobody 2>/dev/null || echo nogroup)"
  nginx_user_directive="user $fpm_user $fpm_group;"
fi

config_dir="$MANTISBT_VAR_DIR/config"
run_nginx="$MANTISBT_VAR_DIR/run/nginx"
run_fpm="$MANTISBT_VAR_DIR/run/php-fpm"
fpm_socket="$run_fpm/php-fpm.sock"
cp "$MANTISBT_MIME_FILE" "$run_nginx/mime.types"
if [[ "$(id -u)" -eq 0 ]]; then
  chmod 755 "$MANTISBT_VAR_DIR" "$config_dir" \
    "$MANTISBT_VAR_DIR/uploads" "$MANTISBT_VAR_DIR/run" \
    "$run_nginx" "$run_nginx/logs" "$run_nginx/tmp" \
    "$run_nginx/tmp/client_body" "$run_nginx/tmp/proxy" \
    "$run_nginx/tmp/fastcgi" "$run_nginx/tmp/uwsgi" \
    "$run_nginx/tmp/scgi" "$run_fpm" "$run_fpm/upload-tmp" \
    "$run_fpm/sessions"
  chown "$fpm_user:$fpm_group" "$config_dir/config_inc.php" \
    "$MANTISBT_VAR_DIR/uploads" "$run_fpm/upload-tmp" \
    "$run_fpm/sessions"
  chmod 600 "$config_dir/config_inc.php"
fi

cat > "$run_fpm/php-fpm.conf" <<EOF
pid = "$run_fpm/php-fpm.pid"
error_log = "$run_fpm/php-fpm.log"
daemonize = no
[www]
user = $fpm_user
group = $fpm_group
listen = "$fpm_socket"
listen.owner = $fpm_user
listen.group = $fpm_group
listen.mode = 0660
pm = dynamic
pm.max_children = 5
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 3
clear_env = yes
env[MANTIS_CONFIG_FOLDER] = "$config_dir/"
chdir = "$MANTISBT_APP_DIR"
php_admin_value[open_basedir] = "$MANTISBT_APP_DIR:$MANTISBT_VAR_DIR"
php_admin_value[upload_tmp_dir] = "$run_fpm/upload-tmp"
php_admin_value[sys_temp_dir] = "$run_fpm/upload-tmp"
php_admin_value[session.save_path] = "$run_fpm/sessions"
php_admin_value[memory_limit] = 256M
php_admin_value[post_max_size] = 32M
php_admin_value[upload_max_filesize] = 32M
EOF

cat > "$run_nginx/nginx.conf" <<EOF
${nginx_user_directive}
pid "$run_nginx/nginx.pid";
error_log "$run_nginx/logs/error.log";
worker_processes 1;
events { worker_connections 1024; }
http {
    access_log "$run_nginx/logs/access.log";
    client_body_temp_path "$run_nginx/tmp/client_body";
    proxy_temp_path "$run_nginx/tmp/proxy";
    fastcgi_temp_path "$run_nginx/tmp/fastcgi";
    uwsgi_temp_path "$run_nginx/tmp/uwsgi";
    scgi_temp_path "$run_nginx/tmp/scgi";
    include "$run_nginx/mime.types";
    default_type application/octet-stream;
    sendfile on;
    server {
        listen ${MANTISBT_HOST}:${MANTISBT_PORT};
        server_name localhost;
        root "$MANTISBT_APP_DIR";
        index index.php;
        client_max_body_size 32m;
        location / { try_files \$uri \$uri/ =404; }
        location /api/rest/ {
            try_files \$uri \$uri/ /api/rest/index.php?\$query_string;
        }
        location ~ \.php\$ {
            try_files \$uri =404;
            fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
            fastcgi_param QUERY_STRING \$query_string;
            fastcgi_param REQUEST_METHOD \$request_method;
            fastcgi_param CONTENT_TYPE \$content_type;
            fastcgi_param CONTENT_LENGTH \$content_length;
            fastcgi_param SCRIPT_NAME \$fastcgi_script_name;
            fastcgi_param REQUEST_URI \$request_uri;
            fastcgi_param DOCUMENT_URI \$document_uri;
            fastcgi_param DOCUMENT_ROOT \$document_root;
            fastcgi_param SERVER_PROTOCOL \$server_protocol;
            fastcgi_param REQUEST_SCHEME \$scheme;
            fastcgi_param HTTPS \$https if_not_empty;
            fastcgi_param GATEWAY_INTERFACE CGI/1.1;
            fastcgi_param SERVER_SOFTWARE nginx;
            fastcgi_param REMOTE_ADDR \$remote_addr;
            fastcgi_param REMOTE_PORT \$remote_port;
            fastcgi_param SERVER_ADDR \$server_addr;
            fastcgi_param SERVER_PORT \$server_port;
            fastcgi_param SERVER_NAME \$server_name;
            fastcgi_param REDIRECT_STATUS 200;
            fastcgi_pass "unix:$fpm_socket";
            fastcgi_index index.php;
            fastcgi_connect_timeout 60s;
            fastcgi_read_timeout 120s;
            fastcgi_send_timeout 120s;
        }
    }
}
EOF

php_fpm_pid=""
nginx_pid=""
shutdown_daemons() {
  local pids="$php_fpm_pid $nginx_pid"
  local pid deadline
  pids="$pids $(jobs -p 2>/dev/null || true)"
  # shellcheck disable=SC2086
  for pid in $pids; do
    kill "$pid" 2>/dev/null || true
  done
  deadline=$((SECONDS + 5))
  # shellcheck disable=SC2086
  for pid in $pids; do
    while kill -0 "$pid" 2>/dev/null; do
      if (( SECONDS >= deadline )); then
        kill -KILL "$pid" 2>/dev/null || true
        break
      fi
      sleep 0.1
    done
  done
  # shellcheck disable=SC2086
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
}
mantisbt_cleanup() {
  shutdown_daemons
}
trap mantisbt_cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
"$MANTISBT_PHP_FPM" -y "$run_fpm/php-fpm.conf" &
php_fpm_pid=$!
"$MANTISBT_NGINX" -c "$run_nginx/nginx.conf" -p "$run_nginx" -g 'daemon off;' &
nginx_pid=$!
set +e
rc=1
while :; do
  exited_pid=""
  for pid in "$php_fpm_pid" "$nginx_pid"; do
    if ! kill -0 "$pid" 2>/dev/null; then
      exited_pid="$pid"
      break
    fi
  done
  if [[ -n "$exited_pid" ]]; then
    wait "$exited_pid" 2>/dev/null
    rc=$?
    break
  fi
  sleep 1
done
set -e
shutdown_daemons
trap - EXIT INT TERM
exit "$rc"
EOS
  sed -i \
    -e "s|__VERSION__|${version}|g" \
    -e "s|__APP_DIR__|${app_dir}|g" \
    -e "s|__MIME_FILE__|${mime_file}|g" \
    -e "s|__VAR__|${var_default}|g" \
    "$launcher_path"
  chmod 755 "$launcher_path"
}

if ! mantisbt_port_valid MANTISBT_PORT "$MANTISBT_PORT"; then
  exit 1
fi
if ! mantisbt_host_valid "$MANTISBT_HOST"; then
  msg_error "Invalid MANTISBT_HOST value: $MANTISBT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$MANTISBT_VERSION" != "latest" && (! "$MANTISBT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MANTISBT_VERSION" == *".."*) ]]; then
  msg_error "Invalid MANTISBT_VERSION value: $MANTISBT_VERSION"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  jq \
  nginx \
  openssl \
  tar \
  unzip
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
  # MantisBT supports PHP 8.1-8.5.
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
setup_composer
msg_ok "Installed PHP ${php_version} with required extensions and Composer"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Fetching and building MantisBT from GitHub"
if [[ "$MANTISBT_VERSION" == "latest" ]]; then
  tags_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${MANTISBT_REPO}/tags?per_page=30")"
  latest_tag="$(jq -r '.[].name // empty' <<<"$tags_json" \
    | grep -E '^release-[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V \
    | tail -n 1)"
  MANTISBT_VERSION="${latest_tag#release-}"
fi
if [[ -z "$MANTISBT_VERSION" ]]; then
  msg_error "Failed to resolve latest MantisBT release tag from GitHub."
  exit 1
fi

build_work="$(mktemp -d)"
archive="${build_work}/mantisbt.tar.gz"
tarball_url="https://github.com/${MANTISBT_REPO}/archive/refs/tags/release-${MANTISBT_VERSION}.tar.gz"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
  rm -rf "$build_work"
  msg_error "Failed to download MantisBT ${MANTISBT_VERSION} archive."
  exit 1
fi
rm -rf "$MANTISBT_APP_DIR"
mkdir -p "$MANTISBT_APP_DIR" "$MANTISBT_SHARE_DIR"
tar -xzf "$archive" -C "$MANTISBT_APP_DIR" --strip-components=1
rm -rf "$build_work"

COMPOSER_ALLOW_SUPERUSER=1 composer install \
  --working-dir="$MANTISBT_APP_DIR" \
  --no-dev \
  --prefer-dist \
  --optimize-autoloader \
  --no-interaction
rm -rf \
  "${MANTISBT_APP_DIR}/.github" "${MANTISBT_APP_DIR}/.gitignore" "${MANTISBT_APP_DIR}/.travis.yml" \
  "${MANTISBT_APP_DIR}/.mailmap" "${MANTISBT_APP_DIR}/.imgbotconfig" "${MANTISBT_APP_DIR}/.composer-home" \
  "${MANTISBT_APP_DIR}/build" "${MANTISBT_APP_DIR}/docbook" "${MANTISBT_APP_DIR}/tests" \
  "${MANTISBT_APP_DIR}/composer.json" "${MANTISBT_APP_DIR}/composer.lock" \
  "${MANTISBT_APP_DIR}/api/rest/generated"
chmod -R a+rX "$MANTISBT_APP_DIR" "$MANTISBT_SHARE_DIR"

if [[ -s "${MANTISBT_APP_DIR}/config/config_inc.php.sample" ]]; then
  cp -a "${MANTISBT_APP_DIR}/config/config_inc.php.sample" "${MANTISBT_SHARE_DIR}/config_inc.php.sample"
fi

mantisbt_write_mime_types "$MANTISBT_MIME_FILE"
mantisbt_write_launcher /usr/local/bin/mantisbt "$MANTISBT_APP_DIR" "$MANTISBT_MIME_FILE" "$MANTISBT_VAR_DIR" "$MANTISBT_VERSION"
if ! mantisbt_check_launcher_tools /usr/local/bin/mantisbt; then
  exit 1
fi
printf '%s\n' "$MANTISBT_VERSION" >"$MANTISBT_VERSION_FILE"
msg_ok "Installed MantisBT (${MANTISBT_VERSION})"

msg_info "Seeding MantisBT runtime env, site config and MariaDB database"
mantisbt_seed_env_file
if [[ -s "$MANTISBT_CONFIG_FILE" ]]; then
  msg_info "Existing ${MANTISBT_CONFIG_FILE} preserved; database password and crypto salt not regenerated"
else
  mantisbt_db_password="$(openssl rand -hex 32)"
  mantisbt_crypto_salt="$(openssl rand -hex 32)"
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
chmod 600 "$MANTISBT_ENV_FILE" "$MANTISBT_CONFIG_FILE"
msg_ok "Seeded MantisBT runtime env and site config"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/mantisbt.service
[Unit]
Description=MantisBT bug tracker (nginx + PHP-FPM)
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
  msg_info "Note: MantisBT binds loopback ($(mantisbt_env_host):$(mantisbt_env_port)) in plain HTTP. For LAN or public use set MANTISBT_HOST/MANTISBT_PORT in ${MANTISBT_ENV_FILE}, put a TLS reverse proxy in front, set \$g_path in ${MANTISBT_CONFIG_FILE} to the public URL, and restart: systemctl restart mantisbt."
  ;;
*)
  msg_info "Warning: MantisBT binds $(mantisbt_env_host):$(mantisbt_env_port) in plain HTTP (no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: MariaDB runs in this container (database and user ${MANTISBT_DB_NAME}); the generated database password and crypto master salt live only in ${MANTISBT_CONFIG_FILE} and /root/mantisbt-db-credentials.txt (both mode 0600, root only) and are never printed."
msg_info "Note: one-time schema setup: open /admin/check/index.php, then run /admin/install.php and click Install/Upgrade. It creates the default administrator account with password root -- change it immediately. Afterwards remove /opt/mantisbt/app/admin (or block /admin/ at your reverse proxy); repeat after every upgrade."

motd_ssh
customize
cleanup_lxc
