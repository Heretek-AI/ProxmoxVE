#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.fossbilling.org

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  apache2 \
  cron
msg_ok "Installed Dependencies"

setup_mariadb
# MariaDB from the Debian 13 repositories (11.8 LTS) satisfies FOSSBilling's
# MariaDB >= 11.4 requirement.
# setup_php's default module set covers FOSSBilling's required PHP extensions
# (curl, dom, gd, intl, pdo_mysql, xml) and its recommended ones (mbstring,
# opcache, imagick, bz2). PHP 8.4 is a version supported by FOSSBilling 0.8.x.
PHP_VERSION="8.4" PHP_APACHE="YES" setup_php

mariadb-tzinfo-to-sql /usr/share/zoneinfo | mariadb mysql
MARIADB_DB_NAME="fossbilling" MARIADB_DB_USER="fossbilling" MARIADB_DB_CREDS_FILE="$HOME/fossbilling_db.creds" setup_mariadb_db

msg_info "Installing FOSSBilling"
fetch_and_deploy_gh_release "fossbilling" "FossBilling/FossBilling" "prebuild" "latest" "/opt/fossbilling" "FOSSBilling-*.zip"
msg_ok "Installed FOSSBilling"

msg_info "Creating Apache2 Configuration"
cat <<EOF >/etc/apache2/sites-available/fossbilling.conf
<VirtualHost *:80>
  ServerAdmin webmaster@localhost
  DocumentRoot /opt/fossbilling

  <Directory /opt/fossbilling>
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
  </Directory>

  ErrorLog /var/log/apache2/fossbilling-error.log
  CustomLog /var/log/apache2/fossbilling-access.log combined
</VirtualHost>
EOF
$STD a2enmod rewrite
$STD a2ensite fossbilling.conf
$STD a2dissite 000-default.conf
$STD apache2ctl configtest
msg_ok "Created Apache2 Configuration"

msg_info "Setting up Permissions"
chown -R www-data:www-data /opt/fossbilling/data
chown www-data:www-data /opt/fossbilling
# The 0.8.9 archive ships only settings_data.json.example; the web
# installer copies it to settings_data.json when missing, but after the
# root-owned deploy the config directory is root-owned 0755, so
# www-data cannot create the file and browser setup fails. Create the
# required config here with www-data ownership. Huraga also writes at
# runtime: theme save requires assets/ writable and settings
# regeneration dumps into config/ (Symfony dumpFile needs write access
# to the containing directory), so grant www-data ownership of just
# those runtime directories and of settings_data.json itself when it
# already exists; application code stays root-owned.
if [[ -d /opt/fossbilling/themes/huraga/assets ]]; then
  chown www-data:www-data /opt/fossbilling/themes/huraga/assets
fi
if [[ -d /opt/fossbilling/themes/huraga/config ]]; then
  chown www-data:www-data /opt/fossbilling/themes/huraga/config
  if [[ -e /opt/fossbilling/themes/huraga/config/settings_data.json ]]; then
    chown www-data:www-data /opt/fossbilling/themes/huraga/config/settings_data.json
  fi
fi
if [[ -f /opt/fossbilling/themes/huraga/config/settings_data.json.example &&
  ! -e /opt/fossbilling/themes/huraga/config/settings_data.json ]]; then
  install -o www-data -g www-data -m 0644 \
    /opt/fossbilling/themes/huraga/config/settings_data.json.example \
    /opt/fossbilling/themes/huraga/config/settings_data.json
fi
msg_ok "Setup Permissions"

msg_info "Setting up Cronjob"
cat <<'EOF' >/etc/cron.d/fossbilling
*/5 * * * * www-data php /opt/fossbilling/cron.php >> /dev/null 2>&1
EOF
chmod 644 /etc/cron.d/fossbilling
$STD systemctl enable -q --now cron || true
msg_ok "Setup Cronjob"

msg_info "Starting Apache2"
$STD systemctl enable -q apache2
# setup_php already started Apache before the FOSSBilling vhost and the
# rewrite module were enabled; enabling an already-active service does
# not reload it. Test, then restart so the installer URL reaches the
# FOSSBilling site instead of the default site.
$STD apache2ctl configtest
$STD systemctl restart apache2
msg_ok "Started Apache2"

motd_ssh
customize
cleanup_lxc
