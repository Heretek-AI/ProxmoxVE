#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://easyappointments.org | Github: https://github.com/alextselegidis/easyappointments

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

# Upstream's native production path (docs/installation-guide.md v1.6.1):
# Apache 2.4+, PHP 8.2+ and MySQL 5.7+; the release zip is self-contained
# (bundled vendor/), so no Composer/npm build runs here. setup_php's base
# module set covers upstream's composer ext requirements (curl, gd,
# mbstring, xml/simplexml, fileinfo) plus the MySQL driver. MariaDB is
# used as the MySQL-compatible distribution database.
PHP_VERSION="8.4" PHP_APACHE="YES" setup_php
setup_mariadb
MARIADB_DB_NAME="easyappointments" MARIADB_DB_USER="easyappointments" MARIADB_DB_CREDS_FILE="$HOME/easyappointments_db.creds" setup_mariadb_db

fetch_and_deploy_gh_release "easyappointments" "alextselegidis/easyappointments" "prebuild" "latest" "/opt/easyappointments" "easyappointments-*.zip"

# config.php is upstream's only configuration file (config-sample.php):
# BASE_URL without trailing slash, plus the generated database credentials.
# MARIADB_DB_PASS is alphanumeric (core random_password), so it is safe in
# the single-quoted PHP strings below. The browser setup wizard is left to
# run on first access -- it runs the migrations and creates the admin
# account with an operator-chosen password. Do not seed from the CLI here:
# upstream's console seed creates the administrator with a fixed,
# publicly documented password.
msg_info "Configuring Easy!Appointments"
LOCAL_IP="${LOCAL_IP:-$(hostname -I | awk '{print $1}')}"
cat <<EOF >/opt/easyappointments/config.php
<?php
class Config
{
    const BASE_URL = 'http://${LOCAL_IP}';
    const LANGUAGE = 'english';
    const DEBUG_MODE = false;
    const DB_HOST = 'localhost';
    const DB_NAME = '${MARIADB_DB_NAME}';
    const DB_USERNAME = '${MARIADB_DB_USER}';
    const DB_PASSWORD = '${MARIADB_DB_PASS}';
}
EOF
msg_ok "Configured Easy!Appointments"

msg_info "Setting Folder and File Permissions"
mkdir -p /opt/easyappointments/storage/{backups,cache,logs,sessions,uploads}
find /opt/easyappointments -type d -exec chmod 0755 {} +
find /opt/easyappointments -type f -exec chmod 0644 {} +
chown root:www-data /opt/easyappointments/config.php
chmod 0640 /opt/easyappointments/config.php
chown -R www-data:www-data /opt/easyappointments/storage
msg_ok "Configured Folder and File Permissions"

# CodeIgniter URLs keep the index.php segment (/index.php/...), so no
# rewrite rules are needed. storage/ holds logs, sessions, backups and
# uploads and ships "deny from all" .htaccess files; deny it at the
# vhost level too so protection does not depend on .htaccess handling.
msg_info "Creating Service"
cat <<EOF >/etc/apache2/sites-available/easyappointments.conf
<VirtualHost *:80>
    ServerName easyappointments
    DocumentRoot /opt/easyappointments

    <Directory /opt/easyappointments>
        Options FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    <DirectoryMatch "^/opt/easyappointments/storage(/.*)?\$">
        Require all denied
    </DirectoryMatch>

    ErrorLog \${APACHE_LOG_DIR}/easyappointments_error.log
    CustomLog \${APACHE_LOG_DIR}/easyappointments_access.log combined
</VirtualHost>
EOF
$STD a2dissite 000-default.conf
$STD a2ensite easyappointments.conf
$STD a2enmod rewrite
$STD systemctl enable -q apache2
# setup_php already started Apache with the default vhost before this site
# was written (and 000-default was just disabled), so a plain start would
# be skipped as already-active and the new vhost would never load: restart
# to pick up the site configuration.
if systemctl is-active --quiet apache2; then
  $STD systemctl restart apache2
else
  $STD systemctl start apache2
fi
if ! systemctl is-active --quiet apache2; then
  msg_error "Apache2 failed to start; check: journalctl -u apache2"
  exit 1
fi
msg_ok "Created Service"

# Upstream console.md recommends cron for both jobs: hourly calendar sync
# (only providers with Google/CalDAV sync enabled are touched) and a
# regular cleanup (expired sessions/logs/cache and retention-expired
# customer data). The console runs as www-data, which owns storage/.
msg_info "Setting Up Cron Jobs"
cat <<'EOF' >/etc/cron.d/easyappointments
# Easy!Appointments: sync Google/CalDAV calendars for enabled providers (hourly)
0 * * * * www-data cd /opt/easyappointments && /usr/bin/php index.php console sync >/dev/null 2>&1
# Easy!Appointments: cleanup expired sessions, logs, cache and retained customer data (daily)
30 3 * * * www-data cd /opt/easyappointments && /usr/bin/php index.php console cleanup >/dev/null 2>&1
EOF
chmod 0644 /etc/cron.d/easyappointments
msg_ok "Set Up Cron Jobs"

motd_ssh
customize
cleanup_lxc
