#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/spotweb/spotweb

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

# Spotweb requires PHP with curl, dom, gettext, mbstring, xml, zip, zlib,
# gd and openssl (upstream README) on Apache or another PHP web server,
# backed by MySQL, PostgreSQL or SQLite. setup_php always installs the
# base set covering those modules (curl, dom, gd, mbstring, xml, zip,
# plus mysql via its extended set; gettext is built into php-common),
# and upstream CI tests PHP 8.2-8.5, so 8.4 is used here.
PHP_VERSION="8.4" PHP_APACHE="YES" setup_php
setup_mariadb
MARIADB_DB_NAME="spotweb" MARIADB_DB_USER="spotweb" setup_mariadb_db

msg_info "Installing Spotweb"
fetch_and_deploy_gh_release "spotweb" "spotweb/spotweb" "tarball" "latest" "/var/www/html/spotweb"
chown -R www-data:www-data /var/www/html/spotweb
find /var/www/html/spotweb -type d -exec chmod 755 {} \;
find /var/www/html/spotweb -type f -exec chmod 644 {} \;
# The install wizard and the retriever write into cache/ as www-data;
# pre-create it owned by the web user instead of the 0777 the wiki uses.
mkdir -p /var/www/html/spotweb/cache
chown www-data:www-data /var/www/html/spotweb/cache
chmod 755 /var/www/html/spotweb/cache
msg_ok "Installed Spotweb"

msg_info "Setup Services"
cat <<EOF >/etc/apache2/sites-available/spotweb.conf
<VirtualHost *:80>
    ServerName spotweb

    DocumentRoot /var/www/html/spotweb

    <Directory /var/www/html/spotweb>
        Options FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog \${APACHE_LOG_DIR}/error.log
    CustomLog \${APACHE_LOG_DIR}/access.log combined

</VirtualHost>
EOF
$STD a2ensite spotweb.conf
$STD a2dissite 000-default.conf
$STD a2enmod rewrite
systemctl reload apache2
msg_ok "Created Services"

msg_info "Setting up Cron Job"
# Per the upstream wiki, retrieve.php is run from cron to refresh the
# spots database (initial fill included). It appends to
# /var/log/spotweb-cron.log as www-data; /var/log is root-owned, so the
# file must exist with www-data ownership before cron runs or the
# redirection fails and the job never starts.
touch /var/log/spotweb-cron.log
chown www-data:www-data /var/log/spotweb-cron.log
chmod 640 /var/log/spotweb-cron.log
cat <<'EOF' >/etc/cron.d/spotweb
0 */4 * * * www-data /usr/bin/php /var/www/html/spotweb/retrieve.php >> /var/log/spotweb-cron.log 2>&1
EOF
chmod 644 /etc/cron.d/spotweb
msg_ok "Set up Cron Job - edit /etc/cron.d/spotweb to change timing"

msg_info "Saving database credentials"
umask 077
cat <<EOF >/root/spotweb-db-credentials
db_name=$MARIADB_DB_NAME
db_user=$MARIADB_DB_USER
db_password=$MARIADB_DB_PASS
db_host=localhost
db_port=3306
db_engine=pdo_mysql
EOF
umask 022
chmod 600 /root/spotweb-db-credentials
msg_ok "Saved database credentials to /root/spotweb-db-credentials"

motd_ssh
customize
cleanup_lxc
