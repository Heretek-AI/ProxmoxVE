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
#   ITOP_VERSION       Release version to install (default: latest from
#                      Combodo/iTop GitHub Releases, or an exact version
#                      such as 3.3.0-1)
#   ITOP_HOST          Listen address written to the env file as
#                      ITOP_HOST (default: var_itop_host from the ct
#                      script, else 127.0.0.1. Set 0.0.0.0 or a LAN
#                      address only behind a TLS reverse proxy: nginx
#                      speaks plain HTTP.)
#   ITOP_PORT          Listen port (default: var_itop_port from the ct
#                      script, else 18050)
# iTop is a PHP ITSM/CMDB web application (AGPL-3.0-only). Downloads
# upstream's official iTop-*.zip release asset directly from Combodo/iTop
# GitHub Releases into /opt/itop/app/web and installs /usr/local/bin/itop
# supervising nginx + php-fpm. The launcher materializes a mutable copy
# of that tree at ITOP_VAR/web on first start because iTop hardcodes
# conf/production/, data/, log/, env-*/ and extensions/ inside APPROOT.
# This installer provisions Debian 13 php8.4 (iTop 3.3 supports PHP
# 8.2-8.4 only) with mysqli/simplexml/soap/zip/mbstring/gd/curl,
# nginx, graphviz (dot) and MariaDB (database/user "itop", password
# generated once into mode-0600 files, never printed and never
# regenerated over an existing env file).
ITOP_VERSION="${ITOP_VERSION:-latest}"
ITOP_HOST="${ITOP_HOST:-${var_itop_host:-127.0.0.1}}"
ITOP_PORT="${ITOP_PORT:-${var_itop_port:-18050}}"
ITOP_REPO="Combodo/iTop"
ITOP_ROOT="/opt/itop"
ITOP_APP_WEB="/opt/itop/app/web"
ITOP_SHARE_DIR="/opt/itop/share"
ITOP_VERSION_FILE="/opt/itop/.version"
ITOP_ENV_FILE="/opt/itop/itop.env"
ITOP_CREDS_FILE="/root/itop-db-credentials.txt"
ITOP_VAR_DIR="/opt/itop/var/itop"
ITOP_DB_NAME="itop"
ITOP_DB_USER="itop"
ITOP_DB_HOST="127.0.0.1"
ITOP_DB_PORT="3306"
ITOP_GRAPHVIZ_DOT="/usr/bin/dot"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else never reaches the env file.
itop_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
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
if [[ "$ITOP_VERSION" != "latest" && (! "$ITOP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ITOP_VERSION" == *".."*) ]]; then
  msg_error "Invalid ITOP_VERSION value: $ITOP_VERSION (expected 'latest' or an exact version such as 3.3.0-1)"
  exit 1
fi

itop_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ITOP_ENV_FILE" 2>/dev/null | tail -n 1
}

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

# Grant the TCP 127.0.0.1 account the setup wizard uses (PHP mysqli
# connecting to 127.0.0.1 over TCP). Statements travel on stdin.
itop_grant_tcp_db_user() {
  local db_password="$1"
  MYSQL_HISTFILE=/dev/null $STD mariadb -u root <<EOSQL
CREATE USER IF NOT EXISTS '${ITOP_DB_USER}'@'127.0.0.1' IDENTIFIED BY '${db_password}';
GRANT ALL PRIVILEGES ON ${ITOP_DB_NAME}.* TO '${ITOP_DB_USER}'@'127.0.0.1';
FLUSH PRIVILEGES;
EOSQL
}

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
  mariadb-client \
  nginx \
  graphviz \
  unzip \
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
systemctl disable --now nginx php8.4-fpm >/dev/null 2>&1 || true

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

msg_info "Downloading iTop release from GitHub"
if [[ "$ITOP_VERSION" == "latest" ]]; then
  itop_api_url="https://api.github.com/repos/${ITOP_REPO}/releases/latest"
else
  itop_api_url="https://api.github.com/repos/${ITOP_REPO}/releases/tags/${ITOP_VERSION#v}"
fi
itop_release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$itop_api_url")"
itop_resolved_tag="$(printf '%s' "$itop_release_json" | jq -r '.tag_name // empty')"
itop_resolved_ver="${itop_resolved_tag#v}"
itop_asset_url="$(printf '%s' "$itop_release_json" | jq -r '.assets[] | select(.name | test("^iTop-.*\\.zip$")) | .browser_download_url' | head -n 1)"
itop_asset_sha256="$(printf '%s' "$itop_release_json" | jq -r '.assets[] | select(.name | test("^iTop-.*\\.zip$")) | .digest // empty' | head -n 1)"
if [[ -z "$itop_resolved_ver" || -z "$itop_asset_url" ]]; then
  msg_error "Failed to resolve iTop release zip from ${itop_api_url}"
  exit 1
fi
itop_tmp_dir="$(mktemp -d /tmp/itop-install.XXXXXX)"
itop_zip="${itop_tmp_dir}/itop.zip"
itop_extract="${itop_tmp_dir}/extract"
mkdir -p "$itop_extract"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$itop_zip" "$itop_asset_url"; then
  rm -rf "$itop_tmp_dir"
  msg_error "Failed to download iTop zip from ${itop_asset_url}"
  exit 1
fi
if [[ "$itop_asset_sha256" == sha256:* ]]; then
  itop_expected_hex="${itop_asset_sha256#sha256:}"
  if ! printf '%s  %s\n' "$itop_expected_hex" "$itop_zip" | sha256sum -c --status; then
    rm -rf "$itop_tmp_dir"
    msg_error "SHA-256 verification failed for downloaded iTop zip"
    exit 1
  fi
  unset itop_expected_hex
fi
unzip -q "$itop_zip" -d "$itop_extract"
if [[ ! -f "${itop_extract}/web/index.php" || ! -f "${itop_extract}/web/setup/index.php" ]]; then
  rm -rf "$itop_tmp_dir"
  msg_error "Extracted iTop zip missing web/index.php or web/setup/index.php"
  exit 1
fi
rm -rf -- "$ITOP_APP_WEB"
mkdir -p "$(dirname "$ITOP_APP_WEB")" "$ITOP_SHARE_DIR" "$ITOP_VAR_DIR"
mv -f -- "${itop_extract}/web" "$ITOP_APP_WEB"
printf '%s\n' "$itop_resolved_ver" >"$ITOP_VERSION_FILE"
rm -rf "$itop_tmp_dir"
unset itop_api_url itop_release_json itop_resolved_tag itop_asset_url itop_asset_sha256 itop_tmp_dir itop_zip itop_extract
msg_ok "Installed iTop ${itop_resolved_ver}"
unset itop_resolved_ver

msg_info "Writing nginx mime types and iTop launcher"
cat <<'MIME_EOF' >"${ITOP_SHARE_DIR}/nginx-mime.types"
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
    image/svg+xml svg svgz;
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
MIME_EOF

cat <<'LAUNCHER_EOF' >/usr/local/bin/itop
#!/usr/bin/env bash
set -euo pipefail

ITOP_ROOT="/opt/itop"
ITOP_APP_WEB="${ITOP_ROOT}/app/web"
ITOP_SHARE="${ITOP_ROOT}/share"
ITOP_VERSION_FILE="${ITOP_ROOT}/.version"
ITOP_PHP="php"
ITOP_PHP_FPM="php-fpm"
ITOP_NGINX="nginx"
ITOP_VAR="${ITOP_VAR:-/opt/itop/var/itop}"
ITOP_PORT="${ITOP_PORT:-18050}"
ITOP_HOST="${ITOP_HOST:-127.0.0.1}"

case "${1:-}" in
  -h|--help)
    printf 'Usage: itop [--help|--version]\n'
    exit 0
    ;;
  --version)
    ver="$(cat "$ITOP_VERSION_FILE" 2>/dev/null || echo unknown)"
    printf 'itop %s\n' "$ver"
    exit 0
    ;;
  "")
    ;;
  *)
    printf 'itop: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

if [[ ! "$ITOP_PORT" =~ ^[0-9]+$ ]] || [[ ! "$ITOP_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'itop: error: invalid ITOP_HOST/ITOP_PORT\n' >&2
  exit 1
fi

itop_web_src="$ITOP_APP_WEB"
itop_web_root="$ITOP_VAR/web"
itop_web_marker="$itop_web_root/.itop-tree-complete"
itop_web_staging=""
itop_lock_path="$ITOP_VAR/.web-init.lock"
itop_reap_path="$ITOP_VAR/.web-init.reap"
itop_lock_held=0

itop_lock_release() {
  if (( itop_lock_held )); then
    if [[ "$(readlink "$itop_lock_path" 2>/dev/null || true)" == "$$" ]]; then
      rm -f "$itop_lock_path"
    fi
    itop_lock_held=0
  fi
}

itop_lock_acquire() {
  local holder reaper
  while ! ln -s "$$" "$itop_lock_path" 2>/dev/null; do
    holder="$(readlink "$itop_lock_path" 2>/dev/null || true)"
    if [[ -z "$holder" ]]; then
      continue
    fi
    if kill -0 "$holder" 2>/dev/null; then
      sleep 0.1
      continue
    fi
    if ln -s "$$" "$itop_reap_path" 2>/dev/null; then
      holder="$(readlink "$itop_lock_path" 2>/dev/null || true)"
      if [[ -n "$holder" ]] && ! kill -0 "$holder" 2>/dev/null; then
        rm -f "$itop_lock_path"
      fi
      rm -f "$itop_reap_path"
    else
      reaper="$(readlink "$itop_reap_path" 2>/dev/null || true)"
      if [[ -n "$reaper" ]] && ! kill -0 "$reaper" 2>/dev/null; then
        rm -f "$itop_reap_path"
      else
        sleep 0.1
      fi
    fi
  done
  itop_lock_held=1
}

# shellcheck disable=SC2329
itop_staging_cleanup() {
  if [[ -n "$itop_web_staging" ]]; then
    rm -rf "$itop_web_staging"
  fi
  itop_lock_release
}

trap itop_staging_cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
mkdir -p "$ITOP_VAR"
itop_lock_acquire
if [[ ! -f "$itop_web_marker" ]]; then
  if [[ -e "$itop_web_root" ]]; then
    printf 'itop: error: %s exists without completion marker\n' "$itop_web_root" >&2
    exit 1
  fi
  for itop_stale in "$ITOP_VAR"/.web-staging-*; do
    [[ -e "$itop_stale" ]] && rm -rf "$itop_stale"
  done
  itop_web_staging="$ITOP_VAR/.web-staging-$$"
  rm -rf "$itop_web_staging"
  cp -a "$itop_web_src" "$itop_web_staging" \
    && : > "$itop_web_staging/.itop-tree-complete" \
    && mv "$itop_web_staging" "$itop_web_root"
  itop_web_staging=""
fi
itop_lock_release

mkdir -p "$itop_web_root/conf/production" "$itop_web_root/data" \
  "$itop_web_root/log" "$itop_web_root/extensions"
chmod 700 "$itop_web_root/conf/production" "$itop_web_root/data"
itop_web_root="$(cd "$itop_web_root" && pwd -P)"
run_dir="$ITOP_VAR/run"
mkdir -p "$run_dir/nginx/logs" "$run_dir/nginx/tmp/client_body" \
  "$run_dir/nginx/tmp/proxy" "$run_dir/nginx/tmp/fastcgi" \
  "$run_dir/nginx/tmp/uwsgi" "$run_dir/nginx/tmp/scgi" \
  "$run_dir/logs"
chmod 700 "$run_dir"
run_dir="$(cd "$run_dir" && pwd -P)"

itop_user="$(id -un)"
itop_group="$(id -gn)"
cp "${ITOP_SHARE}/nginx-mime.types" "$run_dir/nginx/mime.types"

cat > "$run_dir/nginx/nginx.conf" <<EOF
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
        listen ${ITOP_HOST}:${ITOP_PORT};
        server_name localhost;
        root "$itop_web_root";
        index index.php;
        location ~* ^/(conf|data|log)/ { return 404; }
        location ~* ^/env-[^/]+/.+\.(css|scss|js|map|png|bmp|gif|jpe?g|svg|tiff|woff2?|ttf|eot|ico|avif|html)$ { try_files \$uri =404; }
        location ~* ^/env-[^/]+/ { return 404; }
        location ~* ^/setup/unattended-install/ { return 404; }
        location ~* ^/setup/permissions-test-folder/ { return 404; }
        location ~ ^/(datamodels|extensions)/.*\.(css|scss|js|map|png|bmp|gif|jpe?g|svg|tiff|woff2?|ttf|eot|html)$ { try_files \$uri =404; }
        location ~ ^/(lib|node_modules)/.*\.(css|scss|js|map|png|bmp|gif|jpe?g|svg|tiff|woff2?|ttf|eot)$ { try_files \$uri =404; }
        location ~* ^/(datamodels|extensions|lib|node_modules)/ { return 404; }
        location ~* ^(.+\.php)(/|$) {
            fastcgi_split_path_info ^(.+\.php)(/.*)$;
            fastcgi_pass "unix:$run_dir/php-fpm.sock";
            fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
            fastcgi_param PATH_INFO \$fastcgi_path_info;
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
        location / { try_files \$uri \$uri/ =404; }
    }
}
EOF

cat > "$run_dir/php-fpm.conf" <<EOF
pid = "$run_dir/php-fpm.pid"
error_log = "$run_dir/logs/php-fpm.log"
daemonize = no
[itop]
user = $itop_user
group = $itop_group
listen = $run_dir/php-fpm.sock
listen.owner = $itop_user
listen.group = $itop_group
listen.mode = 0600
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
EOF

php_fpm_pid=""
nginx_pid=""
# shellcheck disable=SC2329
itop_cleanup() {
  local pid
  local job_pids
  itop_staging_cleanup
  job_pids="$(jobs -p)"
  # shellcheck disable=SC2086
  for pid in "$php_fpm_pid" "$nginx_pid" $job_pids; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
}
itop_dead() {
  local st
  st="$(ps -p "$1" -o stat= 2>/dev/null || true)"
  [[ -z "$st" || "$st" == *Z* ]]
}
trap itop_cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

"$ITOP_PHP_FPM" -y "$run_dir/php-fpm.conf" &
php_fpm_pid=$!
"$ITOP_NGINX" -c "$run_dir/nginx/nginx.conf" -p "$run_dir/nginx" -g 'daemon off;' &
nginx_pid=$!

set +e
rc=1
while :; do
  if itop_dead "$php_fpm_pid"; then
    wait "$php_fpm_pid" 2>/dev/null
    rc=$?
    break
  fi
  if itop_dead "$nginx_pid"; then
    wait "$nginx_pid" 2>/dev/null
    rc=$?
    break
  fi
  sleep 1
done
set -e
kill "$php_fpm_pid" "$nginx_pid" 2>/dev/null || true
wait "$php_fpm_pid" 2>/dev/null || true
wait "$nginx_pid" 2>/dev/null || true
trap - EXIT INT TERM
exit "$rc"
LAUNCHER_EOF
chmod 0755 /usr/local/bin/itop
msg_ok "Created iTop launcher ($(itop --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Creating iTop service user"
if ! id -u itop >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /opt/itop --shell /usr/sbin/nologin itop
fi
mkdir -p "$ITOP_VAR_DIR"
chown -R "itop:itop" "$ITOP_ROOT"
chmod 700 "$ITOP_VAR_DIR"
msg_ok "Created iTop service user"

msg_info "Seeding iTop service environment and MariaDB database"
if [[ -s "$ITOP_ENV_FILE" ]]; then
  msg_info "Existing ${ITOP_ENV_FILE} preserved; database password not regenerated"
else
  itop_db_password="$(openssl rand -hex 32)"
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
msg_info "Note: /usr/bin/update refreshes /opt/itop/app/web and probes with rollback, while preserving the live web tree at /opt/itop/var/itop/web; follow the manual live-tree upgrade procedure (replace code preserving conf/, data/, log/, extensions/, env-*/ and .itop-tree-complete, then run the upgrade wizard at /setup/) to update the configured instance."

motd_ssh
customize
cleanup_lxc
