#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mautic.org/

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

# Mautic 7 requires PHP 8.2-8.5. setup_php always installs the base set
# (curl, dom, intl, mbstring, xml, zip, pdo_mysql via mysql, ...); Mautic
# additionally needs imap (composer ext-imap) and simplexml (ships with
# the xml base module). Apache + mod_rewrite serve the app (SEO URLs).
PHP_VERSION="8.4" PHP_FPM="YES" PHP_APACHE="YES" PHP_MODULE="imap" setup_php
setup_mariadb
MARIADB_DB_NAME="mautic_db" MARIADB_DB_USER="mautic" setup_mariadb_db

msg_info "Installing Mautic 7.3.0 (Patience)"
fetch_and_deploy_from_url "https://github.com/mautic/mautic/releases/download/7.3.0/7.3.0.zip" /var/www/html/mautic
chown -R www-data:www-data /var/www/html/mautic
find /var/www/html/mautic -type d -exec chmod 755 {} \;
find /var/www/html/mautic -type f -exec chmod 644 {} \;
msg_ok "Installed Mautic"

msg_info "Setup Services"
cat <<EOF >/etc/apache2/sites-available/mautic.conf
<VirtualHost *:80>
    ServerName yourdomain.com
    DocumentRoot /var/www/html/mautic

    <Directory /var/www/html/mautic>
        Options FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog \${APACHE_LOG_DIR}/error.log
    CustomLog \${APACHE_LOG_DIR}/access.log combined

</VirtualHost>
EOF
$STD a2ensite mautic.conf
$STD a2dissite 000-default.conf
$STD a2enmod rewrite
systemctl reload apache2
msg_ok "Created Services"

msg_info "Setting up Cron Jobs"
# The cron jobs append to /var/log/mautic-cron.log as www-data; /var/log
# is root-owned, so the file must exist with www-data ownership before
# cron runs or the redirection fails and the job never starts.
touch /var/log/mautic-cron.log
chown www-data:www-data /var/log/mautic-cron.log
chmod 640 /var/log/mautic-cron.log
# Required Mautic cron jobs, staggered so they do not all fire on the same
# minute (https://docs.mautic.org/en/7.3/configuration/cron_jobs.html).
cat <<'EOF' >/etc/cron.d/mautic
0,15,30,45 * * * * www-data /usr/bin/php /var/www/html/mautic/bin/console mautic:segments:update --no-interaction --no-ansi >> /var/log/mautic-cron.log 2>&1
5,20,35,50 * * * * www-data /usr/bin/php /var/www/html/mautic/bin/console mautic:campaigns:update --no-interaction --no-ansi >> /var/log/mautic-cron.log 2>&1
10,25,40,55 * * * * www-data /usr/bin/php /var/www/html/mautic/bin/console mautic:campaigns:trigger --no-interaction --no-ansi >> /var/log/mautic-cron.log 2>&1
EOF
chmod 644 /etc/cron.d/mautic
msg_ok "Set up Cron Jobs - edit /etc/cron.d/mautic to change timing"

msg_info "Saving database credentials"
umask 077
cat <<EOF >/root/mautic-db-credentials
db_name=$MARIADB_DB_NAME
db_user=$MARIADB_DB_USER
db_password=$MARIADB_DB_PASS
EOF
umask 022
chmod 600 /root/mautic-db-credentials
msg_ok "Saved database credentials to /root/mautic-db-credentials"

motd_ssh
customize
cleanup_lxc
