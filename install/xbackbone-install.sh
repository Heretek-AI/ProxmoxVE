#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SergiX44/XBackBone | Docs: https://sergix44.github.io/XBackBone/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  nginx \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing PHP"
export PHP_VERSION="8.4"
PHP_FPM="YES" PHP_MODULE="mbstring" PHP_UPLOAD_MAX_FILESIZE="512M" PHP_POST_MAX_SIZE="512M" setup_php
msg_ok "Installed PHP"

msg_info "Installing XBackBone"
fetch_and_deploy_gh_release "xbackbone" "SergiX44/XBackBone" "prebuild" "latest" "/opt/xbackbone" "release-*.zip"
msg_ok "Installed XBackBone"

msg_info "Configuring XBackBone"
mkdir -p /opt/xbackbone/storage
cat <<EOF >/opt/xbackbone/config.php
<?php

return [
    'base_url' => 'http://${LOCAL_IP}',
    'db' => [
        'connection' => 'sqlite',
        'dsn' => '/opt/xbackbone/resources/database/xbackbone.db',
        'username' => null,
        'password' => null,
    ],
    'storage' => [
        'driver' => 'local',
        'path' => '/opt/xbackbone/storage',
    ],
];
EOF
$STD php /opt/xbackbone/bin/migrate --install
chown -R www-data:www-data /opt/xbackbone
chmod -R ug+rwX /opt/xbackbone/resources/database \
  /opt/xbackbone/resources/cache \
  /opt/xbackbone/resources/sessions \
  /opt/xbackbone/storage \
  /opt/xbackbone/logs
msg_ok "Configured XBackBone"

msg_info "Configuring Nginx"
PHP_SOCK=$(get_php_fpm_socket)
cat <<EOF >/etc/nginx/sites-available/xbackbone
server {
    listen 80;
    server_name ${LOCAL_IP};
    root /opt/xbackbone;
    index index.php;

    charset utf-8;
    client_max_body_size 512m;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    error_page 404 /index.php;

    location ~ \.php\$ {
        fastcgi_pass unix:${PHP_SOCK};
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME \$realpath_root\$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~ ^/(app|bin|bootstrap|resources|storage|vendor|logs)/ {
        deny all;
    }

    location = /CHANGELOG.md {
        deny all;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }
}
EOF
nginx_enable_site xbackbone
msg_ok "Configured Nginx"

msg_info "Saving Credentials"
cat <<EOF >~/xbackbone.creds
XBackBone Credentials
Username: admin
Password: admin
Change the password immediately after your first login.
EOF
chmod 600 ~/xbackbone.creds
msg_ok "Saved Credentials"

motd_ssh
customize
cleanup_lxc
