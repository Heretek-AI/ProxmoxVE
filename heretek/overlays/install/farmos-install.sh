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
#   FARMOS_VERSION   Release version to install (default: latest from
#                    farmOS/farmOS GitHub Releases, or an exact version
#                    such as 3.5.13)
#   FARMOS_HOST      Listen address written to the service env file as
#                    FARMOS_HOST (default: var_farmos_host from the ct
#                    script, else 127.0.0.1. Set 0.0.0.0 or a LAN
#                    address only behind a TLS reverse proxy: farmOS
#                    speaks plain HTTP.)
#   FARMOS_PORT      Listen port (default: var_farmos_port from the ct
#                    script, else 18130; upstream's Docker image
#                    serves Apache on port 80)
# PostgreSQL 16 runs in this container (setup_postgresql /
# setup_postgresql_db); PHP 8.3 FPM is installed through setup_php and
# nginx via apt. Downloads upstream's prebuilt farmOS-<ver>.tar.gz
# release directly from GitHub Releases (ships web/ + vendor/ + drush;
# no Composer build needed), installs /usr/local/bin/farmos to manage
# nginx + php-fpm over a Unix socket, generates the database password
# and Drupal hash_salt once into /opt/farmos/farmos.env (mode 0600),
# seeds settings.php (mode 0600), and runs 'farmos drush site:install
# farm' once with a generated admin password stored only in
# /root/farmos-credentials.txt (mode 0600).
FARMOS_VERSION="${FARMOS_VERSION:-latest}"
FARMOS_HOST="${FARMOS_HOST:-${var_farmos_host:-127.0.0.1}}"
FARMOS_PORT="${FARMOS_PORT:-${var_farmos_port:-18130}}"
FARMOS_REPO="farmOS/farmOS"
FARMOS_DIR="/opt/farmos"
FARMOS_APP_SRC="/opt/farmos/app-src"
FARMOS_SHARE_DIR="/opt/farmos/share"
FARMOS_VERSION_FILE="/opt/farmos/.version"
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
if [[ "$FARMOS_VERSION" != "latest" && (! "$FARMOS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$FARMOS_VERSION" == *".."*) ]]; then
  msg_error "Invalid FARMOS_VERSION value: $FARMOS_VERSION (expected 'latest' or an exact version such as 3.5.13)"
  exit 1
fi

farmos_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FARMOS_ENV_FILE" 2>/dev/null | tail -n 1
}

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
# (Drupal) is installed and serving.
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
$STD apt-get install -y ca-certificates curl jq nginx openssl
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.3 (FPM)"
PHP_VERSION="8.3" PHP_FPM="YES" setup_php
msg_ok "Installed PHP 8.3 (FPM)"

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
systemctl disable --now nginx php8.3-fpm >/dev/null 2>&1 || true

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Downloading farmOS release from GitHub"
if [[ "$FARMOS_VERSION" == "latest" ]]; then
  farmos_api_url="https://api.github.com/repos/${FARMOS_REPO}/releases/latest"
else
  farmos_api_url="https://api.github.com/repos/${FARMOS_REPO}/releases/tags/${FARMOS_VERSION#v}"
fi
farmos_release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$farmos_api_url")"
farmos_resolved_tag="$(printf '%s' "$farmos_release_json" | jq -r '.tag_name // empty')"
farmos_resolved_ver="${farmos_resolved_tag#v}"
farmos_asset_url="$(printf '%s' "$farmos_release_json" | jq -r '.assets[] | select(.name | test("^farmOS-.*\\.tar\\.gz$")) | .browser_download_url' | head -n 1)"
farmos_asset_sha256="$(printf '%s' "$farmos_release_json" | jq -r '.assets[] | select(.name | test("^farmOS-.*\\.tar\\.gz$")) | .digest // empty' | head -n 1)"
if [[ -z "$farmos_resolved_ver" || -z "$farmos_asset_url" ]]; then
  msg_error "Failed to resolve farmOS release tarball from ${farmos_api_url}"
  exit 1
fi
farmos_tmp_dir="$(mktemp -d /tmp/farmos-install.XXXXXX)"
farmos_tarball="${farmos_tmp_dir}/farmos.tar.gz"
farmos_extract="${farmos_tmp_dir}/extract"
mkdir -p "$farmos_extract"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$farmos_tarball" "$farmos_asset_url"; then
  rm -rf "$farmos_tmp_dir"
  msg_error "Failed to download farmOS tarball from ${farmos_asset_url}"
  exit 1
fi
if [[ "$farmos_asset_sha256" == sha256:* ]]; then
  farmos_expected_hex="${farmos_asset_sha256#sha256:}"
  if ! printf '%s  %s\n' "$farmos_expected_hex" "$farmos_tarball" | sha256sum -c --status; then
    rm -rf "$farmos_tmp_dir"
    msg_error "SHA-256 verification failed for farmOS tarball"
    exit 1
  fi
  unset farmos_expected_hex
fi
tar -xzf "$farmos_tarball" -C "$farmos_extract"
if [[ -f "${farmos_extract}/web/index.php" ]]; then
  farmos_src_root="$farmos_extract"
elif [[ -f "${farmos_extract}/farmOS/web/index.php" ]]; then
  farmos_src_root="${farmos_extract}/farmOS"
elif [[ -f "${farmos_extract}/farmos/web/index.php" ]]; then
  farmos_src_root="${farmos_extract}/farmos"
else
  farmos_src_root="$(find "$farmos_extract" -maxdepth 2 -name index.php -path '*/web/index.php' -exec dirname {} \; | head -n 1)"
  [[ -n "$farmos_src_root" ]] && farmos_src_root="$(dirname "$farmos_src_root")"
fi
if [[ -z "$farmos_src_root" || ! -f "${farmos_src_root}/web/index.php" || ! -f "${farmos_src_root}/vendor/autoload.php" ]]; then
  rm -rf "$farmos_tmp_dir"
  msg_error "Extracted farmOS archive missing web/index.php or vendor/autoload.php"
  exit 1
fi
rm -rf -- "$FARMOS_APP_SRC"
mkdir -p "$FARMOS_APP_SRC" "$FARMOS_SHARE_DIR" "$FARMOS_VAR_DIR"
for entry in web vendor composer.json composer.lock; do
  [[ -e "${farmos_src_root}/${entry}" ]] && cp -a "${farmos_src_root}/${entry}" "${FARMOS_APP_SRC}/"
done
printf '%s\n' "$farmos_resolved_ver" >"$FARMOS_VERSION_FILE"
rm -rf "$farmos_tmp_dir"
unset farmos_api_url farmos_release_json farmos_resolved_tag farmos_asset_url farmos_asset_sha256 farmos_tmp_dir farmos_tarball farmos_extract farmos_src_root
msg_ok "Installed farmOS v${farmos_resolved_ver}"
unset farmos_resolved_ver

msg_info "Writing nginx mime types and farmOS launcher"
cat <<'MIME_EOF' >"${FARMOS_SHARE_DIR}/nginx-mime.types"
types {
    text/html html htm shtml;
    text/css css;
    text/xml xml;
    text/plain txt md;
    text/javascript js mjs;
    application/json json map;
    application/ld+json jsonld;
    application/manifest+json webmanifest;
    application/pdf pdf;
    application/wasm wasm;
    application/octet-stream bin exe dll deb dmg iso img msi;
    image/gif gif;
    image/jpeg jpeg jpg;
    image/png png;
    image/svg+xml svg svgz;
    image/webp webp;
    image/avif avif;
    image/x-icon ico;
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

cat <<'LAUNCHER_EOF' >/usr/local/bin/farmos
#!/usr/bin/env bash
set -euo pipefail

FARMOS_ROOT="/opt/farmos"
FARMOS_APP_SRC="${FARMOS_ROOT}/app-src"
FARMOS_SHARE="${FARMOS_ROOT}/share"
FARMOS_VERSION_FILE="${FARMOS_ROOT}/.version"
FARMOS_PHP="php"
FARMOS_PHP_FPM="php-fpm"
FARMOS_NGINX="nginx"
FARMOS_VAR_DEFAULT="${FARMOS_ROOT}/var/farmos"

farmos_usage() {
  cat <<'USAGE'
Usage: farmos [command]

  (no command) / serve   serve farmOS (nginx + php-fpm) in the foreground
  drush [args...]        run Drush against the prepared farmOS app
  --version              print the installed farmOS version
  --help                 show this help
USAGE
}

farmos_load_env_file() {
  [[ -n "${FARMOS_ENV_FILE:-}" ]] || return 0
  if [[ ! -f "$FARMOS_ENV_FILE" ]]; then
    printf 'farmos: FARMOS_ENV_FILE not found: %s\n' "$FARMOS_ENV_FILE" >&2
    return 1
  fi
  local env_mode
  env_mode="$(stat -c '%a' -- "$FARMOS_ENV_FILE")" || return 1
  if [[ "${env_mode: -2}" != "00" ]]; then
    printf 'farmos: FARMOS_ENV_FILE must not be group/world accessible (chmod 600 %s)\n' "$FARMOS_ENV_FILE" >&2
    return 1
  fi
  local env_line env_key env_val
  while IFS= read -r env_line || [[ -n "$env_line" ]]; do
    env_line="${env_line%$'\r'}"
    [[ -z "$env_line" || "$env_line" == \#* ]] && continue
    if [[ "$env_line" != *=* ]]; then
      printf 'farmos: invalid line in %s (expected KEY=value)\n' "$FARMOS_ENV_FILE" >&2
      return 1
    fi
    env_key="${env_line%%=*}"
    env_val="${env_line#*=}"
    if [[ ! "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      printf 'farmos: invalid variable name in %s: %s\n' "$FARMOS_ENV_FILE" "$env_key" >&2
      return 1
    fi
    export "$env_key=$env_val"
  done < "$FARMOS_ENV_FILE"
}

farmos_host_valid() {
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

farmos_prepare_app() {
  local src="$FARMOS_APP_SRC"
  local app="$FARMOS_VAR/app"
  local sites="$FARMOS_VAR/sites"
  if [[ ! -d "$src/web" || ! -f "$src/vendor/autoload.php" ]]; then
    printf 'farmos: app tree missing at %s\n' "$src" >&2
    return 1
  fi
  mkdir -p "$FARMOS_VAR" "$sites"
  if [[ ! -f "$sites/default/default.settings.php" && ! -f "$sites/default/settings.php" ]]; then
    cp -a "$src/web/sites/." "$sites/"
  fi
  mkdir -p "$sites/default/files" "$sites/default/private/files"
  chmod 700 "$sites/default/private/files" 2>/dev/null || true
  local want
  want="$(cat "${FARMOS_ROOT}/.target-version" 2>/dev/null || cat "$FARMOS_VERSION_FILE" 2>/dev/null || echo unknown)"
  local stamp="$app/.farmos-version"
  if [[ ! -d "$app" || ! -f "$stamp" || "$(cat "$stamp" 2>/dev/null || true)" != "$want" ]]; then
    local staging="$FARMOS_VAR/.app.new.$$"
    local old="$FARMOS_VAR/.app.old.$$"
    rm -rf -- "$staging" "$old"
    mkdir -p "$staging"
    cp -a "$src/." "$staging/"
    rm -rf -- "$staging/web/sites"
    ln -s ../../sites "$staging/web/sites"
    printf '%s\n' "$want" > "$staging/.farmos-version"
    if [[ -d "$app" ]]; then
      mv -- "$app" "$old"
    fi
    mv -- "$staging" "$app"
    rm -rf -- "$old"
  fi
}

farmos_nginx_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '%s' "$value"
}

farmos_render_configs() {
  local run_dir="$1" host="$2" port="$3" sock="$4" app_root="$5"
  local esc_run esc_app
  esc_run="$(farmos_nginx_escape "$run_dir")"
  esc_app="$(farmos_nginx_escape "$app_root")"
  cp "$FARMOS_SHARE/nginx-mime.types" "$run_dir/mime.types"
  cat > "$run_dir/php-fpm.conf" <<EOF
[global]
pid = ${run_dir}/php-fpm.pid
error_log = ${run_dir}/logs/php-fpm-error.log
daemonize = no
log_level = notice

[farmos]
listen = ${sock}
listen.mode = 0660
pm = dynamic
pm.max_children = 5
pm.start_servers = 1
pm.min_spare_servers = 1
pm.max_spare_servers = 3
catch_workers_output = yes
decorate_workers_output = no
clear_env = no
php_admin_value[memory_limit] = 256M
php_admin_value[max_execution_time] = 240
php_admin_value[max_input_time] = 240
php_admin_value[max_input_vars] = 5000
php_admin_value[post_max_size] = 100M
php_admin_value[upload_max_filesize] = 100M
php_admin_value[expose_php] = Off
php_admin_value[realpath_cache_size] = 4096K
php_admin_value[realpath_cache_ttl] = 3600
php_admin_flag[log_errors] = on
EOF
  local nginx_user=""
  if [[ "$(id -u)" == "0" ]]; then
    nginx_user="user root root;"
  fi
  cat > "$run_dir/nginx.conf" <<EOF
pid "${esc_run}/nginx.pid";
error_log "${esc_run}/logs/error.log";
${nginx_user}
worker_processes 1;
events { worker_connections 1024; }
http {
    access_log "${esc_run}/logs/access.log";
    client_body_temp_path "${esc_run}/tmp/client_body";
    proxy_temp_path "${esc_run}/tmp/proxy";
    fastcgi_temp_path "${esc_run}/tmp/fastcgi";
    uwsgi_temp_path "${esc_run}/tmp/uwsgi";
    scgi_temp_path "${esc_run}/tmp/scgi";
    include "${esc_run}/mime.types";
    default_type application/octet-stream;
    sendfile on;
    keepalive_timeout 65;
    server_tokens off;
    client_max_body_size 100m;
    fastcgi_read_timeout 240s;
    server {
        listen ${host}:${port};
        server_name _;
        root "${esc_app}";
        index index.php;
        location = /favicon.ico { access_log off; log_not_found off; }
        location = /robots.txt { allow all; log_not_found off; access_log off; }
        location ~ ^/sites/.*/private/ { return 403; }
        location ~ ^/sites/[^/]+/files/.*\.php$ { deny all; }
        location ~ ^/(?:core|modules|profiles|themes)/.*\.(?:txt|md|php|inc|install|module|profile|po|sh|sql|twig|yml|bak|orig|swp)$ { deny all; }
        location ~* /\.(?!well-known) { deny all; }
        location ~ ^/sites/.*/files/styles/ { try_files \$uri @rewrite; }
        location ~ ^(/[a-z\-]+)?/system/files/ { try_files \$uri /index.php?\$query_string; }
        location @rewrite { rewrite ^ /index.php; }
        location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|svgz|webp|avif|woff|woff2|ttf|otf|eot)$ {
            try_files \$uri @rewrite;
            expires max;
            log_not_found off;
        }
        location ~ \.php$ {
            try_files \$uri =404;
            fastcgi_split_path_info ^(.+?\.php)(/.*)$;
            fastcgi_param QUERY_STRING \$query_string;
            fastcgi_param REQUEST_METHOD \$request_method;
            fastcgi_param CONTENT_TYPE \$content_type;
            fastcgi_param CONTENT_LENGTH \$content_length;
            fastcgi_param SCRIPT_NAME \$fastcgi_script_name;
            fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
            fastcgi_param REQUEST_URI \$request_uri;
            fastcgi_param DOCUMENT_URI \$document_uri;
            fastcgi_param DOCUMENT_ROOT \$document_root;
            fastcgi_param SERVER_PROTOCOL \$server_protocol;
            fastcgi_param REQUEST_SCHEME \$scheme;
            fastcgi_param HTTPS \$https if_not_empty;
            fastcgi_param GATEWAY_INTERFACE CGI/1.1;
            fastcgi_param SERVER_SOFTWARE nginx/\$nginx_version;
            fastcgi_param REMOTE_ADDR \$remote_addr;
            fastcgi_param REMOTE_PORT \$remote_port;
            fastcgi_param SERVER_ADDR \$server_addr;
            fastcgi_param SERVER_PORT \$server_port;
            fastcgi_param SERVER_NAME \$server_name;
            fastcgi_param HTTP_PROXY "";
            fastcgi_pass unix:${sock};
            fastcgi_buffers 16 16k;
            fastcgi_buffer_size 32k;
        }
        location / {
            try_files \$uri /index.php?\$query_string;
        }
    }
}
EOF
}

farmos_start_server() {
  local host="$1" port="$2"
  farmos_prepare_app
  local run_dir="$FARMOS_VAR/run"
  mkdir -p "$run_dir/logs" "$run_dir/tmp/client_body" \
    "$run_dir/tmp/proxy" "$run_dir/tmp/fastcgi" \
    "$run_dir/tmp/uwsgi" "$run_dir/tmp/scgi"
  run_dir="$(cd "$run_dir" && pwd -P)"
  local sock="$run_dir/php-fpm.sock"
  farmos_render_configs "$run_dir" "$host" "$port" "$sock" "$FARMOS_VAR/app/web"
  rm -f "$sock"
  local -a fpm_args
  fpm_args=(-F -y "$run_dir/php-fpm.conf")
  if [[ "$(id -u)" == "0" ]]; then
    fpm_args=(-F -y "$run_dir/php-fpm.conf" -R)
  fi
  "$FARMOS_PHP_FPM" "${fpm_args[@]}" &
  local fpm_pid=$!
  "$FARMOS_NGINX" -c "$run_dir/nginx.conf" -p "$run_dir" -g 'daemon off;' &
  local nginx_pid=$!
  local stopping=0
  trap 'stopping=1; kill -TERM "$fpm_pid" "$nginx_pid" 2>/dev/null || true' TERM INT
  while kill -0 "$fpm_pid" 2>/dev/null && kill -0 "$nginx_pid" 2>/dev/null; do
    sleep 1
  done
  if ((stopping == 0)); then
    kill -TERM "$fpm_pid" "$nginx_pid" 2>/dev/null || true
  fi
  local rc=0
  wait "$fpm_pid" 2>/dev/null || rc=1
  wait "$nginx_pid" 2>/dev/null || rc=1
  if ((stopping == 1)); then
    exit 0
  fi
  exit "$rc"
}

case "${1:-}" in
-h | --help | help)
  farmos_usage
  exit 0
  ;;
--version | version)
  ver="$(cat "$FARMOS_VERSION_FILE" 2>/dev/null || echo unknown)"
  printf 'farmos %s\n' "$ver"
  exit 0
  ;;
drush)
  shift
  farmos_load_env_file
  FARMOS_VAR="${FARMOS_VAR:-$FARMOS_VAR_DEFAULT}"
  mkdir -p "$FARMOS_VAR"
  FARMOS_VAR="$(cd "$FARMOS_VAR" && pwd -P)"
  farmos_prepare_app
  cd "$FARMOS_VAR/app"
  exec "$FARMOS_PHP" -d memory_limit=256M vendor/bin/drush "$@"
  ;;
"" | serve | start)
  ;;
*)
  printf 'farmos: unknown command: %s (try --help)\n' "$1" >&2
  exit 2
  ;;
esac

farmos_load_env_file
FARMOS_VAR="${FARMOS_VAR:-$FARMOS_VAR_DEFAULT}"
FARMOS_HOST="${FARMOS_HOST:-127.0.0.1}"
FARMOS_PORT="${FARMOS_PORT:-18130}"
if [[ ! "$FARMOS_PORT" =~ ^[0-9]+$ ]] || ((10#$FARMOS_PORT < 1 || 10#$FARMOS_PORT > 65535)); then
  printf 'farmos: invalid FARMOS_PORT: %s (expected 1-65535)\n' "$FARMOS_PORT" >&2
  exit 1
fi
FARMOS_PORT=$((10#$FARMOS_PORT))
if ! farmos_host_valid "$FARMOS_HOST"; then
  printf 'farmos: invalid FARMOS_HOST: %s\n' "$FARMOS_HOST" >&2
  exit 1
fi
mkdir -p "$FARMOS_VAR"
FARMOS_VAR="$(cd "$FARMOS_VAR" && pwd -P)"
farmos_start_server "$FARMOS_HOST" "$FARMOS_PORT"
LAUNCHER_EOF
chmod 0755 /usr/local/bin/farmos
chown -R farmos:farmos "$FARMOS_DIR"
msg_ok "Created farmOS launcher"

msg_info "Seeding farmOS secrets and PostgreSQL database"
farmos_admin_password=""
if [[ -s "$FARMOS_ENV_FILE" ]]; then
  msg_info "Existing ${FARMOS_ENV_FILE} preserved; secrets not regenerated"
  if [[ -s "$FARMOS_CREDS_FILE" ]]; then
    farmos_admin_password="$(sed -n 's/^admin password: //p' "$FARMOS_CREDS_FILE" | head -n 1)"
  fi
else
  farmos_db_password="$(openssl rand -hex 32)"
  farmos_hash_salt="$(openssl rand -hex 32)"
  farmos_admin_password="$(openssl rand -hex 16)"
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
msg_info "Note: log in at http://127.0.0.1:$(farmos_env_port)/user/login with username admin; the generated admin and PostgreSQL passwords are only in ${FARMOS_CREDS_FILE} (mode 0600, root only) and never printed. PostgreSQL 16 runs in this container; the database/user is farmos and the Drupal sites state (settings.php, files, private files) lives under ${FARMOS_VAR_DIR}/sites."
msg_info "Note: farmOS cron does not run automatically. Schedule runuser -u farmos -- env FARMOS_ENV_FILE=${FARMOS_ENV_FILE} /usr/local/bin/farmos drush cron weekly (for example in /etc/cron.d). The GEOS PHP extension built by upstream's Docker image is not included in the Debian PHP packages; farmOS runs without it but geometry calculations are less accurate."

motd_ssh
customize
cleanup_lxc
