#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Ctrlpanel-gg/panel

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

# CtrlPanel.gg (Ctrlpanel-gg/panel, MPL-2.0) is a Laravel 11 billing
# panel for hosting providers. It is a CLIENT of an external
# Pterodactyl Panel: upstream README states "CtrlPanel is only
# compatible with Pterodactyl", and the web installer asks for the
# Pterodactyl URL + application/client API keys (public/installer/
# src/forms/pterodactyl.php) and creates the admin account THROUGH
# the Pterodactyl API. This container therefore installs only the
# CtrlPanel stack natively (MariaDB + Redis + PHP 8.3 FPM + nginx,
# per upstream's Installation docs) and leaves the web installer
# for the operator, who must point it at a Pterodactyl panel running
# elsewhere. Nothing here fakes or bundles a Pterodactyl backend.
#
# Pinned by upstream release tag 1.2.0 (2026-04-24); the /usr/bin/
# update path resolves newer tags from the same GitHub repo.
CP_VERSION="1.2.0"
APP_DIR="/var/www/ctrlpanel"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  cron \
  curl \
  git \
  nginx \
  openssl \
  redis-server \
  zip
msg_ok "Installed Dependencies"

# Upstream Installation docs: PHP 8.2/8.3/8.4 (8.3 recommended by the
# docs) with cli, fpm, gd, mysql, mbstring, bcmath, xml, curl, zip,
# intl and redis extensions, MariaDB 10.2+ (MySQL 8 also supported;
# MariaDB from Debian is the MySQL-compatible server installed
# here), Redis, nginx and Composer. PHP_MODULE lists what
# setup_php adds on top of its base set (the pdo/tokenizer/openssl
# extensions the docs name are part of that base set).
setup_mariadb
CP_DB_PASS="$(openssl rand -hex 24)"
MARIADB_DB_NAME="ctrlpanel" MARIADB_DB_USER="ctrlpanel" MARIADB_DB_PASS="${CP_DB_PASS}" setup_mariadb_db
PHP_VERSION="8.3" PHP_FPM="YES" PHP_MODULE="bcmath,gd,mysql,intl,redis,zip" setup_php
setup_composer
PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')
# Upload limits from upstream's nginx example (100M bodies).
php_ini="/etc/php/${PHP_VER}/fpm/php.ini"
if [[ -f "${php_ini}" ]]; then
  sed -i \
    -e 's/^upload_max_filesize.*/upload_max_filesize = 100M/' \
    -e 's/^post_max_size.*/post_max_size = 100M/' \
    "${php_ini}"
fi
msg_ok "Setup MariaDB, PHP ${PHP_VER} FPM, Composer and Redis"

msg_info "Installing CtrlPanel ${CP_VERSION}"
$STD git clone --quiet --branch "${CP_VERSION}" --depth 1 \
  https://github.com/Ctrlpanel-gg/panel.git "${APP_DIR}"
msg_ok "Installed CtrlPanel ${CP_VERSION}"

# .env is seeded with this container's loopback DB/Redis endpoints,
# a generated APP_KEY and this container's IP as APP_URL, following
# upstream's .env.example keys. Everything else (Pterodactyl URL and
# API keys, mail/SMTP, payment gateways, reCAPTCHA/Turnstile keys)
# is deliberately left for the web installer / Settings page: those
# values are operator credentials for external services and must
# never be guessed or committed here. Redis gets a generated
# password (hex only, so it embeds safely in .env); the password is
# written into redis.conf and recorded in /root/ctrlpanel-
# credentials alongside the database password.
msg_info "Configuring CtrlPanel"
REDIS_PASS="$(openssl rand -hex 24)"
echo "requirepass ${REDIS_PASS}" >>/etc/redis/redis.conf
$STD systemctl restart redis-server

cd "${APP_DIR}"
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
  -e "s|^DB_PASSWORD=.*|DB_PASSWORD=${CP_DB_PASS}|" \
  -e "s|^REDIS_HOST=.*|REDIS_HOST=127.0.0.1|" \
  -e "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=\"${REDIS_PASS}\"|" \
  -e "s|^REDIS_PORT=.*|REDIS_PORT=6379|" \
  -e "s|^MEMCACHED_HOST=.*|MEMCACHED_HOST=127.0.0.1|" \
  .env
chmod 640 .env

$STD composer install --no-dev --optimize-autoloader --no-interaction
runuser -u www-data -- php artisan storage:link
chown -R www-data:www-data "${APP_DIR}"
chmod -R 755 "${APP_DIR}/storage" "${APP_DIR}/bootstrap/cache"
msg_ok "Configured CtrlPanel"

# Version stamp read by the ct/ updater (tag without a leading v,
# matching the updater's target format).
printf '%s\n' "${CP_VERSION}" >"${HOME:-/root}/.ctrlpanel"

# Updater used by ct/ctrlpanel.sh's update_script, following
# upstream's "Updating from 1.2.x" guide (maintenance mode, pull,
# composer install, migrate --seed --force, cache clears, restart
# queue workers, maintenance off) against a pinned release tag.
# The guide's `git stash` step is replaced by an explicit .env
# backup outside the tree (this installer never runs git stash):
# the live .env is copied out before the checkout and restored
# afterwards, then the tag is verified upstream before anything is
# stopped. Failures restore the services via the EXIT trap, and the
# version stamp advances only after migrations and the cache
# rebuild succeed. Migrations never revert on failure: rolling code
# back over a migrated database can be worse than staying, so the
# sequence stops and reports instead (see the catalogue notes).
msg_info "Creating Updater"
cat <<'UPDATE_EOF' >/usr/local/bin/ctrlpanel-update
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/var/www/ctrlpanel"
target="${1:-}"
if [[ -z "${target}" ]]; then
  echo "usage: ctrlpanel-update <version>" >&2
  exit 1
fi
target="${target#v}"
if [[ ! "${target}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "refusing invalid version: ${target}" >&2
  exit 1
fi
if [[ ! -f "${APP_DIR}/artisan" ]]; then
  echo "refusing to update: ${APP_DIR}/artisan is missing" >&2
  exit 1
fi
PHP_VER="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null || true)"
if [[ -z "${PHP_VER}" ]]; then
  echo "refusing to update: cannot determine the PHP version" >&2
  exit 1
fi
tmp="$(mktemp -d)"
stopped=0
cleanup_updater() {
  if [[ "${stopped}" -eq 1 ]]; then
    systemctl start "php${PHP_VER}-fpm" nginx ctrlpanel cron 2>/dev/null || true
  fi
  rm -rf "${tmp}"
}
trap cleanup_updater EXIT
# Verify the release tag exists upstream before touching the tree.
if ! git -C "${APP_DIR}" ls-remote --tags origin "refs/tags/${target}" | grep -q "refs/tags/${target}"; then
  echo "ERROR: release tag ${target} not found upstream; refusing to update" >&2
  exit 1
fi
cp "${APP_DIR}/.env" "${tmp}/env-backup"
maintenance=0
if runuser -u www-data -- php "${APP_DIR}/artisan" down; then
  maintenance=1
fi
stopped=1
systemctl stop ctrlpanel 2>/dev/null || true
systemctl stop "php${PHP_VER}-fpm" nginx || true
cd "${APP_DIR}" || exit 1
git fetch --tags origin
if ! git checkout -f "${target}"; then
  echo "ERROR: checkout of ${target} failed; restarting services on the previous code" >&2
  cp "${tmp}/env-backup" "${APP_DIR}/.env"
  chmod 640 "${APP_DIR}/.env"
  if [[ "${maintenance}" -eq 1 ]]; then
    runuser -u www-data -- php "${APP_DIR}/artisan" up || true
  fi
  systemctl start "php${PHP_VER}-fpm" nginx ctrlpanel cron || true
  stopped=0
  rm -rf "${tmp}"
  trap - EXIT
  exit 1
fi
cp "${tmp}/env-backup" "${APP_DIR}/.env"
chmod 640 "${APP_DIR}/.env"
COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --optimize-autoloader --no-interaction
chown -R www-data:www-data "${APP_DIR}"
chmod -R 755 "${APP_DIR}/storage" "${APP_DIR}/bootstrap/cache"
runuser -u www-data -- php artisan storage:link || true
if ! runuser -u www-data -- php artisan migrate --seed --force; then
  echo "ERROR: database migration for ${target} failed; the database may be partially migrated - restore from backup before retrying" >&2
  if [[ "${maintenance}" -eq 1 ]]; then
    runuser -u www-data -- php "${APP_DIR}/artisan" up || true
  fi
  systemctl start "php${PHP_VER}-fpm" nginx ctrlpanel cron || true
  stopped=0
  rm -rf "${tmp}"
  trap - EXIT
  exit 1
fi
runuser -u www-data -- php artisan view:clear
runuser -u www-data -- php artisan config:clear
systemctl start "php${PHP_VER}-fpm" nginx ctrlpanel cron
# Pick up new queue-worker code (the queue:restart the upstream
# guide prescribes, folded into the service restart above).
if [[ "${maintenance}" -eq 1 ]]; then
  runuser -u www-data -- php "${APP_DIR}/artisan" up || true
fi
stopped=0
printf '%s\n' "${target}" >"${HOME:-/root}/.ctrlpanel"
echo "Installed CtrlPanel ${target}"
UPDATE_EOF
chmod 755 /usr/local/bin/ctrlpanel-update
msg_ok "Created Updater"

# nginx + php-fpm per upstream's Installation docs web-server
# example (root at public/, 100M bodies, the security headers),
# with plain HTTP on port 80 and no TLS: upstream's example puts
# certbot/Let's Encrypt in front of a public hostname, which this
# LXC cannot do on a LAN IP. Put a TLS-terminating reverse proxy in
# front before exposing it beyond a trusted LAN (see the catalogue
# notes: payments need HTTPS webhooks).
msg_info "Creating Nginx VirtualHost"
PHP_SOCK=$(get_php_fpm_socket)
cat <<'EOF' >/etc/nginx/sites-available/ctrlpanel
server {
    listen 80;
    server_name _;
    root /var/www/ctrlpanel/public;
    index index.php;

    access_log /var/log/nginx/ctrlpanel.access.log;
    error_log /var/log/nginx/ctrlpanel.error.log error;

    # Allow large upload sizes
    client_max_body_size 100m;
    client_body_timeout 120s;

    sendfile off;

    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection "1; mode=block";
    add_header X-Robots-Tag none;
    add_header Content-Security-Policy "frame-ancestors 'self'";
    add_header X-Frame-Options DENY;
    add_header Referrer-Policy same-origin;

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~ \.php$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass unix:__PHP_SOCK__;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize = 100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
    }

    location ~ /\.ht {
        deny all;
    }

    error_log /var/log/nginx/ctrlpanel_error.log;
    access_log /var/log/nginx/ctrlpanel_access.log combined;
}
EOF
sed -i "s|__PHP_SOCK__|${PHP_SOCK}|" /etc/nginx/sites-available/ctrlpanel
nginx_enable_site ctrlpanel
msg_ok "Created Nginx VirtualHost"

# Queue worker + scheduler per upstream's Installation docs: the
# ctrlpanel systemd unit runs `queue:work --sleep=3 --tries=3` as
# www-data with Restart=always, and artisan schedule:run runs every
# minute from cron.d (billing cycles, suspensions).
msg_info "Creating Queue Worker and Scheduler"
cat <<'EOF' >/etc/systemd/system/ctrlpanel.service
[Unit]
Description=Ctrlpanel Queue Worker
After=network.target mariadb.service redis-server.service
Wants=network.target mariadb.service redis-server.service

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php /var/www/ctrlpanel/artisan queue:work --sleep=3 --tries=3
StartLimitBurst=0

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
cat <<'CRON_EOF' >/etc/cron.d/ctrlpanel
* * * * * www-data cd /var/www/ctrlpanel && php artisan schedule:run >> /dev/null 2>&1
CRON_EOF
chmod 644 /etc/cron.d/ctrlpanel
$STD systemctl enable -q --now "php${PHP_VER}-fpm" nginx ctrlpanel cron mariadb redis-server
msg_ok "Created Queue Worker and Scheduler"

# Readiness probe (bounded): nginx answers and php-fpm serves the
# web installer that upstream ships in public/installer. The
# Laravel app itself redirects to /installer until the operator
# completes it (InstallerLock middleware), so a 200 from /installer
# is the honest "stack is up" signal; the Pterodactyl connection
# and the admin account are created by that installer afterwards.
msg_info "Starting Services"
healthy=0
for _ in $(seq 1 30); do
  if systemctl is-active --quiet ctrlpanel &&
    curl -fsS --max-time 3 http://127.0.0.1/installer/ >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  msg_error "CtrlPanel did not answer the startup probe; check journalctl -u ctrlpanel -u nginx and /var/log/nginx/ctrlpanel_error.log"
  exit 1
fi
msg_ok "Started Services"

msg_info "Saving credentials"
umask 077
cat <<EOF >/root/ctrlpanel-credentials
db_name=${MARIADB_DB_NAME}
db_user=${MARIADB_DB_USER}
db_password=${CP_DB_PASS}
redis_password=${REDIS_PASS}
EOF
umask 022
chmod 600 /root/ctrlpanel-credentials
msg_ok "Saved credentials to /root/ctrlpanel-credentials"

motd_ssh
customize
cleanup_lxc
