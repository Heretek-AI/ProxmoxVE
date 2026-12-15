#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://cypht.org

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Cypht 2.15 requires PHP >= 8.1 (composer.json "php": ">=8.1"); install
# PHP 8.4 via setup_php. Its base set already covers curl, dom, gd, intl,
# mbstring, xml, zip, pdo_mysql (mysql) and sqlite3; Cypht additionally
# needs imap (php-imap) and soap (Exchange Web Services module, via
# php-ews). Apache with mod_php serves the built site/ directory.
PHP_VERSION="8.4" PHP_APACHE="YES" PHP_MODULE="imap,soap" setup_php
setup_mariadb
MARIADB_DB_NAME="cypht_db" MARIADB_DB_USER="cypht" setup_mariadb_db

msg_info "Installing Cypht 2.15.0"
# The official release asset is a ready-to-run tarball (vendor/ and a
# prebuilt site/ included, unlike the git source archive which needs a
# composer install). Pin the version and verify its SHA256 before
# extraction; a mismatch aborts instead of deploying unverified code.
# The shipped site/index.php embeds the CI runner's APP_PATH, so the
# config builder is re-run in place below (the upstream docker
# entrypoint does the same on every start).
CYPHT_VERSION="2.15.0"
CYPHT_SHA256="3b41a3f3a37d6a73ce0f6d6a36f3e1797c9654f2e1dcf7196bf0819d505a77d5"
CYPHT_TARBALL="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://github.com/cypht-org/cypht/releases/download/v${CYPHT_VERSION}/cypht.tar.gz" -o "$CYPHT_TARBALL"
echo "${CYPHT_SHA256}  ${CYPHT_TARBALL}" | sha256sum -c - >/dev/null || {
  msg_error "Checksum verification failed for Cypht ${CYPHT_VERSION} download"
  rm -f "$CYPHT_TARBALL"
  exit 1
}
mkdir -p /opt/cypht
tar --no-same-owner -xzf "$CYPHT_TARBALL" -C /opt/cypht
rm -f "$CYPHT_TARBALL"
echo "${CYPHT_VERSION}" >"$HOME/.cypht"
chown -R www-data:www-data /opt/cypht
find /opt/cypht -type d -exec chmod 755 {} \;
find /opt/cypht -type f -exec chmod 644 {} \;
msg_ok "Installed Cypht"

msg_info "Configuring Cypht"
# Native path per upstream docs (docker entrypoint / scripts/setup_system.sh):
# the release tarball ships a .env template (renamed from the git tree's
# .env.example, with placeholder cypht_test credentials), so edit those
# keys in place: point them at the local MariaDB and at data directories
# outside the web root, then run the database setup and the config
# builder. Redis/Memcached stay disabled: the shipped defaults name
# servers that are not installed here, and PHP sessions are used.
# The generated database password contains only [a-zA-Z0-9] by
# construction (setup_mariadb_db), so writing it unquoted is safe here.
mkdir -p /var/lib/cypht/users /var/lib/cypht/attachments /var/lib/cypht/app_data
if [[ ! -f /opt/cypht/.env ]]; then
  msg_error "Cypht release did not ship its .env template"
  exit 1
fi
sed -i \
  -e "s|^DB_DRIVER=.*|DB_DRIVER=mysql|" \
  -e "s|^DB_PORT=.*|DB_PORT=3306|" \
  -e "s|^DB_HOST=.*|DB_HOST=127.0.0.1|" \
  -e "s|^DB_NAME=.*|DB_NAME=${MARIADB_DB_NAME}|" \
  -e "s|^DB_USER=.*|DB_USER=${MARIADB_DB_USER}|" \
  -e "s|^DB_PASS=.*|DB_PASS=${MARIADB_DB_PASS}|" \
  -e "s|^DB_SOCKET=.*|DB_SOCKET=/run/mysqld/mysqld.sock|" \
  -e "s|^USER_SETTINGS_DIR=.*|USER_SETTINGS_DIR=/var/lib/cypht/users|" \
  -e "s|^ATTACHMENT_DIR=.*|ATTACHMENT_DIR=/var/lib/cypht/attachments|" \
  -e "s|^ENABLE_REDIS=.*|ENABLE_REDIS=false|" \
  -e "s|^ENABLE_MEMCACHED=.*|ENABLE_MEMCACHED=false|" \
  -e "s|^SESSION_TYPE=.*|SESSION_TYPE=PHP|" \
  /opt/cypht/.env
chown www-data:www-data /opt/cypht/.env
chmod 640 /opt/cypht/.env
cd /opt/cypht || exit 1
$STD runuser -u www-data -- php scripts/setup_database.php || {
  msg_error "Failed to initialize Cypht database"
  exit 1
}
# Provision the initial login account the way upstream's docker
# entrypoint does (scripts/setup_system.sh + AUTH_USERNAME): AUTH_TYPE=DB
# logins are checked against hm_user, so without this row nobody can
# sign in. The generated password is stored below in the 0600
# credentials file; it contains only [a-zA-Z0-9] by construction.
CYPHT_ADMIN_PASSWORD="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 20)"
$STD runuser -u www-data -- php scripts/create_account.php admin "$CYPHT_ADMIN_PASSWORD" || {
  msg_error "Failed to create Cypht admin account"
  exit 1
}
$STD runuser -u www-data -- php scripts/config_gen.php || {
  msg_error "Failed to build Cypht site configuration"
  exit 1
}
chown -R www-data:www-data /var/lib/cypht
msg_ok "Configured Cypht"

msg_info "Setting up Apache"
# Serve the built site/ tree (upstream docker layout), not the source
# root: .env, vendor/, modules/ and scripts/ stay outside the web root.
# The upstream .htaccess in /opt/cypht is not copied into the docroot;
# it only rewrites / to index.php, which DirectoryIndex already does.
cat <<EOF >/etc/apache2/sites-available/cypht.conf
<VirtualHost *:80>
    ServerName yourdomain.com
    DocumentRoot /opt/cypht/site

    <Directory /opt/cypht/site>
        Options FollowSymLinks
        AllowOverride None
        Require all granted
    </Directory>

    ErrorLog \${APACHE_LOG_DIR}/error.log
    CustomLog \${APACHE_LOG_DIR}/access.log combined

</VirtualHost>
EOF
$STD a2ensite cypht.conf
$STD a2dissite 000-default.conf
$STD a2enmod rewrite
systemctl reload apache2
msg_ok "Created Services"

msg_info "Saving database credentials"
umask 077
cat <<EOF >/root/cypht-db-credentials
db_name=$MARIADB_DB_NAME
db_user=$MARIADB_DB_USER
db_password=$MARIADB_DB_PASS
admin_username=admin
admin_password=$CYPHT_ADMIN_PASSWORD
EOF
umask 022
chmod 600 /root/cypht-db-credentials
msg_ok "Saved database credentials to /root/cypht-db-credentials"

motd_ssh
customize
cleanup_lxc
