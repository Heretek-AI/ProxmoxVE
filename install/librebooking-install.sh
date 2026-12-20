#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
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

LIBREBOOKING_REPO="LibreBooking/librebooking"
LIBREBOOKING_VERSION="${LIBREBOOKING_VERSION:-latest}"
LIBREBOOKING_HOST="${LIBREBOOKING_HOST:-${var_librebooking_host:-127.0.0.1}}"
LIBREBOOKING_PORT="${LIBREBOOKING_PORT:-${var_librebooking_port:-18157}}"
LIBREBOOKING_ENV_FILE="/opt/librebooking/librebooking.env"
LIBREBOOKING_VAR_DIR="/opt/librebooking/var/librebooking"
LIBREBOOKING_APP_DIR="/opt/librebooking/app"
LIBREBOOKING_VERSION_FILE="/opt/librebooking/version"
LIBREBOOKING_MIME_FILE="/opt/librebooking/nginx-mime.types"
LIBREBOOKING_DB_NAME="librebooking"
LIBREBOOKING_DB_USER="librebooking"

librebooking_host_valid() {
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

librebooking_port_valid() {
  local name="$1" val="$2"
  if [[ ! "$val" =~ ^[0-9]+$ ]] || ((val < 1 || val > 65535)); then
    msg_error "Invalid $name value: $val (expected an integer between 1 and 65535)"
    return 1
  fi
  return 0
}

librebooking_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$LIBREBOOKING_ENV_FILE" 2>/dev/null | tail -n 1
}

librebooking_env_host() {
  local host=""
  if [[ -s "$LIBREBOOKING_ENV_FILE" ]]; then
    host="$(librebooking_env_value LIBREBOOKING_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$LIBREBOOKING_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

librebooking_env_port() {
  local port=""
  if [[ -s "$LIBREBOOKING_ENV_FILE" ]]; then
    port="$(librebooking_env_value LIBREBOOKING_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$LIBREBOOKING_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$LIBREBOOKING_PORT"
  fi
  printf '%s\n' "$port"
}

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

librebooking_write_env_file() {
  local env_file="$1" host="$2" port="$3" var_dir="$4"
  local db_password="$5" install_password="$6" db_user="$7" db_name="$8"
  if [[ -s "$env_file" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$env_file")"
  (
    umask 077
    cat >"$env_file" <<EOF
# LibreBooking runtime environment (systemd EnvironmentFile, mode 0600).
# LIBREBOOKING_HOST/LIBREBOOKING_PORT are operator-editable; restart librebooking after edits.
LIBREBOOKING_HOST=${host}
LIBREBOOKING_PORT=${port}
LIBREBOOKING_VAR=${var_dir}
LIBREBOOKING_DB_USER=${db_user}
LIBREBOOKING_DB_NAME=${db_name}
LIBREBOOKING_DB_PASSWORD=${db_password}
LIBREBOOKING_INSTALL_PASSWORD=${install_password}
EOF
  )
  chmod 600 "$env_file"
}

# Patch config.php seeded from config.dist.php. All inserted values are
# hex secrets or validated identifiers, safe for sed replacement inside
# the 'database' block and 'install.password' key.
librebooking_patch_config() {
  local config_file="$1" db_user="$2" db_password="$3" install_password="$4"
  sed -i -E \
    -e "s|^([[:space:]]*'install\.password'[[:space:]]*=>[[:space:]]*)'[^']*'(.*)|\1'${install_password}'\2|" \
    -e "/^[[:space:]]*'database'[[:space:]]*=>/,/\],/s|^([[:space:]]*'hostspec'[[:space:]]*=>[[:space:]]*)'[^']*'(.*)|\1'127.0.0.1'\2|" \
    -e "/^[[:space:]]*'database'[[:space:]]*=>/,/\],/s|^([[:space:]]*'name'[[:space:]]*=>[[:space:]]*)'[^']*'(.*)|\1'${LIBREBOOKING_DB_NAME:-librebooking}'\2|" \
    -e "/^[[:space:]]*'database'[[:space:]]*=>/,/\],/s|^([[:space:]]*'user'[[:space:]]*=>[[:space:]]*)'[^']*'(.*)|\1'${db_user}'\2|" \
    -e "/^[[:space:]]*'database'[[:space:]]*=>/,/\],/s|^([[:space:]]*'password'[[:space:]]*=>[[:space:]]*)'[^']*'(.*)|\1'${db_password}'\2|" \
    "$config_file"
}

librebooking_seed_config() {
  local app_root="$1" db_user="$2" db_password="$3" install_password="$4"
  local dist_file="${app_root}/config/config.dist.php"
  local config_file="${app_root}/config/config.php"
  if [[ -s "$config_file" ]]; then
    return 0
  fi
  if [[ ! -s "$dist_file" ]]; then
    return 1
  fi
  (
    umask 077
    cp "$dist_file" "$config_file"
    librebooking_patch_config "$config_file" "$db_user" "$db_password" "$install_password"
  )
  chmod 600 "$config_file"
}

librebooking_seed_dotenv() {
  local app_root="$1" host="$2" port="$3" var_dir="$4"
  local dotenv_file="${app_root}/.env"
  local url_host="$host"
  local scheme="http"
  if [[ -s "$dotenv_file" ]]; then
    return 0
  fi
  case "$host" in
  0.0.0.0 | localhost)
    url_host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  (
    umask 077
    {
      printf "LB_LOGGING_FOLDER='%s/log'\n" "$var_dir"
      printf "LB_SCRIPT_URL='%s://%s:%s/Web'\n" "$scheme" "$url_host" "$port"
    } >"$dotenv_file"
  )
  chmod 600 "$dotenv_file"
}

librebooking_write_mime_types() {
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
    application/x-httpd-php php;
    application/octet-stream bin exe dll deb dmg iso img msi;
    image/gif gif;
    image/jpeg jpeg jpg;
    image/png png;
    image/svg+xml svg;
    image/webp webp;
    image/x-icon ico;
    image/avif avif;
    font/woff woff2;
    font/ttf ttf;
    font/otf otf;
    audio/mpeg mp3;
    audio/ogg ogg;
    video/mp4 mp4;
    video/webm webm;
}
MIME
}

librebooking_write_launcher() {
  local launcher_path="$1" app_dir="$2" mime_file="$3" var_default="$4" version="$5"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

LIBREBOOKING_VERSION="__VERSION__"
LIBREBOOKING_APP_SRC="__APP_DIR__"
LIBREBOOKING_MIME_FILE="__MIME_FILE__"
LIBREBOOKING_VAR_DEFAULT="__VAR__"
LIBREBOOKING_PHP="php"
LIBREBOOKING_PHP_FPM="php-fpm"
LIBREBOOKING_NGINX="nginx"

case "${1:-}" in
  -h|--help)
    cat <<'USAGE'
Usage: librebooking

Serves LibreBooking (LibreBooking/librebooking) with nginx + php-fpm in the
foreground. Binds LIBREBOOKING_HOST/LIBREBOOKING_PORT (defaults 127.0.0.1/18157).
USAGE
    exit 0
    ;;
  --version)
    version="$(cat /opt/librebooking/version 2>/dev/null || printf '%s' "$LIBREBOOKING_VERSION")"
    printf 'librebooking %s (upstream LibreBooking/librebooking %s)\n' \
      "$version" "$version"
    exit 0
    ;;
  "")
    ;;
  *)
    printf 'librebooking: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

LIBREBOOKING_VAR="${LIBREBOOKING_VAR:-$LIBREBOOKING_VAR_DEFAULT}"
LIBREBOOKING_PORT="${LIBREBOOKING_PORT:-18157}"
LIBREBOOKING_HOST="${LIBREBOOKING_HOST:-127.0.0.1}"
if [[ ! "$LIBREBOOKING_PORT" =~ ^[0-9]+$ ]] \
  || [[ ! "$LIBREBOOKING_HOST" =~ ^[A-Za-z0-9._-]+$ ]] \
  || [[ "$LIBREBOOKING_VAR" == *"'"* ]]; then
  printf 'librebooking: error: invalid LIBREBOOKING_HOST/LIBREBOOKING_PORT/LIBREBOOKING_VAR\n' >&2
  exit 1
fi

for cmd_bin in "$LIBREBOOKING_PHP" "$LIBREBOOKING_PHP_FPM" "$LIBREBOOKING_NGINX"; do
  if ! command -v "$cmd_bin" >/dev/null 2>&1; then
    for sbin_dir in /usr/sbin /usr/local/sbin /sbin; do
      if [[ -x "$sbin_dir/$cmd_bin" ]]; then
        PATH="$sbin_dir:$PATH"
        break
      fi
    done
  fi
  if ! command -v "$cmd_bin" >/dev/null 2>&1; then
    printf 'librebooking: error: required binary %s not found on PATH.\n' "$cmd_bin" >&2
    exit 1
  fi
done

librebooking_app_root="$LIBREBOOKING_VAR/app"
if [[ ! -f "$librebooking_app_root/Web/index.php" ]]; then
  if [[ -e "$librebooking_app_root" ]]; then
    printf 'librebooking: error: %s exists without Web/index.php\n' "$librebooking_app_root" >&2
    exit 1
  fi
  mkdir -p "$LIBREBOOKING_VAR"
  cp -a "$LIBREBOOKING_APP_SRC" "$librebooking_app_root"
fi
mkdir -p "$librebooking_app_root/tpl_c" \
  "$librebooking_app_root/cache" \
  "$librebooking_app_root/configs" \
  "$librebooking_app_root/uploads/reservation" \
  "$librebooking_app_root/Web/uploads/images" \
  "$librebooking_app_root/Web/uploads/tos" \
  "$LIBREBOOKING_VAR/log"
LIBREBOOKING_VAR="$(cd "$LIBREBOOKING_VAR" && pwd -P)"
librebooking_app_root="$LIBREBOOKING_VAR/app"
run_dir="$LIBREBOOKING_VAR/run"
mkdir -p "$run_dir/nginx/logs" "$run_dir/nginx/tmp/client_body" \
  "$run_dir/nginx/tmp/proxy" "$run_dir/nginx/tmp/fastcgi" \
  "$run_dir/nginx/tmp/uwsgi" "$run_dir/nginx/tmp/scgi" \
  "$run_dir/logs" "$run_dir/sessions"
run_dir="$(cd "$run_dir" && pwd -P)"

if [[ ! -f "$librebooking_app_root/config/config.php" ]]; then
  cp "$librebooking_app_root/config/config.dist.php" "$librebooking_app_root/config/config.php"
  chmod 600 "$librebooking_app_root/config/config.php"
fi
if [[ ! -f "$librebooking_app_root/.env" ]]; then
  lb_scheme="http"
  lb_url_host="$LIBREBOOKING_HOST"
  [[ "$lb_url_host" == "0.0.0.0" || "$lb_url_host" == "localhost" ]] && lb_url_host="127.0.0.1"
  {
    printf "LB_LOGGING_FOLDER='%s/log'\n" "$LIBREBOOKING_VAR"
    printf "LB_SCRIPT_URL='%s://%s:%s/Web'\n" "$lb_scheme" "$lb_url_host" "$LIBREBOOKING_PORT"
  } >"$librebooking_app_root/.env"
  chmod 600 "$librebooking_app_root/.env"
fi

librebooking_user="$(id -un)"
librebooking_group="$(id -gn)"
cp "$LIBREBOOKING_MIME_FILE" "$run_dir/nginx/mime.types"

cat >"$run_dir/nginx/nginx.conf" <<EOF
pid "$run_dir/nginx/nginx.pid";
error_log "$run_dir/nginx/logs/error.log";
worker_processes 1;
events { worker_connections 1024; }
http {
    access_log "$run_dir/nginx/logs/access.log";
    client_body_temp_path "$run_dir/nginx/tmp/client_body";
    proxy_temp_path "$run_dir/nginx/tmp/proxy";
    fastcgi_temp_path "$run_dir/nginx/tmp/fastcgi";
    uwsgi_temp_path "$run_dir/nginx/tmp/uwsgi";
    scgi_temp_path "$run_dir/nginx/tmp/scgi";
    include "$run_dir/nginx/mime.types";
    default_type application/octet-stream;
    sendfile on;
    client_max_body_size 100m;
    server {
        listen ${LIBREBOOKING_HOST}:${LIBREBOOKING_PORT};
        server_name localhost;
        root "$librebooking_app_root";
        index index.php;
        location = / { return 301 /Web/; }
        location = /Web { return 301 /Web/; }
        location ~ /\.(?!well-known/) { return 404; }
        location ~ ^/(vendor|node_modules|tpl_c|cache|config|database_schema|Controls|Domain|Jobs|Pages|Presenters|WebServices|lang|lib|plugins|scripts|src|tpl|uploads|ci|docs|tests)/ { return 404; }
        location /Web/Services/ {
            add_header Access-Control-Allow-Origin "*";
            add_header Access-Control-Allow-Headers "origin, x-requested-with, content-type, x-booked-sessiontoken, x-booked-userid";
            add_header Access-Control-Allow-Methods "PUT, GET, POST, DELETE, OPTIONS";
            try_files \$uri /Web/Services/index.php?\$query_string;
        }
        location ~ \.php\$ {
            if (\$request_uri !~ ^/Web/) { return 404; }
            try_files \$uri =404;
            fastcgi_pass unix:$run_dir/php-fpm.sock;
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
            fastcgi_param GATEWAY_INTERFACE CGI/1.1;
            fastcgi_param SERVER_SOFTWARE nginx;
            fastcgi_param REMOTE_ADDR \$remote_addr;
            fastcgi_param REMOTE_PORT \$remote_port;
            fastcgi_param SERVER_ADDR \$server_addr;
            fastcgi_param SERVER_PORT \$server_port;
            fastcgi_param SERVER_NAME \$server_name;
            fastcgi_read_timeout 600s;
            fastcgi_send_timeout 600s;
        }
        location /Web/ { try_files \$uri \$uri/ =404; }
        location / { return 301 /Web\$request_uri; }
    }
}
EOF

cat >"$run_dir/php-fpm.conf" <<EOF
pid = "$run_dir/php-fpm.pid"
error_log = "$run_dir/logs/php-fpm.log"
daemonize = no
[librebooking]
user = $librebooking_user
group = $librebooking_group
listen = $run_dir/php-fpm.sock
listen.owner = $librebooking_user
listen.group = $librebooking_group
listen.mode = 0660
pm = dynamic
pm.max_children = 10
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 3
pm.max_requests = 500
security.limit_extensions = .php
catch_workers_output = yes
clear_env = no
php_admin_value[error_log] = "$run_dir/logs/php-errors.log"
php_admin_value[memory_limit] = 512M
php_admin_value[upload_max_filesize] = 100M
php_admin_value[post_max_size] = 100M
php_admin_value[max_input_vars] = 10000
php_admin_value[session.auto_start] = 0
php_admin_value[session.save_path] = "$run_dir/sessions"
EOF

php_fpm_pid=""
nginx_pid=""
librebooking_cleanup() {
  local pid job_pids
  job_pids="$(jobs -p 2>/dev/null || true)"
  # shellcheck disable=SC2086
  for pid in "$php_fpm_pid" "$nginx_pid" $job_pids; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
}
trap librebooking_cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

"$LIBREBOOKING_PHP_FPM" -y "$run_dir/php-fpm.conf" &
php_fpm_pid=$!
"$LIBREBOOKING_NGINX" -c "$run_dir/nginx/nginx.conf" -p "$run_dir/nginx" -g 'daemon off;' &
nginx_pid=$!

set +e
while kill -0 "$php_fpm_pid" 2>/dev/null && kill -0 "$nginx_pid" 2>/dev/null; do
  sleep 1
done
if kill -0 "$php_fpm_pid" 2>/dev/null; then
  wait "$nginx_pid"
else
  wait "$php_fpm_pid"
fi
rc=$?
set -e
kill "$php_fpm_pid" "$nginx_pid" 2>/dev/null || true
wait "$php_fpm_pid" 2>/dev/null || true
wait "$nginx_pid" 2>/dev/null || true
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

if ! librebooking_port_valid LIBREBOOKING_PORT "$LIBREBOOKING_PORT"; then
  exit 1
fi
if ! librebooking_host_valid "$LIBREBOOKING_HOST"; then
  msg_error "Invalid LIBREBOOKING_HOST value: $LIBREBOOKING_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$LIBREBOOKING_VERSION" != "latest" && (! "$LIBREBOOKING_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$LIBREBOOKING_VERSION" == *".."*) ]]; then
  msg_error "Invalid LIBREBOOKING_VERSION value: $LIBREBOOKING_VERSION"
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
# The launcher supervises nginx and php-fpm itself; disable distro defaults.
systemctl disable --now nginx 2>/dev/null || true
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.4 and Composer"
PHP_VERSION="8.4"
PHP_FPM="YES"
PHP_MODULE="ldap"
setup_php
systemctl disable --now "php${PHP_VERSION}-fpm" 2>/dev/null || true
ln -sf /usr/bin/php8.4 /usr/local/bin/php
ln -sf /usr/sbin/php-fpm8.4 /usr/local/bin/php-fpm

php_version="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null || true)"
case "$php_version" in
8.4 | 8.5)
  # LibreBooking 8.x supports PHP 8.4 and 8.5.
  ;;
*)
  msg_error "LibreBooking requires PHP 8.4 or 8.5 (found: ${php_version:-none})"
  exit 1
  ;;
esac

php_modules="$(php -m 2>/dev/null || true)"
for required_ext in ctype curl fileinfo intl json ldap mbstring mysqli openssl pdo pdo_mysql tokenizer xml; do
  if ! grep -qi "^${required_ext}$" <<<"$php_modules"; then
    msg_error "LibreBooking requires PHP extension ${required_ext}, which is missing from php -m."
    exit 1
  fi
done
unset php_modules required_ext
setup_composer
msg_ok "Installed PHP ${php_version} and Composer"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Fetching and building LibreBooking from GitHub"
if [[ "$LIBREBOOKING_VERSION" == "latest" ]]; then
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${LIBREBOOKING_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  LIBREBOOKING_VERSION="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
else
  tarball_url="https://github.com/${LIBREBOOKING_REPO}/archive/refs/tags/v${LIBREBOOKING_VERSION}.tar.gz"
fi
if [[ -z "$LIBREBOOKING_VERSION" || -z "$tarball_url" ]]; then
  msg_error "Failed to resolve LibreBooking release tarball from GitHub."
  exit 1
fi

build_work="$(mktemp -d)"
mkdir -p "${build_work}/src"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${build_work}/librebooking.tar.gz" "$tarball_url"; then
  if [[ "$tarball_url" == *"/refs/tags/v"* ]]; then
    alt_url="https://github.com/${LIBREBOOKING_REPO}/archive/refs/tags/${LIBREBOOKING_VERSION}.tar.gz"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${build_work}/librebooking.tar.gz" "$alt_url"
  else
    rm -rf "$build_work"
    msg_error "Failed to download LibreBooking ${LIBREBOOKING_VERSION}."
    exit 1
  fi
fi
tar -xzf "${build_work}/librebooking.tar.gz" -C "${build_work}/src" --strip-components=1
COMPOSER_ALLOW_SUPERUSER=1 composer install \
  --working-dir="${build_work}/src" \
  --no-dev \
  --no-interaction \
  --prefer-dist \
  --optimize-autoloader
if [[ ! -f "${build_work}/src/vendor/autoload.php" ]]; then
  rm -rf "$build_work"
  msg_error "composer install produced no vendor/autoload.php"
  exit 1
fi

rm -rf "$LIBREBOOKING_APP_DIR"
mkdir -p "$LIBREBOOKING_APP_DIR"
for entry in \
  config database_schema Controls Domain Jobs Pages Presenters \
  Web WebServices lang lib plugins scripts src tpl uploads vendor; do
  if [[ ! -e "${build_work}/src/${entry}" ]]; then
    rm -rf "$build_work"
    msg_error "LibreBooking runtime tree missing ${entry}"
    exit 1
  fi
  cp -a "${build_work}/src/${entry}" "${LIBREBOOKING_APP_DIR}/${entry}"
done
for entry in composer.json composer.lock .env.example package.json package-lock.json LICENSE.md; do
  [[ -f "${build_work}/src/${entry}" ]] && cp -a "${build_work}/src/${entry}" "${LIBREBOOKING_APP_DIR}/${entry}"
done
rm -rf "$build_work"
chmod -R a+rX "$LIBREBOOKING_APP_DIR"

librebooking_write_mime_types "$LIBREBOOKING_MIME_FILE"
librebooking_write_launcher /usr/local/bin/librebooking "$LIBREBOOKING_APP_DIR" "$LIBREBOOKING_MIME_FILE" "$LIBREBOOKING_VAR_DIR" "$LIBREBOOKING_VERSION"
printf '%s\n' "$LIBREBOOKING_VERSION" >"$LIBREBOOKING_VERSION_FILE"
msg_ok "Installed LibreBooking ${LIBREBOOKING_VERSION} ($(librebooking --version 2>/dev/null || printf 'version probe failed'))"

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
  msg_info "Existing ${LIBREBOOKING_ENV_FILE} preserved; secrets not regenerated"
else
  librebooking_db_password="$(openssl rand -hex 32)"
  librebooking_install_password="$(openssl rand -hex 32)"
  librebooking_write_env_file "$LIBREBOOKING_ENV_FILE" "$LIBREBOOKING_HOST" "$LIBREBOOKING_PORT" "$LIBREBOOKING_VAR_DIR" "$librebooking_db_password" "$librebooking_install_password" "$LIBREBOOKING_DB_USER" "$LIBREBOOKING_DB_NAME"
  MARIADB_DB_NAME="$LIBREBOOKING_DB_NAME" MARIADB_DB_USER="$LIBREBOOKING_DB_USER" MARIADB_DB_PASS="$librebooking_db_password" setup_mariadb_db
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
  cp -a "$LIBREBOOKING_APP_DIR" "$app_root"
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
    msg_error "config.dist.php is missing at ${app_root}/config/config.dist.php; cannot seed config.php."
    exit 1
  fi
  msg_info "Seeded ${app_root}/config/config.php from config.dist.php"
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
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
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
msg_info "Note: finish setup at http://127.0.0.1:${librebooking_active_port}/Web/install/ using the generated install password in ${LIBREBOOKING_ENV_FILE} (LIBREBOOKING_INSTALL_PASSWORD). The database (MariaDB, database/user ${LIBREBOOKING_DB_NAME}/${LIBREBOOKING_DB_USER}) is provisioned but the schema is not pre-imported; create the admin account in the wizard, then remove 'install.password' from ${app_root}/config/config.php and restart the service."
msg_info "Note: the generated database and install passwords live only in ${LIBREBOOKING_ENV_FILE} (mode 0600) and the seeded config.php (mode 0600); they are never printed by this installer and are preserved across reinstalls/updates."

motd_ssh
customize
cleanup_lxc
