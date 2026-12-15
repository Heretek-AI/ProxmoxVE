#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/freescout-help-desk/freescout

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/ztnet-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  cron \
  curl \
  unzip
msg_ok "Installed Dependencies"

# FreeScout 1.8.x runs on PHP-FPM + nginx (upstream's documented stack);
# PHP 8.1 is specifically excluded by upstream, 8.4 is the version this
# repo's other PHP-FPM apps use. setup_php's base set already covers
# mysql/curl/gd/intl/mbstring/xml/zip; imap is added for mailbox fetching.
PHP_VERSION="8.4" PHP_FPM="YES" PHP_MODULE="imap" setup_php
setup_mariadb
MARIADB_DB_NAME="freescout" MARIADB_DB_USER="freescout" MARIADB_DB_CREDS_FILE="${HOME}/freescout.creds" setup_mariadb_db

msg_info "Installing FreeScout"
# Upstream publishes GitHub releases without downloadable assets, so pin
# the release tag tarball (which ships vendor/ — no composer step needed)
# and verify it against the recorded SHA256 before extracting anything.
FREESCOUT_VERSION="1.8.255"
FREESCOUT_SHA256="20a7beda5af425bc3fbc36d74ff4ecde15b4c183be77988036e1a63569042dc8"
FREESCOUT_TARBALL="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 "https://github.com/freescout-help-desk/freescout/archive/${FREESCOUT_VERSION}.tar.gz" -o "$FREESCOUT_TARBALL"
echo "${FREESCOUT_SHA256}  ${FREESCOUT_TARBALL}" | sha256sum -c - >/dev/null
FREESCOUT_EXTRACT="$(mktemp -d)"
tar xzf "$FREESCOUT_TARBALL" -C "$FREESCOUT_EXTRACT"
mkdir -p /opt/freescout
cp -a "${FREESCOUT_EXTRACT}/freescout-${FREESCOUT_VERSION}/." /opt/freescout/
rm -rf "$FREESCOUT_EXTRACT" "$FREESCOUT_TARBALL"

msg_info "Configuring FreeScout"
mkdir -p /opt/freescout/storage/app/public \
  /opt/freescout/storage/framework/cache/data \
  /opt/freescout/storage/framework/sessions \
  /opt/freescout/storage/framework/views \
  /opt/freescout/storage/logs \
  /opt/freescout/bootstrap/cache
# Seed .env from upstream's example with the generated MariaDB credentials
# and this container's address, then generate APP_KEY. The file holds the
# database password and the application key, so it is chmod 0600 (owned by
# www-data, whose nginx/php-fpm workers are the only readers).
cp /opt/freescout/.env.example /opt/freescout/.env
sed -i \
  -e "s|^APP_URL=.*|APP_URL=http://${LOCAL_IP}|" \
  -e "s|^DB_DATABASE=.*|DB_DATABASE=${MARIADB_DB_NAME}|" \
  -e "s|^DB_USERNAME=.*|DB_USERNAME=${MARIADB_DB_USER}|" \
  -e "s|^DB_PASSWORD=.*|DB_PASSWORD=${MARIADB_DB_PASS}|" \
  /opt/freescout/.env
(
  cd /opt/freescout
  $STD php artisan key:generate --force --no-interaction
  $STD php artisan migrate --force --no-interaction
)
# Artisan ran as root above, so anything it created is root-owned; hand
# the whole tree to www-data now. Upstream's permission model: files 664,
# directories 775, all owned by www-data so the app can self-update and
# write storage/bootstrap cache.
chown -R www-data:www-data /opt/freescout
find /opt/freescout -type d -exec chmod 775 {} \;
find /opt/freescout -type f -exec chmod 664 {} \;
chmod 600 /opt/freescout/.env
if ! (
  cd /opt/freescout
  $STD php artisan freescout:check-requirements
); then
  msg_warn "FreeScout requirement check reported problems (see above). Resolve them before relying on the helpdesk."
fi
# Version stamp read by check_for_gh_release in ct/freescout.sh.
printf '%s\n' "${FREESCOUT_VERSION}" >"${HOME:-/root}/.freescout"
msg_ok "Configured FreeScout"

msg_info "Creating Updater"
# Used by update_script. Downloads the target release tarball over HTTPS,
# verifies the version recorded in config/app.php against the requested
# release before touching anything, overlays it onto a staging copy of the
# live tree while preserving the .env (database credentials + APP_KEY),
# swaps it in atomically with rollback, and stamps ~/.freescout only on
# success. Upstream publishes no checksum file for its releases, so the
# config/app.php version cross-check is the integrity gate here.
cat <<'UPDATE_EOF' >/usr/local/bin/freescout-update
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/opt/freescout"
target="${1:-}"
if [[ -z "${target}" ]]; then
  echo "usage: freescout-update <version>" >&2
  exit 1
fi
target="${target#v}"
if [[ ! "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "refusing invalid version: ${target}" >&2
  exit 1
fi
if [[ ! -f "${APP_DIR}/.env" ]]; then
  echo "refusing to update: ${APP_DIR}/.env is missing" >&2
  exit 1
fi
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
tarball="${tmp}/freescout-${target}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  "https://github.com/freescout-help-desk/freescout/archive/${target}.tar.gz" -o "${tarball}"
mkdir -p "${tmp}/unpacked"
tar xzf "${tarball}" -C "${tmp}/unpacked"
if [[ ! -f "${tmp}/unpacked/freescout-${target}/config/app.php" ]]; then
  echo "refusing to update: release layout unexpected (no config/app.php)" >&2
  exit 1
fi
if ! grep -q "'version' => '${target}'," "${tmp}/unpacked/freescout-${target}/config/app.php"; then
  echo "refusing to update: config/app.php version does not match ${target}" >&2
  exit 1
fi
cp -a "${APP_DIR}/.env" "${tmp}/freescout.env.bak"
# Overlay onto a staging copy of the live root first, not onto the live
# tree: a cp failure there (e.g. disk full) leaves the running code
# untouched instead of partly overwritten. Only once the staging tree is
# complete is it swapped in; the previous tree is kept as .prev until that
# swap succeeds, so a failed swap can still roll back.
staging="${tmp}/staging"
cp -a "${APP_DIR}" "${staging}"
cp -a "${tmp}/unpacked/freescout-${target}/." "${staging}/"
cp -a "${tmp}/freescout.env.bak" "${staging}/.env"
chown -R www-data:www-data "${staging}"
find "${staging}" -type d -exec chmod 775 {} \;
find "${staging}" -type f -exec chmod 664 {} \;
chmod 600 "${staging}/.env"
prev="${tmp}/prev"
if [[ -d "${APP_DIR}" ]]; then
  mv "${APP_DIR}" "${prev}" || {
    echo "refusing to update: could not set the live tree aside" >&2
    exit 1
  }
fi
if ! mv "${staging}" "${APP_DIR}"; then
  echo "ERROR: staging tree could not be moved into ${APP_DIR}; restoring previous tree" >&2
  [[ -d "${prev}" ]] && mv "${prev}" "${APP_DIR}" || true
  exit 1
fi
printf '%s\n' "${target}" >"${HOME:-/root}/.freescout"
UPDATE_EOF
chmod 755 /usr/local/bin/freescout-update
msg_ok "Created Updater"

msg_info "Configuring PHP"
# Upstream requires cgi.fix_pathinfo=0 for PHP-FPM.
PHP_FPM_INI="/etc/php/8.4/fpm/php.ini"
if [[ -f "${PHP_FPM_INI}" ]] && ! grep -q '^cgi\.fix_pathinfo' "${PHP_FPM_INI}"; then
  printf '\ncgi.fix_pathinfo=0\n' >>"${PHP_FPM_INI}"
fi
$STD systemctl restart php8.4-fpm
msg_ok "Configured PHP"

msg_info "Creating Nginx VirtualHost"
# Adapted from upstream's documented nginx server block (Installation
# Guide), with the socket resolved by core's get_php_fpm_socket and the
# app rooted at its public/ directory on port 80.
PHP_SOCK=$(get_php_fpm_socket)
cat <<'NGINX_EOF' >/etc/nginx/sites-available/freescout
server {
    listen 80;
    server_name _;

    root /opt/freescout/public;
    index index.php index.html index.htm;

    error_log /var/log/nginx/freescout_error.log;
    access_log /var/log/nginx/freescout_access.log;

    # Max. attachment size.
    client_max_body_size 20M;

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~ \.php$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass unix:__PHP_SOCK__;
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~* ^/storage/attachment/ {
        expires 1M;
        access_log off;
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~* ^/(?:css|js)/.*\.(?:css|js)$ {
        expires 2d;
        access_log off;
        add_header Cache-Control "public, must-revalidate";
        add_header X-Content-Type-Options "nosniff";
    }

    location ~* ^/storage/.*\.((?!(jpg|jpeg|jfif|pjpeg|pjp|apng|bmp|gif|ico|cur|png|tif|tiff|webp|pdf|txt|diff|patch|json|mp3|wav|ogg|wma)).)*$ {
        add_header Content-disposition "attachment; filename=$2";
        add_header X-Content-Type-Options "nosniff";
        default_type application/octet-stream;
    }

    location ~* ^/(storage/|.*\.).*$ {
        expires 1M;
        access_log off;
        add_header Cache-Control "public";
    }

    location ~ /\. {
        deny all;
    }
}
NGINX_EOF
sed -i "s|__PHP_SOCK__|${PHP_SOCK}|" /etc/nginx/sites-available/freescout
nginx_enable_site freescout
msg_ok "Created Nginx VirtualHost"

# Per upstream docs the scheduler must run every minute as www-data; it
# also keeps the queue:work daemon alive, so no --no-interaction flag.
msg_info "Creating Cron Jobs"
cat <<'CRON_EOF' >/etc/cron.d/freescout
* * * * * www-data php /opt/freescout/artisan schedule:run >> /dev/null 2>&1
CRON_EOF
chmod 644 /etc/cron.d/freescout
$STD systemctl enable cron
msg_ok "Created Cron Jobs"

$STD systemctl enable php8.4-fpm nginx

motd_ssh
customize
cleanup_lxc
