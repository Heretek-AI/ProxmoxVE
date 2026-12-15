#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/PrestaShop/PrestaShop

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/ztnet-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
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
  curl \
  unzip
msg_ok "Installed Dependencies"

# PrestaShop 8.2.x (the newest asset-carrying release) caps PHP at 8.1
# (install/install_version.php: _PS_INSTALL_MAXIMUM_PHP_VERSION_ID_ 81099);
# on PHP 8.3+ the browser wizard stops at the missing-requirements page.
PHP_VERSION="8.1" PHP_APACHE="YES" PHP_MEMORY_LIMIT="512M" PHP_UPLOAD_MAX_FILESIZE="128M" PHP_POST_MAX_SIZE="128M" PHP_MAX_EXECUTION_TIME="300" setup_php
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

# The gsitemap module flushes 25,000 links per chunk, then continues via
# an HTTP Refresh/redirect to gsitemap-cron.php?continue=1&... — a bare CLI
# run just stops after the first chunk and the next hourly run starts over.
# This runner performs the first pass in-process, then follows the
# continuation URL over HTTP (same protocol, same token) until the module
# finishes a full pass without redirecting. The token is Tools::hash()
# truncated to 10 chars, i.e. md5(_COOKIE_KEY_ . 'gsitemap/cron')[0:10];
# _COOKIE_KEY_ is read from the shop's own settings file.
cat <<'RUNNER' >/usr/local/bin/prestashop-gsitemap-cron.sh
#!/usr/bin/env bash
set -euo pipefail
PS_ROOT="/opt/prestashop"
php "$PS_ROOT/modules/gsitemap/gsitemap-cron.php" >/dev/null 2>&1 || true
COOKIE_KEY="$(sed -n "s/.*define('_COOKIE_KEY_', *'\([^']*\)'.*/\1/p" "$PS_ROOT/config/settings.inc.php" | head -n 1)"
[[ -n "$COOKIE_KEY" ]] || exit 0
TOKEN="$(printf '%s' "${COOKIE_KEY}gsitemap/cron" | md5sum | cut -c1-10)"
DOMAIN="$(php -r "require '$PS_ROOT/config/config.inc.php'; echo Tools::getShopDomain(false, true);")"
BASE_URI="$(php -r "require '$PS_ROOT/config/config.inc.php'; echo __PS_BASE_URI__;")"
URL="http://${DOMAIN}${BASE_URI}modules/gsitemap/gsitemap-cron.php?continue=1&token=${TOKEN}"
for _ in $(seq 1 200); do
  HEADERS="$(curl -fsS -D - -o /dev/null "$URL" 2>/dev/null)" || break
  NEXT=""
  if grep -qi '^refresh:' <<<"$HEADERS"; then
    NEXT="$(grep -i '^refresh:' <<<"$HEADERS" | head -n 1 | sed 's/.*url=//I; s/\r$//' | tr -d '[:space:]')"
  elif grep -qi '^location:' <<<"$HEADERS"; then
    NEXT="$(grep -i '^location:' <<<"$HEADERS" | head -n 1 | sed 's/^[^:]*: *//I; s/\r$//' | tr -d '[:space:]')"
  fi
  [[ -n "$NEXT" ]] || break
  case "$NEXT" in http://* | https://*) URL="$NEXT" ;; *) URL="http://${DOMAIN}${NEXT}" ;; esac
  sleep 5
done
RUNNER
chmod 755 /usr/local/bin/prestashop-gsitemap-cron.sh

msg_info "Creating Cron Jobs"
cat <<EOF >/etc/cron.d/prestashop
0 * * * * www-data /usr/local/bin/prestashop-gsitemap-cron.sh >/dev/null 2>&1
EOF
chmod 644 /etc/cron.d/prestashop
$STD systemctl enable cron
msg_ok "Created Cron Jobs"

motd_ssh
customize
cleanup_lxc
