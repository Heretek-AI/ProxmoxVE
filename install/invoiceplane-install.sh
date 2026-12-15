#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://invoiceplane.com/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# InvoicePlane 1.7.x supports PHP 8.2-8.4 (upstream INSTALLATION.md).
PHP_VERSION="8.4" PHP_APACHE="YES" PHP_MODULE="bcmath,dom,gd,mbstring,mysqli,xml,zip" setup_php
setup_mariadb
MARIADB_DB_NAME="invoiceplane_db" MARIADB_DB_USER="invoiceplane" setup_mariadb_db

msg_info "Installing InvoicePlane"
IP_VERSION="1.7.2"
IP_SHA256="5d70ca0c437e9a35bdadddb4bb98dc89f5cc19527d1dad214579db7d6292f2b8"
IP_ZIP="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://github.com/InvoicePlane/InvoicePlane/releases/download/v${IP_VERSION}/v${IP_VERSION}.zip" -o "$IP_ZIP"
echo "${IP_SHA256}  ${IP_ZIP}" | sha256sum -c - >/dev/null
ensure_dependencies unzip
mkdir -p /opt/invoiceplane
unzip -q -o "$IP_ZIP" -d /opt/invoiceplane
rm -f "$IP_ZIP"
# The release zip wraps everything in a top-level ip/ directory.
if [[ -f /opt/invoiceplane/ip/index.php && ! -f /opt/invoiceplane/index.php ]]; then
  cp -a /opt/invoiceplane/ip/. /opt/invoiceplane/
  rm -rf /opt/invoiceplane/ip
fi
msg_ok "Installed InvoicePlane"

msg_info "Configuring InvoicePlane"
# Pre-fill ipconfig.php so the setup wizard only asks for the admin user.
# The database credentials come from setup_mariadb_db above; the wizard
# writes ENCRYPTION_KEY and flips SETUP_COMPLETED to true when it finishes
# (post_setup_tasks() replaces an existing assignment, so the example's
# SETUP_COMPLETED=false line must be kept).
# IP_URL uses https: Apache terminates TLS below with a generated
# self-signed certificate (replace it with a CA-issued cert for production).
# IPv6 hosts need brackets in URLs but stay raw for the certificate IP SAN.
URL_HOST="${LOCAL_IP}"
if [[ "${LOCAL_IP}" == *:* ]]; then
  URL_HOST="[${LOCAL_IP}]"
fi
cp /opt/invoiceplane/ipconfig.php.example /opt/invoiceplane/ipconfig.php
sed -i \
  -e "s|^IP_URL=.*|IP_URL=https://${URL_HOST}|" \
  -e "s|^DB_HOSTNAME=.*|DB_HOSTNAME=localhost|" \
  -e "s|^DB_USERNAME=.*|DB_USERNAME=${MARIADB_DB_USER}|" \
  -e "s|^DB_PASSWORD=.*|DB_PASSWORD=${MARIADB_DB_PASS}|" \
  -e "s|^DB_DATABASE=.*|DB_DATABASE=${MARIADB_DB_NAME}|" \
  -e "s|^DB_PORT=.*|DB_PORT=3306|" \
  /opt/invoiceplane/ipconfig.php
# SETUP_COMPLETED=false from the example stays: the wizard flips it to true
# on completion. Deleting it would leave setup redirecting to /welcome.

# Writable paths the setup wizard checks (ipconfig.php, uploads/*, logs).
mkdir -p \
  /opt/invoiceplane/uploads/archive \
  /opt/invoiceplane/uploads/customer_files \
  /opt/invoiceplane/uploads/temp/mpdf \
  /opt/invoiceplane/application/logs \
  /opt/invoiceplane/storage/framework/cache/data \
  /opt/invoiceplane/storage/framework/sessions \
  /opt/invoiceplane/storage/logs
chown -R www-data:www-data /opt/invoiceplane
chmod 775 \
  /opt/invoiceplane/uploads \
  /opt/invoiceplane/uploads/archive \
  /opt/invoiceplane/uploads/customer_files \
  /opt/invoiceplane/uploads/temp \
  /opt/invoiceplane/uploads/temp/mpdf \
  /opt/invoiceplane/application/logs \
  /opt/invoiceplane/storage \
  /opt/invoiceplane/storage/framework/cache \
  /opt/invoiceplane/storage/framework/cache/data \
  /opt/invoiceplane/storage/framework/sessions \
  /opt/invoiceplane/storage/logs
chmod 664 /opt/invoiceplane/ipconfig.php
msg_ok "Configured InvoicePlane"

msg_info "Setting up Apache"
# Self-signed certificate for the HTTPS vhost. Replace
# /etc/ssl/certs/invoiceplane.crt and /etc/ssl/private/invoiceplane.key
# with a CA-issued pair (and update ServerName below) for production use.
$STD openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout /etc/ssl/private/invoiceplane.key \
  -out /etc/ssl/certs/invoiceplane.crt \
  -subj "/C=US/O=InvoicePlane/OU=Certificate/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:${LOCAL_IP}"
cat <<EOF >/etc/apache2/sites-available/invoiceplane.conf
<VirtualHost *:80>
  ServerName localhost
  Redirect permanent "/" "https://${URL_HOST}/"
</VirtualHost>

<VirtualHost *:443>
  ServerName localhost
  DocumentRoot /opt/invoiceplane

  SSLEngine on
  SSLCertificateFile /etc/ssl/certs/invoiceplane.crt
  SSLCertificateKeyFile /etc/ssl/private/invoiceplane.key
  SSLProtocol all -SSLv3 -TLSv1 -TLSv1.1

  <Directory /opt/invoiceplane>
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
  </Directory>

  <DirectoryMatch "^/opt/invoiceplane/(application|storage|vendor|system)/">
    Require all denied
  </DirectoryMatch>

  ErrorLog \${APACHE_LOG_DIR}/invoiceplane_error.log
  CustomLog \${APACHE_LOG_DIR}/invoiceplane_access.log combined
</VirtualHost>
EOF
$STD a2enmod ssl rewrite
$STD a2ensite invoiceplane.conf
$STD a2dissite 000-default.conf
$STD systemctl restart apache2
msg_ok "Set up Apache"

motd_ssh
customize
cleanup_lxc
