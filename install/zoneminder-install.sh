#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.zoneminder.com | https://github.com/ZoneMinder/zoneminder

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Installation follows the upstream Debian guide
# (installationguide/debian): Apache + MariaDB first, then the
# zoneminder package from Debian, its schema, Apache configuration,
# and the zoneminder service. ZoneMinder is served by Apache at /zm.

msg_info "Installing Dependencies"
$STD apt-get install -y \
  apache2 \
  ffmpeg \
  libapache2-mod-php \
  php
msg_ok "Installed Dependencies"

setup_mariadb
MARIADB_DB_NAME="zm" MARIADB_DB_USER="zmuser" MARIADB_DB_CREDS_FILE="${HOME}/zoneminder.creds" setup_mariadb_db

msg_info "Installing ZoneMinder"
$STD apt-get install -y zoneminder
msg_ok "Installed ZoneMinder"

msg_info "Creating ZoneMinder Database Schema"
$STD mariadb -u root </usr/share/zoneminder/db/zm_create.sql
msg_ok "Created ZoneMinder Database Schema"

# Upstream ships a well-known default database password (zmpass) in
# /etc/zm/zm.conf and documents that the file must not be edited;
# overrides belong in /etc/zm/conf.d/. Point ZoneMinder at the
# generated database password there instead of keeping the default.
msg_info "Configuring ZoneMinder Database Access"
cat <<EOF >/etc/zm/conf.d/zz-install.conf
ZM_DB_NAME=zm
ZM_DB_USER=zmuser
ZM_DB_PASS=${MARIADB_DB_PASS}
ZM_DB_HOST=localhost
EOF
chgrp www-data /etc/zm/zm.conf /etc/zm/conf.d/zz-install.conf
chmod 640 /etc/zm/conf.d/zz-install.conf
msg_ok "Configured ZoneMinder Database Access"

# The schema creates the web admin account with an upstream-known
# password. Replace it with a generated one (ZoneMinder verifies
# bcrypt hashes with password_verify, see includes/auth.php) and
# record it next to the database credentials setup_mariadb_db wrote.
# The Debian schema also initializes ZM_OPT_USE_AUTH to 0, which
# leaves the web interface open as defaultUser (Monitor and System
# Edit permissions) regardless of the password, so enable
# authentication in the same step, before the services start below.
msg_info "Setting ZoneMinder Web Admin Password"
ZM_ADMIN_USER="admin"
ZM_ADMIN_PASS="$(random_password 24)"
ZM_ADMIN_HASH="$(ZM_ADMIN_PASS="${ZM_ADMIN_PASS}" php -r 'echo password_hash(getenv("ZM_ADMIN_PASS"), PASSWORD_BCRYPT);')"
$STD mariadb -u root zm <<EOF
UPDATE Users SET Password='${ZM_ADMIN_HASH}' WHERE Username='${ZM_ADMIN_USER}';
UPDATE Config SET Value='1' WHERE Name='ZM_OPT_USE_AUTH';
EOF
{
  echo ""
  echo "ZoneMinder Web UI"
  echo "URL: http://<container-ip>/zm"
  echo "Username: ${ZM_ADMIN_USER}"
  echo "Password: ${ZM_ADMIN_PASS}"
} >>"${HOME}/zoneminder.creds"
chmod 600 "${HOME}/zoneminder.creds"
msg_ok "Set ZoneMinder Web Admin Password"

msg_info "Configuring Apache for ZoneMinder"
$STD a2enconf zoneminder
$STD a2enmod cgi rewrite headers expires
# Local USB/V4L2 cameras need the web user in the video group
# (upstream Debian guide, step 6); harmless for IP cameras.
$STD usermod -aG video www-data
msg_ok "Configured Apache for ZoneMinder"

msg_info "Starting ZoneMinder"
$STD systemctl restart apache2
$STD systemctl enable --now zoneminder
msg_ok "Started ZoneMinder"

motd_ssh
customize
cleanup_lxc
