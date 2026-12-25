#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.mailpiler.org

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Piler 1.4.9 amd64 .deb (Ubuntu 26.04 "resolute" build). Verified live
# against Debian 13: the binaries need GLIBC <= 2.38 (Debian 13 ships
# 2.41) and every Depends package exists in Debian 13, so the upstream
# .deb installs and runs on Debian 13 LXC. The SHA256 below is the
# digest published on the GitHub release; a mismatch aborts the install.
PILER_VERSION="1.4.9"
PILER_DEB="piler_${PILER_VERSION}-resolute-d3f4b07_amd64.deb"
PILER_DEB_SHA256="e6f9e5e7bf307f024ea248352b93d5cad0925f0f998b2902e0e64ce0db51859a"
PILER_DEB_URL="https://github.com/jsuto/piler/releases/download/piler-${PILER_VERSION}/${PILER_DEB}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  catdoc \
  cron \
  curl \
  jq \
  libtre5 \
  libzip5 \
  memcached \
  nginx \
  openssl \
  php-curl \
  php-fpm \
  php-gd \
  php-ldap \
  php-memcached \
  php-mysql \
  php-xml \
  php-zip \
  poppler-utils \
  procps \
  python3 \
  python3-mysqldb \
  sysstat \
  tnef \
  unrtf
msg_ok "Installed Dependencies"

APPLICATION="piler" setup_mariadb
systemctl enable --now mariadb
MARIADB_DB_NAME="piler" MARIADB_DB_USER="piler" setup_mariadb_db

msg_info "Installing Piler ${PILER_VERSION}"
$STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "/tmp/${PILER_DEB}" "${PILER_DEB_URL}"
echo "${PILER_DEB_SHA256}  /tmp/${PILER_DEB}" | $STD sha256sum -c -
$STD dpkg -i "/tmp/${PILER_DEB}"
rm -f "/tmp/${PILER_DEB}"
msg_ok "Installed Piler ${PILER_VERSION}"

msg_info "Installing Manticore Search"
$STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /tmp/manticore-repo.noarch.deb "https://repo.manticoresearch.com/manticore-repo.noarch.deb"
$STD dpkg -i /tmp/manticore-repo.noarch.deb
rm -f /tmp/manticore-repo.noarch.deb
$STD apt-get update
$STD apt-get install -y manticore
# Piler runs searchd itself (pilersearch.service) with /etc/piler/manticore.conf;
# the stock Manticore service must stay disabled (upstream installation docs).
$STD systemctl disable --now manticore
msg_ok "Installed Manticore Search"

msg_info "Bootstrapping Piler Database"
for _ in $(seq 1 30); do
  mariadb -u root -e "SELECT 1" >/dev/null 2>&1 && break
  sleep 2
done
$STD mariadb -u "${MARIADB_DB_USER}" -p"${MARIADB_DB_PASS}" "${MARIADB_DB_NAME}" </usr/share/piler/db-mysql.sql
msg_ok "Bootstrapped Piler Database"

msg_info "Configuring Piler"
PILER_FQDN=$(hostname -f 2>/dev/null || hostname)
# SITE_URL must be reachable from a browser. The container hostname
# (often just "piler") is only resolvable inside the container, so
# default SITE_URL to the container IP; keep PILER_FQDN for the mail
# hostname (SMTP_FROMADDR/ADMIN_EMAIL below).
CONTAINER_IP=$(hostname -I | awk '{print $1}')
if [[ -z "${CONTAINER_IP}" ]]; then
  CONTAINER_IP="${PILER_FQDN}"
fi
if [[ -S /run/mysqld/mysqld.sock ]]; then
  MYSQL_SOCKET="/run/mysqld/mysqld.sock"
elif [[ -S /var/run/mysqld/mysqld.sock ]]; then
  MYSQL_SOCKET="/var/run/mysqld/mysqld.sock"
else
  MYSQL_SOCKET="/run/mysqld/mysqld.sock"
fi
sed -e "s/mysqlpwd=verystrongpassword/mysqlpwd=${MARIADB_DB_PASS}/" \
  -e "s/tls_enable=0/tls_enable=1/" \
  -e "s|mysqlsocket=/var/run/mysqld/mysqld.sock|mysqlsocket=${MYSQL_SOCKET}|" \
  -e "s/hostid=.*/hostid=${PILER_FQDN}/" \
  /etc/piler/piler.conf.dist >/etc/piler/piler.conf
chown root:piler /etc/piler/piler.conf
chmod 640 /etc/piler/piler.conf

sed -e "s/MYSQL_HOSTNAME/localhost/g" \
  -e "s/MYSQL_DATABASE/${MARIADB_DB_NAME}/g" \
  -e "s/MYSQL_USERNAME/${MARIADB_DB_USER}/g" \
  -e "s/MYSQL_PASSWORD/${MARIADB_DB_PASS}/g" \
  /etc/piler/manticore.conf.dist >/etc/piler/manticore.conf
# manticore.conf contains the database password: root:piler 0750 keeps
# it readable by pilersearch (piler group) but not other local accounts.
chown root:piler /etc/piler/manticore.conf
chmod 750 /etc/piler/manticore.conf
touch /etc/piler/MANTICORE
chmod 755 /var/piler/stat

cat >/etc/piler/config-site.php <<EOF
<?php

\$config['SITE_NAME'] = '${PILER_FQDN}';
\$config['PATH_PREFIX'] = '/';
\$config['SITE_URL'] = 'http://${CONTAINER_IP}/';
\$config['DIR_BASE'] = '/var/piler/www/';

\$config['SMTP_DOMAIN'] = '${PILER_FQDN}';
\$config['SMTP_FROMADDR'] = 'no-reply@' . \$config['SMTP_DOMAIN'];
\$config['ADMIN_EMAIL'] = 'admin@' . \$config['SMTP_DOMAIN'];

\$config['DB_DRIVER'] = 'mysql';
\$config['DB_PREFIX'] = '';
\$config['DB_HOSTNAME'] = 'localhost';
\$config['DB_USERNAME'] = '${MARIADB_DB_USER}';
\$config['DB_PASSWORD'] = '${MARIADB_DB_PASS}';
\$config['DB_DATABASE'] = '${MARIADB_DB_NAME}';

\$config['SMARTHOST'] = '';
\$config['SMARTHOST_PORT'] = 25;
\$config['RT'] = 1;
EOF
chgrp www-data /etc/piler/config-site.php
chmod 640 /etc/piler/config-site.php

# Upstream postinstall grants the web UI a scoped reload of the piler unit.
printf 'www-data ALL=NOPASSWD: /usr/bin/systemctl reload piler\n' >/etc/sudoers.d/piler
chmod 440 /etc/sudoers.d/piler
msg_ok "Configured Piler"

msg_info "Installing Piler Cron Jobs"
crontab -u piler - <<'CRON'
### PILERSTART
40 3 * * * /usr/libexec/piler/purge.sh
30 6 * * * /usr/bin/php /usr/libexec/piler/generate_stats.php --webui /var/piler/www >/dev/null
*/5 * * * * /usr/bin/find /var/piler/error -type f|wc -l > /var/piler/stat/error
*/5 * * * * /usr/bin/find /var/piler/www/tmp -type f -name i.\* -exec rm -f {} \;
*/10 * * * * /usr/libexec/piler/import.sh
### PILEREND
CRON
msg_ok "Installed Piler Cron Jobs"

msg_info "Configuring Web Server"
systemctl enable --now php8.4-fpm
for _ in $(seq 1 15); do
  [[ -S /run/php/php8.4-fpm.sock ]] && break
  sleep 1
done
PHP_SOCK=$(get_php_fpm_socket)
cat >/etc/nginx/sites-available/piler <<EOF
server {
    listen 80 default_server;
    server_name _;
    root /var/piler/www;
    index index.php;

    location / {
        try_files \$uri \$uri/ /index.php;
    }

    location ~ \.php\$ {
        fastcgi_param SCRIPT_FILENAME \$request_filename;
        fastcgi_pass unix:${PHP_SOCK};
        fastcgi_index index.php;
        include fastcgi_params;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/piler /etc/nginx/sites-enabled/piler
$STD systemctl enable --now php8.4-fpm
$STD systemctl enable --now memcached
$STD systemctl enable --now nginx
# The enable above does not re-read the just-enabled site if nginx was
# already running (e.g. with the Debian default site); validate the
# configuration and reload so the Piler site is actually served.
$STD nginx -t
$STD systemctl reload nginx
msg_ok "Configured Web Server"

msg_info "Starting Piler Services"
$STD systemctl daemon-reload
$STD systemctl enable --now pilersearch
$STD systemctl enable --now piler
$STD systemctl enable --now piler-smtp
msg_ok "Started Piler Services"

cat >~/piler.creds <<EOF
Piler Database Name: ${MARIADB_DB_NAME}
Piler Database Username: ${MARIADB_DB_USER}
Piler Database Password: ${MARIADB_DB_PASS}
Piler Web UI: http://${CONTAINER_IP}/
Piler default administrator: admin@local / pilerrocks (upstream default password - change it immediately after first login)
Piler built-in auditor: auditor@local / auditor (upstream default password - change or disable it, and the administrator password above, before forwarding real mail to this archive)
EOF
chmod 600 ~/piler.creds

motd_ssh
customize
cleanup_lxc
