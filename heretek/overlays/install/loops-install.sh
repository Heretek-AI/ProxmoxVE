#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/joinloops/loops-server

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/osticket-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  cron \
  curl \
  ffmpeg \
  git \
  jq \
  nginx \
  openssl \
  python3 \
  redis-server \
  supervisor
msg_ok "Installed Dependencies"

# Loops requires PHP 8.3+ (composer.json: ^8.3|^8.4|^8.5), MySQL 8.0+,
# Redis 6.0+, FFmpeg 4.5+ and Node.js 20+ (INSTALLATION.md). MariaDB from
# Debian is the MySQL-compatible server this container installs; upstream's
# Docker setup uses mysql:9. The required PHP extensions are BCMath,
# Ctype, Fileinfo, JSON, Intl, Mbstring, OpenSSL, PDO, Tokenizer, XML,
# GD or Imagick, and Redis; setup_php installs the base set, and the
# module list adds bcmath, exif, gd, imagick, pcntl and redis (phpredis
# is the REDIS_CLIENT in upstream's .env.example).
setup_mariadb
MARIADB_DB_NAME="loops" MARIADB_DB_USER="loops" setup_mariadb_db
PHP_VERSION="8.4" PHP_FPM="YES" PHP_MODULE="bcmath,exif,gd,intl,imagick,pcntl,redis" setup_php
setup_composer
NODE_VERSION="22" setup_nodejs

# Production PHP limits from upstream's INSTALLATION.md (video uploads):
# 100M upload/post, 512M memory, 300s execution. These go into the
# php-fpm php.ini that serves the app.
PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')
php_ini="/etc/php/${PHP_VER}/fpm/php.ini"
if [[ -f "${php_ini}" ]]; then
  sed -i \
    -e 's/^upload_max_filesize.*/upload_max_filesize = 100M/' \
    -e 's/^post_max_size.*/post_max_size = 100M/' \
    -e 's/^memory_limit.*/memory_limit = 512M/' \
    -e 's/^max_execution_time.*/max_execution_time = 300/' \
    "${php_ini}"
fi

# Redis holds the queue (and cache/session) connections. Bind is already
# loopback in Debian's redis.conf; requirepass adds a generated password
# that is written into Loops' .env below and into the credentials file.
msg_info "Configuring Redis"
REDIS_PASS="$(openssl rand -hex 24)"
echo "requirepass ${REDIS_PASS}" >>/etc/redis/redis.conf
$STD systemctl restart redis-server
msg_ok "Configured Redis"

msg_info "Installing Loops"
LOOPS_VERSION="v1.0.0-beta.15"
$STD git clone --branch "${LOOPS_VERSION}" --depth 1 \
  https://github.com/joinloops/loops-server.git /var/www/loops
msg_ok "Installed Loops ${LOOPS_VERSION}"

# Loops stores avatars and videos on S3 by default. INSTALLATION.md
# documents switching the `s3` disk to the local driver (files under
# storage/app/public, served from APP_URL/storage) with a single config
# change and no code modifications; this script installs that switch as
# a helper so the updater can reapply it after every release checkout.
# To use a real S3 bucket instead, revert the s3 block in
# config/filesystems.php and set the AWS_* values in .env.
msg_info "Creating Local Storage Helper"
cat <<'PYEOF' >/usr/local/bin/loops-apply-local-storage
#!/usr/bin/env python3
"""Repoint Loops' `s3` media disk at the local driver (INSTALLATION.md)."""
import pathlib
import sys

APP_DIR = pathlib.Path("/var/www/loops")
target = APP_DIR / "config" / "filesystems.php"
old_block = """        's3' => [
            'driver' => 's3',
            'key' => env('AWS_ACCESS_KEY_ID'),
            'secret' => env('AWS_SECRET_ACCESS_KEY'),
            'region' => env('AWS_DEFAULT_REGION'),
            'bucket' => env('AWS_BUCKET'),
            'url' => env('AWS_URL'),
            'endpoint' => env('AWS_ENDPOINT'),
            'use_path_style_endpoint' => env('AWS_USE_PATH_STYLE_ENDPOINT', false),
            'throw' => false,
            'options' => [
                'request_checksum_calculation' => env('AWS_REQUEST_CHECKSUM_CALCULATION', 'WHEN_SUPPORTED'),
                'response_checksum_validation' => env('AWS_RESPONSE_CHECKSUM_VALIDATION', 'WHEN_SUPPORTED'),
            ],
        ],
"""
new_block = """        's3' => [
            'driver' => 'local',
            'root' => storage_path('app/public'),
            'url' => env('APP_URL').'/storage',
            'visibility' => 'public',
            'throw' => false,
        ],
"""
if not target.is_file():
    print(f"refusing: {target} is missing", file=sys.stderr)
    sys.exit(1)
text = target.read_text()
if new_block in text:
    sys.exit(0)
if old_block not in text:
    print("refusing: upstream s3 disk block not found in config/filesystems.php", file=sys.stderr)
    sys.exit(1)
target.write_text(text.replace(old_block, new_block, 1))
print("Loops media disk repointed to local storage")
PYEOF
chmod 755 /usr/local/bin/loops-apply-local-storage
/usr/local/bin/loops-apply-local-storage
msg_ok "Created Local Storage Helper"

msg_info "Configuring Loops"
cd /var/www/loops
cp .env.example .env
APP_KEY=$(php artisan key:generate --show)
sed -i \
  -e "s|^APP_KEY=.*|APP_KEY=${APP_KEY}|" \
  -e "s|^APP_ENV=.*|APP_ENV=production|" \
  -e "s|^APP_DEBUG=.*|APP_DEBUG=false|" \
  -e "s|^APP_URL=.*|APP_URL=http://${LOCAL_IP}|" \
  -e "s|^DB_CONNECTION=.*|DB_CONNECTION=mysql|" \
  -e "s|^DB_HOST=.*|DB_HOST=127.0.0.1|" \
  -e "s|^DB_PORT=.*|DB_PORT=3306|" \
  -e "s|^DB_DATABASE=.*|DB_DATABASE=${MARIADB_DB_NAME}|" \
  -e "s|^DB_USERNAME=.*|DB_USERNAME=${MARIADB_DB_USER}|" \
  -e "s|^DB_PASSWORD=.*|DB_PASSWORD=${MARIADB_DB_PASS}|" \
  -e "s|^CACHE_STORE=.*|CACHE_STORE=redis|" \
  -e "s|^SESSION_DRIVER=.*|SESSION_DRIVER=redis|" \
  -e "s|^QUEUE_CONNECTION=.*|QUEUE_CONNECTION=redis|" \
  -e "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=\"${REDIS_PASS}\"|" \
  -e "s|^SESSION_SECURE_COOKIE=.*|SESSION_SECURE_COOKIE=false|" \
  .env
msg_ok "Configured Loops"

# PHP + frontend dependencies, per INSTALLATION.md steps 2-3 and the
# Updates section: composer install --no-dev --optimize-autoloader,
# then npm ci && npm run build (Vite frontend).
msg_info "Installing Loops Dependencies"
cd /var/www/loops
$STD composer install --no-dev --optimize-autoloader --no-interaction
$STD npm ci
$STD npm run build
msg_ok "Installed Loops Dependencies"

# File permissions per INSTALLATION.md, then the application bootstrap:
# storage:link, migrations, the docker guide's AdminSettingsSeeder,
# Passport keys and the ensure-boottime command, and Horizon's published
# config. Artisan runs as www-data so every generated file (including
# the OAuth keys under storage/) is owned by the web user.
msg_info "Setting Up Loops"
chown -R www-data:www-data /var/www/loops
chmod -R 775 /var/www/loops/storage /var/www/loops/bootstrap/cache
cd /var/www/loops
runuser -u www-data -- php artisan storage:link
runuser -u www-data -- php artisan migrate --force
runuser -u www-data -- php artisan db:seed --class=AdminSettingsSeeder --force
runuser -u www-data -- php artisan passport:keys
runuser -u www-data -- php artisan app:ensure-boottime
runuser -u www-data -- php artisan vendor:publish --provider="Laravel\Horizon\HorizonServiceProvider"
msg_ok "Set Up Loops"

# Version stamp read by check_for_gh_release in ct/loops.sh (tag without
# the leading v, matching the updater's target format).
printf '%s\n' "${LOOPS_VERSION#v}" >"${HOME:-/root}/.loops"

msg_info "Creating Updater"
# Used by update_script. Follows upstream's INSTALLATION.md Updates
# procedure (composer install, npm ci && npm run build, migrations,
# cache rebuild, restart Horizon) against a pinned release tag: the tag
# is verified to exist upstream before anything is stopped, .env is
# backed up outside the tree, the checkout is forced (discarding the
# local-storage patch, which is then reapplied), and the services are
# restarted on failure via the EXIT trap. The version stamp ~/.loops is
# written only once migrations and the cache rebuild succeed.
cat <<'UPDATE_EOF' >/usr/local/bin/loops-update
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/var/www/loops"
target="${1:-}"
if [[ -z "${target}" ]]; then
  echo "usage: loops-update <version>" >&2
  exit 1
fi
target="${target#v}"
if [[ ! "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-beta\.[0-9]+)?$ ]]; then
  echo "refusing invalid version: ${target}" >&2
  exit 1
fi
tag="v${target}"
if [[ ! -f "${APP_DIR}/artisan" ]]; then
  echo "refusing to update: ${APP_DIR}/artisan is missing" >&2
  exit 1
fi
PHP_VER="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')"
tmp="$(mktemp -d)"
stopped=0
cleanup_updater() {
  if [[ "${stopped}" -eq 1 ]]; then
    systemctl start "php${PHP_VER}-fpm" nginx supervisor 2>/dev/null || true
    supervisorctl restart loops-horizon 2>/dev/null || true
  fi
  rm -rf "${tmp}"
}
trap cleanup_updater EXIT
# Verify the pinned tag exists upstream before touching the live tree.
if ! git -C "${APP_DIR}" ls-remote --tags origin "refs/tags/${tag}" | grep -q "refs/tags/${tag}"; then
  echo "ERROR: release tag ${tag} not found upstream; refusing to update" >&2
  exit 1
fi
cp "${APP_DIR}/.env" "${tmp}/env-backup"
stopped=1
supervisorctl stop loops-horizon 2>/dev/null || true
systemctl stop "php${PHP_VER}-fpm" nginx || true
cd "${APP_DIR}" || exit 1
git fetch --tags origin
git checkout -f "${tag}"
cp "${tmp}/env-backup" "${APP_DIR}/.env"
chmod 644 "${APP_DIR}/.env"
/usr/local/bin/loops-apply-local-storage
composer install --no-dev --optimize-autoloader --no-interaction
npm ci
npm run build
chown -R www-data:www-data "${APP_DIR}"
chmod -R 775 "${APP_DIR}/storage" "${APP_DIR}/bootstrap/cache"
runuser -u www-data -- php artisan migrate --force
if [[ ! -f "${APP_DIR}/storage/oauth-private.key" ]]; then
  runuser -u www-data -- php artisan passport:keys
fi
runuser -u www-data -- php artisan cache:clear
runuser -u www-data -- php artisan config:clear
runuser -u www-data -- php artisan view:clear
runuser -u www-data -- php artisan config:cache
runuser -u www-data -- php artisan route:cache
runuser -u www-data -- php artisan view:cache
systemctl start "php${PHP_VER}-fpm" nginx supervisor
supervisorctl restart loops-horizon
stopped=0
printf '%s\n' "${target}" >"${HOME:-/root}/.loops"
echo "Installed Loops ${target}"
UPDATE_EOF
chmod 755 /usr/local/bin/loops-update
msg_ok "Created Updater"

msg_info "Creating Nginx VirtualHost"
# Nginx + php-fpm per upstream's INSTALLATION.md web-server example,
# with plain HTTP on port 80 (put a TLS reverse proxy in front for
# public use and set APP_URL/SESSION_SECURE_COOKIE accordingly).
PHP_SOCK=$(get_php_fpm_socket)
cat <<'EOF' >/etc/nginx/sites-available/loops
server {
    listen 80;
    server_name _;
    root /var/www/loops/public;

    add_header X-Frame-Options "SAMEORIGIN";
    add_header X-Content-Type-Options "nosniff";

    index index.php;
    charset utf-8;

    # Handle large video uploads
    client_max_body_size 100M;

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt { access_log off; log_not_found off; }

    error_page 404 /index.php;

    location ~ \.php$ {
        fastcgi_pass unix:__PHP_SOCK__;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        include fastcgi_params;
        fastcgi_hide_header X-Powered-By;
    }

    location ~ /\.ht {
        deny all;
    }

    error_log /var/log/nginx/loops_error.log;
    access_log /var/log/nginx/loops_access.log combined;
}
EOF
sed -i "s|__PHP_SOCK__|${PHP_SOCK}|" /etc/nginx/sites-available/loops
nginx_enable_site loops
msg_ok "Created Nginx VirtualHost"

# Queue workers: Laravel Horizon under Supervisor, exactly as
# upstream's INSTALLATION.md queue configuration prescribes. The
# Laravel scheduler runs every minute from cron.d.
msg_info "Creating Queue and Scheduler Services"
cat <<'EOF' >/etc/supervisor/conf.d/loops-horizon.conf
[program:loops-horizon]
process_name=%(program_name)s_%(process_num)02d
command=php /var/www/loops/artisan horizon
autostart=true
autorestart=true
user=www-data
redirect_stderr=true
stdout_logfile=/var/www/loops/storage/logs/horizon.log
stopwaitsecs=3600
EOF
touch /var/www/loops/storage/logs/horizon.log
chown www-data:www-data /var/www/loops/storage/logs/horizon.log
cat <<'CRON_EOF' >/etc/cron.d/loops
* * * * * www-data cd /var/www/loops && php artisan schedule:run >> /dev/null 2>&1
CRON_EOF
chmod 644 /etc/cron.d/loops
$STD systemctl enable -q --now "php${PHP_VER}-fpm" nginx supervisor redis-server cron mariadb
$STD supervisorctl reread
$STD supervisorctl update
msg_ok "Created Queue and Scheduler Services"

msg_info "Saving credentials"
umask 077
cat <<EOF >/root/loops-credentials
db_name=${MARIADB_DB_NAME}
db_user=${MARIADB_DB_USER}
db_password=${MARIADB_DB_PASS}
redis_password=${REDIS_PASS}
EOF
umask 022
chmod 600 /root/loops-credentials
msg_ok "Saved credentials to /root/loops-credentials"

motd_ssh
customize
cleanup_lxc
