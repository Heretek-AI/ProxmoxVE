#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/PrestaShop/PrestaShop

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/ztnet-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
# run just stops after the first chunk (in CLI SAPI header() is a no-op, so
# the continuation URL is discarded) and the next hourly run starts over.
# The module's HTTP token cannot drive the continuation either: it is
# substr(Tools::hash('gsitemap/cron'), 0, 10), and PrestaShop 8.2's
# Tools::hash() is bcrypt with a random salt, so no token computed outside
# the generating request ever validates. The token check is skipped only
# for CLI requests (Tools::isPHPCLI()), so this runner serves the shop
# from a throwaway loopback-only 'php -S' with an auto-prepend that makes
# the request look like CLI — capturing the module's real Refresh/Location
# continuation headers and following them (state params included) until a
# full pass completes without redirecting.
cat <<'RUNNER' >/usr/local/bin/prestashop-gsitemap-cron.sh
#!/usr/bin/env bash
set -euo pipefail
PS_ROOT="/opt/prestashop"
PORT="18099"
BASE="http://127.0.0.1:${PORT}"

# Never overlap two sitemap generations (next hourly run included).
# The lock file lives in the shop root: this runner executes as www-data
# via cron.d and cannot create root-owned lock files under /var/lock.
exec 9>"${PS_ROOT}/.prestashop-gsitemap.lock"
if ! flock -n 9; then
  exit 0
fi

# auto_prepend scrub: define STDIN so Tools::isPHPCLI() is true inside the
# private server (token check skipped, as for a real CLI cron run).
PREPEND_TMP="$(mktemp -d)"
cat >"${PREPEND_TMP}/prepend.php" <<'PHP'
<?php
if (!defined('STDIN')) {
    define('STDIN', fopen('php://stdin', 'r'));
}
PHP

SRV_PID=""
cleanup() {
  if [[ -n "${SRV_PID}" ]]; then
    kill "${SRV_PID}" 2>/dev/null || true
  fi
  rm -rf "${PREPEND_TMP}"
}
trap cleanup EXIT

php -d auto_prepend_file="${PREPEND_TMP}/prepend.php" -S "127.0.0.1:${PORT}" -t "${PS_ROOT}" >/dev/null 2>&1 &
SRV_PID=$!

# Wait for the loopback server (static probe: no PHP execution).
READY=""
for _ in $(seq 1 50); do
  if curl -s -o /dev/null "${BASE}/modules/gsitemap/logo.png" 2>/dev/null; then
    READY="1"
    break
  fi
  sleep 0.2
done
if [[ -z "${READY}" ]]; then
  # Never substitute a partial CLI generation for a failed HTTP startup:
  # a bare CLI pass only flushes the first chunk (see above) after the
  # module clears the previous sitemap, leaving a partial sitemap while
  # reporting success. Fail before generation and keep the existing
  # complete sitemap; the next hourly run retries once php -S works.
  echo "prestashop-gsitemap-cron: private server unavailable; skipping generation" >&2
  exit 1
fi

# First request has no continue param: the module empties previous
# sitemaps and flushes the first chunk. Follow its Refresh/Location
# continuation URLs (rewritten onto the loopback server) to completion.
PATH_Q="/modules/gsitemap/gsitemap-cron.php"
for _ in $(seq 1 200); do
  HEADERS="$(curl -sS -D - -o /dev/null "${BASE}${PATH_Q}" 2>/dev/null)" || break
  NEXT=""
  if grep -qi '^refresh:' <<<"${HEADERS}"; then
    NEXT="$(grep -i '^refresh:' <<<"${HEADERS}" | head -n 1 | sed 's/.*url=//I; s/\r$//' | tr -d '[:space:]')"
  elif grep -qi '^location:' <<<"${HEADERS}"; then
    NEXT="$(grep -i '^location:' <<<"${HEADERS}" | head -n 1 | sed 's/^[^:]*: *//I; s/\r$//' | tr -d '[:space:]')"
  fi
  [[ -n "${NEXT}" ]] || break
  # Absolute shop-domain URLs -> loopback path; relative -> root-relative.
  NEXT_PATH="$(printf '%s' "${NEXT}" | sed -E 's#^https?://[^/]+##')"
  [[ "${NEXT_PATH}" == /* ]] || NEXT_PATH="/${NEXT_PATH}"
  PATH_Q="${NEXT_PATH}"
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
