#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/leepeuker/movary

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes no release assets or checksums (Docker images only), so
# the install is pinned to an exact release tag and the commit it must resolve
# to. Updating later re-resolves the newest numeric release tag the same way.
MOVARY_VERSION="0.84.1"
MOVARY_COMMIT="89100b6a2edfa2106004f7e610ddb438d5d5e1be"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  nginx \
  openssl \
  supervisor
msg_ok "Installed Dependencies"

# PHP 8.6 + PHP-FPM per upstream manual installation: SQLite is the default
# database mode, so pdo-sqlite/sqlite3 cover the bundled database. curl, ctype,
# mbstring and zip are part of setup_php's base set; pdo-sqlite is explicit.
PHP_VERSION="8.6" PHP_FPM="YES" PHP_MODULE="pdo-sqlite" setup_php
setup_composer

msg_info "Cloning Movary ${MOVARY_VERSION}"
$STD git clone --branch "${MOVARY_VERSION}" --depth 1 https://github.com/leepeuker/movary.git /opt/movary
cd /opt/movary || exit
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ "${CLONED_COMMIT}" != "${MOVARY_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned ${MOVARY_VERSION} commit ${MOVARY_COMMIT}!"
  exit 1
fi
msg_ok "Cloned Movary ${MOVARY_VERSION}"

# SQLite is the default (DATABASE_MODE unset). APPLICATION_URL is left unset:
# it is optional and can be set later in the Web UI. TMDB_API_KEY is likewise
# omitted on purpose — an empty value in .env would take precedence over the
# Web UI setting forever and the key could never be configured after sign-in.
get_lxc_ip
URL_HOST="${LOCAL_IP}"
if [[ "${LOCAL_IP}" == *:* ]]; then
  URL_HOST="[${LOCAL_IP}]"
fi

msg_info "Installing Movary Dependencies"
cd /opt/movary || exit
$STD composer install --no-dev --no-interaction --no-progress --prefer-dist
msg_ok "Installed Movary Dependencies"

msg_info "Configuring Movary"
APP_SECRET="$(openssl rand -hex 32)"
cat <<EOF >/opt/movary/.env
APPLICATION_SECRET=${APP_SECRET}
APPLICATION_URL=http://${URL_HOST}
EOF
chmod 600 /opt/movary/.env
mkdir -p /opt/movary/storage/logs
$STD chown -R www-data:www-data /opt/movary/storage
msg_ok "Configured Movary"

msg_info "Running Database Migrations"
$STD php bin/console.php database:migration:migrate
$STD php bin/console.php storage:link
printf '%s\n' "${MOVARY_VERSION}" >/opt/movary/.installed-version
msg_ok "Ran Database Migrations"

msg_info "Creating Movary Worker Service"
cat <<EOF >/etc/systemd/system/movary.service
[Unit]
Description=Movary Job Processing Service
After=network.target php8.6-fpm.service
Wants=php8.6-fpm.service

[Service]
Type=simple
User=www-data
WorkingDirectory=/opt/movary
ExecStart=/usr/bin/php /opt/movary/bin/console.php jobs:process
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now movary.service
msg_ok "Created Movary Worker Service"

msg_info "Setting up nginx"
# Mirrors upstream build/config/conf.d/default.conf (nginx + PHP-FPM),
# retargeted to the Debian php8.6-fpm socket and port 80.
PHP_SOCK="$(get_php_fpm_socket)"
cat <<EOF >/etc/nginx/sites-available/movary.conf
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    root /opt/movary/public;
    index index.php;

    sendfile off;
    tcp_nodelay on;

    location / {
        rewrite ^(.+)/+\$ \$1 permanent;
        try_files \$uri \$uri/ /index.php\$is_args\$args;
    }

    location ~ \.php\$ {
        try_files \$uri =404;
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:${PHP_SOCK};
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_index index.php;
        include fastcgi_params;
    }

    location ~* /serviceWorker\.js\$ {
        expires -1;
    }

    location ~* \.(jpg|jpeg|gif|png|css|js|ico|xml)\$ {
        expires 5d;
    }

    location ~ /\. {
        log_not_found off;
        deny all;
    }
}
EOF
nginx_enable_site movary.conf
msg_ok "Set up nginx"

motd_ssh
customize
cleanup_lxc
