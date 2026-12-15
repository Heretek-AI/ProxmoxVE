#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tt-rss/tt-rss

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh; the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Tiny Tiny RSS is published by upstream as source only: the
# tt-rss/tt-rss repository has no GitHub releases (re-verified
# 2026-12-15), so installs are pinned to an exact upstream commit.
# Upstream's recommended deployment is its Docker Compose stack
# (postgres + php-fpm app + updater + nginx web); this installer
# deploys the same components natively instead — nginx fronting
# PHP-FPM, PostgreSQL 17 (the fork's only supported database: the
# DSN in classes/Db.php is pgsql), and update_daemon2.php under
# systemd as www-data (upstream's sanity check refuses to run the
# daemon as root outside Docker).
TTRSS_COMMIT="7424a488eb3777032af91e551963f923eab37520"
TTRSS_DIR="/opt/tt-rss"
TTRSS_STAMP="${HOME:-/root}/.ttrss"
TTRSS_REPO="https://github.com/tt-rss/tt-rss.git"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  nginx \
  rsync
msg_ok "Installed Dependencies"

# PHP 8.4 (tt-rss requires >= 8.2; Debian 13 ships 8.4). setup_php's
# base+extended module set covers upstream's required extensions
# (curl, dom, gd, intl, mbstring, xml, zip, pdo_pgsql, apcu, plus the
# php-common built-ins ctype/exif/fileinfo/iconv/phar/posix/session/
# simplexml/sockets/tokenizer). pcntl and sodium need no separate
# package — both load from php8.4-common (verified on Debian 13:
# `php -m` lists pcntl and sodium with no php8.4-pcntl package).
PHP_VERSION="8.4" PHP_FPM="YES" setup_php
PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')
PHP_FPM_SERVICE="php${PHP_VER}-fpm"
msg_ok "Installed PHP ${PHP_VER} with FPM"

# PostgreSQL: the fork's Db layer speaks pgsql only. pg_trgm is
# required (upstream startup runs CREATE EXTENSION pg_trgm).
PG_VERSION="17" setup_postgresql
PG_DB_NAME="ttrss" PG_DB_USER="ttrss" PG_DB_EXTENSIONS="pg_trgm" setup_postgresql_db
if [[ -z "${PG_DB_PASS:-}" ]]; then
  msg_error "setup_postgresql_db did not provide a database password; refusing to continue."
  exit 1
fi
msg_ok "Setup PostgreSQL database ttrss"

msg_info "Installing Tiny Tiny RSS ${TTRSS_COMMIT}"
if [[ ! "${TTRSS_COMMIT}" =~ ^[0-9a-f]{40}$ ]]; then
  msg_error "Pinned Tiny Tiny RSS commit is malformed; refusing to install."
  exit 1
fi
mkdir -p "${TTRSS_DIR}"
cd "${TTRSS_DIR}" || exit 1
git init -q .
git remote add origin "${TTRSS_REPO}"
$STD git fetch -q --depth 1 origin "${TTRSS_COMMIT}"
git checkout -q FETCH_HEAD
rm -rf .git
for d in cache lock plugins.local themes.local templates.local \
  cache/images cache/upload cache/export cache/feeds; do
  mkdir -p "${TTRSS_DIR}/${d}"
done
msg_ok "Installed Tiny Tiny RSS ${TTRSS_COMMIT}"

# SELF_URL_PATH is always used by the CLI daemon (web requests
# auto-detect it from the Host header), so bake in this container's
# address at install time; operators who move the service edit
# config.php. No https is configured here (see the TLS note).
TTRSS_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
if [[ ! "${TTRSS_IP}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  TTRSS_IP="127.0.0.1"
fi

msg_info "Writing Tiny Tiny RSS configuration"
cat >"${TTRSS_DIR}/config.php" <<EOF
<?php
putenv('TTRSS_DB_HOST=127.0.0.1');
putenv('TTRSS_DB_PORT=5432');
putenv('TTRSS_DB_USER=${PG_DB_USER}');
putenv('TTRSS_DB_NAME=${PG_DB_NAME}');
putenv('TTRSS_DB_PASS=${PG_DB_PASS}');
putenv('TTRSS_SELF_URL_PATH=http://${TTRSS_IP}');
EOF
chown -R www-data:www-data "${TTRSS_DIR}"
chown root:www-data "${TTRSS_DIR}/config.php"
chmod 0640 "${TTRSS_DIR}/config.php"
msg_ok "Wrote configuration"

msg_info "Initializing Tiny Tiny RSS database schema"
runuser -u www-data -- php "${TTRSS_DIR}/update.php" --update-schema=force-yes || {
  msg_error "Tiny Tiny RSS schema initialization failed (check: journalctl -u postgresql -n 50)."
  exit 1
}
msg_ok "Initialized Tiny Tiny RSS schema"

# No default/factory credential is left in place: upstream starts
# with admin/password, so replace it with a generated password and
# store it (with the database password) in a root-only file.
msg_info "Setting Tiny Tiny RSS administrator password"
TTRSS_ADMIN_PASS=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20)
runuser -u www-data -- php "${TTRSS_DIR}/update.php" --user-set-password "admin:${TTRSS_ADMIN_PASS}" || {
  msg_error "Setting the Tiny Tiny RSS admin password failed."
  exit 1
}
runuser -u www-data -- php "${TTRSS_DIR}/update.php" --user-check-password "admin:${TTRSS_ADMIN_PASS}" >/dev/null 2>&1 || {
  msg_error "Tiny Tiny RSS admin password verification failed."
  exit 1
}
umask 077
cat >"${HOME:-/root}/ttrss-credentials" <<EOF
db_host=127.0.0.1
db_port=5432
db_name=${PG_DB_NAME}
db_user=${PG_DB_USER}
db_password=${PG_DB_PASS}
admin_user=admin
admin_password=${TTRSS_ADMIN_PASS}
EOF
umask 022
chmod 600 "${HOME:-/root}/ttrss-credentials"
msg_ok "Saved credentials to ${HOME:-/root}/ttrss-credentials"

msg_info "Creating Updater"
# Used by update_script in ct/ttrss.sh. Everything that can fail
# without touching the live install (clone the pinned commit,
# verify it, stage the new tree) happens BEFORE any service is
# stopped. config.php, cache/, lock/, plugins.local/,
# themes.local/ and templates.local/ are preserved across the
# swap (the same exclusions upstream's Docker startup uses), the
# schema migration runs against the swapped tree, and a failed
# migration restores the previous tree. The version stamp is NOT
# written here — ct/ttrss.sh writes it only after its own bounded
# healthcheck passes (see below).
cat <<'UPDATE_EOF' >/usr/local/bin/ttrss-update
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/opt/tt-rss"
REPO="https://github.com/tt-rss/tt-rss.git"
target="${1:-}"
if [[ -z "${target}" ]]; then
  echo "usage: ttrss-update <commit-sha>" >&2
  exit 1
fi
if [[ ! "${target}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "refusing invalid commit: ${target}" >&2
  exit 1
fi
if [[ ! -f "${APP_DIR}/update.php" || ! -f "${APP_DIR}/config.php" ]]; then
  echo "refusing to update: ${APP_DIR} is not a Tiny Tiny RSS install" >&2
  exit 1
fi
PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')
FPM_SERVICE="php${PHP_VER}-fpm"
tmp="$(mktemp -d)"
stopped=0
cleanup_updater() {
  if [[ "${stopped}" -eq 1 ]]; then
    systemctl start "${FPM_SERVICE}" 2>/dev/null || true
    systemctl start ttrss 2>/dev/null || true
  fi
  rm -rf "${tmp}"
}
trap cleanup_updater EXIT
# Fetch + verify the target commit before stopping anything.
mkdir -p "${tmp}/src"
cd "${tmp}/src" || exit 1
git init -q .
git remote add origin "${REPO}"
git fetch -q --depth 1 origin "${target}"
git checkout -q FETCH_HEAD
if [[ "$(git rev-parse HEAD)" != "${target}" ]]; then
  echo "ERROR: fetched commit does not match the requested ${target}; refusing" >&2
  exit 1
fi
if [[ ! -f "${tmp}/src/update.php" ]]; then
  echo "ERROR: fetched tree has no update.php; refusing" >&2
  exit 1
fi
# Stage the new tree over a copy of the live one so operator state
# survives and a mid-copy failure leaves the live tree untouched.
staging="${tmp}/staging"
cp -a "${APP_DIR}" "${staging}"
rsync -a --delete \
  --exclude=/config.php \
  --exclude=/cache/ \
  --exclude=/lock/ \
  --exclude=/plugins.local/ \
  --exclude=/themes.local/ \
  --exclude=/templates.local/ \
  --exclude=/.git \
  "${tmp}/src/" "${staging}/"
for d in cache lock plugins.local themes.local templates.local \
  cache/images cache/upload cache/export cache/feeds; do
  mkdir -p "${staging}/${d}"
done
chown -R www-data:www-data "${staging}"
chown root:www-data "${staging}/config.php"
chmod 0640 "${staging}/config.php"
# First point the live tree is touched: stop the writers, swap.
stopped=1
systemctl stop ttrss "${FPM_SERVICE}" || true
prev="${tmp}/prev"
mv "${APP_DIR}" "${prev}" || {
  echo "refusing to update: could not set the live tree aside" >&2
  exit 1
}
if ! mv "${staging}" "${APP_DIR}"; then
  echo "ERROR: staging tree could not be moved into ${APP_DIR}; restoring previous tree" >&2
  mv "${prev}" "${APP_DIR}" || true
  exit 1
fi
if ! runuser -u www-data -- php "${APP_DIR}/update.php" --update-schema=force-yes; then
  echo "ERROR: schema migration failed for ${target}; restoring previous tree" >&2
  rm -rf "${APP_DIR}.failed"
  mv "${APP_DIR}" "${APP_DIR}.failed" || true
  mv "${prev}" "${APP_DIR}" || true
  systemctl start "${FPM_SERVICE}" 2>/dev/null || true
  systemctl start ttrss 2>/dev/null || true
  stopped=0
  exit 1
fi
systemctl start "${FPM_SERVICE}"
systemctl start ttrss
stopped=0
echo "Installed Tiny Tiny RSS ${target}"
UPDATE_EOF
chmod 755 /usr/local/bin/ttrss-update
msg_ok "Created Updater"

msg_info "Creating nginx VirtualHost"
cat >/etc/nginx/sites-available/ttrss <<EOF
server {
    listen 80 default_server;
    server_name _;

    root ${TTRSS_DIR};
    index index.php;

    client_max_body_size 32M;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php$ {
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_pass unix:/run/php/php${PHP_VER}-fpm.sock;
        fastcgi_read_timeout 300;
    }

    location = /config.php {
        deny all;
    }

    location ~ /\. {
        deny all;
        access_log off;
        log_not_found off;
    }
}
EOF
ln -sf /etc/nginx/sites-available/ttrss /etc/nginx/sites-enabled/ttrss
rm -f /etc/nginx/sites-enabled/default
msg_ok "Created nginx VirtualHost"

msg_info "Creating Tiny Tiny RSS update daemon service"
cat >/etc/systemd/system/ttrss.service <<'EOF'
[Unit]
Description=Tiny Tiny RSS feed update daemon
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=www-data
WorkingDirectory=/opt/tt-rss
ExecStart=/usr/bin/php /opt/tt-rss/update_daemon2.php
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created update daemon service"

msg_info "Starting Tiny Tiny RSS Service"
$STD systemctl enable --now "${PHP_FPM_SERVICE}" nginx ttrss
msg_ok "Started Tiny Tiny RSS Service"

# Bounded readiness probe: healthcheck must answer with body OK.
# A bare HTTP 200 proves little — upstream prints PHP exceptions
# (e.g. database connection failures) with status 200.
msg_info "Waiting for Tiny Tiny RSS HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  health_body=$(curl -fsS --connect-timeout 2 --max-time 5 \
    http://127.0.0.1/public.php?op=healthcheck 2>/dev/null || true)
  if [[ "${health_body}" == "OK" ]]; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "${api_ready}" != "1" ]]; then
  msg_error "Tiny Tiny RSS did not become ready on port 80 (check: journalctl -u ttrss -u ${PHP_FPM_SERVICE} -n 50)"
  exit 1
fi
msg_ok "Tiny Tiny RSS is ready"

# Version stamp: written only after the verified start above, so a
# failed install never records a version that is not serving.
printf '%s\n' "${TTRSS_COMMIT}" >"${TTRSS_STAMP}"
chmod 0644 "${TTRSS_STAMP}"

motd_ssh
customize
cleanup_lxc
