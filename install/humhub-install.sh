#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/humhub/humhub

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/osticket-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  cron \
  curl \
  jq \
  tar
msg_ok "Installed Dependencies"

# HumHub 1.19 supports PHP 8.2-8.5 (docs/admin/requirements); setup_php
# always installs the base set (curl, dom, intl, mbstring, xml, zip, pdo via
# mysql, ...). HumHub additionally requires gd, exif and fileinfo, and
# recommends imagick (image processing); ldap is optional upstream and
# skipped. Apache + mod_rewrite serve the app (pretty URLs via
# .htaccess.dist) plus xsendfile for file downloads, per the upstream
# Apache/php-fpm Server Setup guide.
PHP_VERSION="8.4" PHP_FPM="YES" PHP_APACHE="YES" PHP_MODULE="gd,exif,fileinfo,imagick" setup_php
# The php-fpm pool and the Apache module read separate php.ini files, so
# the upstream-recommended upload/execution limits go into both.
for php_ini in "/etc/php/${PHP_VERSION}/fpm/php.ini" "/etc/php/${PHP_VERSION}/apache2/php.ini"; do
  if [[ -f "${php_ini}" ]]; then
    sed -i \
      -e 's/^upload_max_filesize.*/upload_max_filesize = 128M/' \
      -e 's/^post_max_size.*/post_max_size = 128M/' \
      -e 's/^max_execution_time.*/max_execution_time = 600/' \
      "${php_ini}"
  fi
done
$STD apt-get install -y libapache2-mod-xsendfile
$STD a2enmod xsendfile
setup_mariadb
MARIADB_DB_NAME="humhub" MARIADB_DB_USER="humhub" setup_mariadb_db

msg_info "Installing HumHub"
HUMHUB_VERSION="1.19.5"
HUMHUB_SHA256="1cad49d10dfc7afe1bdb028214d504630d62f82ec3ca8bc7ce42a6b988e7db00"
HUMHUB_TGZ="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  "https://downloads.cdn.humhub.io/install/humhub-${HUMHUB_VERSION}.tar.gz" -o "${HUMHUB_TGZ}"
echo "${HUMHUB_SHA256}  ${HUMHUB_TGZ}" | sha256sum -c - >/dev/null
mkdir -p /var/www/humhub
tar xzf "${HUMHUB_TGZ}" -C /var/www/humhub --strip-components=1
rm -f "${HUMHUB_TGZ}"
# Pretty URLs on Apache: upstream ships .htaccess.dist in the web root.
cp /var/www/humhub/.htaccess.dist /var/www/humhub/.htaccess
chown -R www-data:www-data /var/www/humhub
find /var/www/humhub -type d -exec chmod 755 {} \;
find /var/www/humhub -type f -exec chmod 644 {} \;
# Version stamp read by check_for_gh_release in ct/humhub.sh.
printf '%s\n' "${HUMHUB_VERSION}" >"${HOME:-/root}/.humhub"
msg_ok "Installed HumHub ${HUMHUB_VERSION}"

msg_info "Creating Updater"
# Used by update_script. Downloads the target release over HTTPS, verifies
# its SHA-256 against the official release API (api.humhub.com — the same
# data the humhub.com downloads page serves; upstream publishes no checksum
# sidecar next to the tarball on the CDN), and only then stops Apache and
# overlays the new tree, restoring wizard-written config (protected/config,
# protected/modules, uploads/, .htaccess, .env) from the outgoing tree.
# The version stamp ~/.humhub is written only once migrations succeed.
cat <<'UPDATE_EOF' >/usr/local/bin/humhub-update
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/var/www/humhub"
target="${1:-}"
if [[ -z "${target}" ]]; then
  echo "usage: humhub-update <version>" >&2
  exit 1
fi
target="${target#v}"
if [[ ! "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "refusing invalid version: ${target}" >&2
  exit 1
fi
if [[ ! -f "${APP_DIR}/protected/yii" ]]; then
  echo "refusing to update: ${APP_DIR}/protected/yii is missing" >&2
  exit 1
fi
tmp="$(mktemp -d)"
stopped=0
cleanup_updater() {
  if [[ "${stopped}" -eq 1 ]]; then
    systemctl start apache2 2>/dev/null || true
  fi
  rm -rf "${tmp}"
}
trap cleanup_updater EXIT
tgz="${tmp}/humhub-${target}.tar.gz"
# Resolve the official tarball URL + SHA-256 from the release API. The
# release object lists per-format packages (zip, targz) with url/sha256;
# fail closed if the entry is missing or malformed rather than deploying
# an unverified tarball.
api_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 60 https://api.humhub.com/v1/core/releases)"
pkg_url="$(printf '%s' "${api_json}" | jq -r --arg v "${target}" \
  '.releases[] | select(.version == $v) | .packages.targz.url // empty' | head -n 1)"
pkg_sha256="$(printf '%s' "${api_json}" | jq -r --arg v "${target}" \
  '.releases[] | select(.version == $v) | .packages.targz.sha256 // empty' | head -n 1)"
if [[ ! "${pkg_url}" =~ ^https://downloads\.cdn\.humhub\.io/install/humhub-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz$ ]] ||
  [[ ! "${pkg_sha256}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "ERROR: no verified tarball published for HumHub ${target}; refusing to install unverified" >&2
  exit 1
fi
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 900 "${pkg_url}" -o "${tgz}"
echo "${pkg_sha256}  ${tgz}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for humhub-${target}.tar.gz" >&2
  exit 1
}
mkdir -p "${tmp}/unpacked"
tar xzf "${tgz}" -C "${tmp}/unpacked"
if [[ ! -f "${tmp}/unpacked/humhub-${target}/protected/yii" ]]; then
  echo "refusing to update: release layout unexpected (no protected/yii)" >&2
  exit 1
fi
# Overlay onto a staging copy of the live root first, not onto the live
# tree: a failure there (e.g. disk full) leaves the running code untouched.
# Only once the staging tree is complete is it swapped in; the previous
# tree is kept as .prev until that swap succeeds, so a failed swap can
# still roll back.
staging="${tmp}/staging"
cp -a "${APP_DIR}" "${staging}"
cp -a "${tmp}/unpacked/humhub-${target}/." "${staging}/"
# Restore operator state the manual-upgrade guide preserves across updates:
# wizard-written config + modules, uploaded files, pretty-URL rules and
# the optional .env. cp -a of a missing source fails, so guard each one.
for preserved in protected/config protected/modules; do
  if [[ -d "${APP_DIR}/${preserved}" ]]; then
    rm -rf "${staging:?}/${preserved}"
    mkdir -p "$(dirname "${staging}/${preserved}")"
    cp -a "${APP_DIR}/${preserved}" "${staging}/${preserved}"
  fi
done
if [[ -d "${APP_DIR}/uploads" ]]; then
  cp -a "${APP_DIR}/uploads/." "${staging}/uploads/"
fi
for preserved_file in .htaccess .env; do
  if [[ -f "${APP_DIR}/${preserved_file}" ]]; then
    cp -a "${APP_DIR}/${preserved_file}" "${staging}/${preserved_file}"
  fi
done
chown -R www-data:www-data "${staging}"
# The download+verify+staging work above must never stop the service: this
# is the first point the live tree is touched, per the update contract.
stopped=1
systemctl stop apache2 || true
prev="${tmp}/prev"
if [[ -d "${APP_DIR}" ]]; then
  mv "${APP_DIR}" "${prev}" || {
    echo "refusing to update: could not set the live tree aside" >&2
    exit 1
  }
fi
if ! mv "${staging}" "${APP_DIR}"; then
  echo "ERROR: staging tree could not be moved into ${APP_DIR}; restoring previous tree" >&2
  [[ -d "${prev}" ]] && mv "${prev}" "${APP_DIR}" || true
  exit 1
fi
chown -R www-data:www-data "${APP_DIR}"
cd "${APP_DIR}/protected" || exit 1
runuser -u www-data -- php yii migrate/up --includeModuleMigrations=1 --interactive=0
runuser -u www-data -- php yii module/update-all --interactive=0
systemctl start apache2
stopped=0
printf '%s\n' "${target}" >"${HOME:-/root}/.humhub"
echo "Installed HumHub ${target}"
UPDATE_EOF
chmod 755 /usr/local/bin/humhub-update
msg_ok "Created Updater"

msg_info "Creating Apache VirtualHost"
cat <<EOF >/etc/apache2/sites-available/humhub.conf
<VirtualHost *:80>
  ServerName localhost
  DocumentRoot /var/www/humhub

  <Directory /var/www/humhub>
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
  </Directory>

  <DirectoryMatch "^/var/www/humhub/(\.|protected|themes/[A-Za-z0-9_-]+/views|uploads/file)">
    Require all denied
  </DirectoryMatch>

  <FilesMatch "^\.">
    Require all denied
  </FilesMatch>

  ErrorLog \${APACHE_LOG_DIR}/humhub_error.log
  CustomLog \${APACHE_LOG_DIR}/humhub_access.log combined
</VirtualHost>
EOF
$STD a2enmod rewrite
$STD a2ensite humhub.conf
$STD a2dissite 000-default.conf
$STD systemctl restart apache2
msg_ok "Created Apache VirtualHost"

# Required HumHub cron jobs (docs/admin/cron-jobs): cron/run executes the
# scheduled jobs (hourly/daily tasks, mail summaries) and queue/run drains
# the asynchronous job queue; both run every minute as www-data. The jobs
# only do useful work once the browser wizard has written the database
# config (protected/config/dynamic.php).
msg_info "Creating Cron Jobs"
cat <<'CRON_EOF' >/etc/cron.d/humhub
* * * * * www-data /usr/bin/php /var/www/humhub/protected/yii queue/run >/dev/null 2>&1
* * * * * www-data /usr/bin/php /var/www/humhub/protected/yii cron/run >/dev/null 2>&1
CRON_EOF
chmod 644 /etc/cron.d/humhub
$STD systemctl enable cron
msg_ok "Created Cron Jobs"

msg_info "Saving database credentials"
umask 077
cat <<EOF >/root/humhub-db-credentials
db_name=$MARIADB_DB_NAME
db_user=$MARIADB_DB_USER
db_password=$MARIADB_DB_PASS
EOF
umask 022
chmod 600 /root/humhub-db-credentials
msg_ok "Saved database credentials to /root/humhub-db-credentials"

motd_ssh
customize
cleanup_lxc
