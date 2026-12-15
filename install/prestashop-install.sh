#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/PrestaShop/PrestaShop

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
  unzip
msg_ok "Installed Dependencies"

PHP_VERSION="8.3" PHP_APACHE="YES" PHP_MEMORY_LIMIT="512M" PHP_UPLOAD_MAX_FILESIZE="128M" PHP_POST_MAX_SIZE="128M" PHP_MAX_EXECUTION_TIME="300" setup_php
setup_mariadb
MARIADB_DB_USER="prestashop" MARIADB_DB_NAME="prestashop" setup_mariadb_db

# The release zip wraps the application in a nested prestashop.zip whose
# contents land at the web root; unpack it now so the browser only has to
# complete the setup wizard.
fetch_and_deploy_gh_release "prestashop" "PrestaShop/PrestaShop" "prebuild" "latest" "/opt/prestashop" "prestashop_*.zip"

msg_info "Unpacking PrestaShop"
unzip -q -o /opt/prestashop/prestashop.zip -d /opt/prestashop
rm -f /opt/prestashop/prestashop.zip /opt/prestashop/Install_PrestaShop.html
chown -R www-data:www-data /opt/prestashop
msg_ok "Unpacked PrestaShop"

msg_info "Creating Apache VirtualHost"
cat <<EOF >/etc/apache2/sites-available/prestashop.conf
<VirtualHost *:80>
    ServerName prestashop
    DocumentRoot /opt/prestashop

    <Directory /opt/prestashop>
        Options FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog /var/log/apache2/prestashop_error.log
    CustomLog /var/log/apache2/prestashop_access.log combined
</VirtualHost>
EOF
$STD a2ensite prestashop
$STD a2dissite 000-default.conf
$STD a2enmod rewrite
$STD systemctl restart apache2
msg_ok "Created Apache VirtualHost"

msg_info "Creating Cron Jobs"
cat <<EOF >/etc/cron.d/prestashop
0 * * * * www-data php /opt/prestashop/modules/gsitemap/gsitemap-cron.php >/dev/null 2>&1
EOF
chmod 644 /etc/cron.d/prestashop
$STD systemctl enable cron
msg_ok "Created Cron Jobs"

motd_ssh
customize
cleanup_lxc
