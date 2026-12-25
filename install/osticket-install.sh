#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/osticket/osticket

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

# osTicket 1.18.x requires PHP 8.2-8.4 (8.4 recommended) with mod_rewrite
# and the mysqli extension; gd/imap/intl/mbstring/xml/curl/zip/apcu and
# opcache come from setup_php's base set, imap and mysqli are added here.
PHP_VERSION="8.4" PHP_APACHE="YES" PHP_MODULE="imap,mysqli" setup_php
setup_mariadb
MARIADB_DB_NAME="osticket" MARIADB_DB_USER="osticket" MARIADB_DB_CREDS_FILE="${HOME}/osticket.creds" setup_mariadb_db

msg_info "Installing osTicket"
OSTICKET_VERSION="1.18.5"
OSTICKET_SHA256="f4babd1a60e83710a3e5b78ac2c53ab48b5d84ff1a0b73722a20269ede89f27b"
OSTICKET_ZIP="$(mktemp)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 "https://github.com/osticket/osticket/releases/download/v${OSTICKET_VERSION}/osTicket-v${OSTICKET_VERSION}.zip" -o "$OSTICKET_ZIP"
echo "${OSTICKET_SHA256}  ${OSTICKET_ZIP}" | sha256sum -c - >/dev/null
mkdir -p /opt/osticket
unzip -q -o "$OSTICKET_ZIP" -d /opt/osticket
rm -f "$OSTICKET_ZIP"
# The release zip wraps the application in an upload/ directory (plus a
# scripts/ helper directory). Per upstream docs the upload/ contents are
# the web root; scripts/ stays outside it under /opt/osticket-scripts.
cp -a /opt/osticket/upload/. /opt/osticket/
rm -rf /opt/osticket/upload
if [[ -d /opt/osticket/scripts ]]; then
  mv /opt/osticket/scripts /opt/osticket-scripts
fi
# Seed the config the browser wizard rewrites: it replaces the sample
# placeholders (database credentials, secret salt) and flips OSTINSTALLED
# to true when it finishes. www-data must be able to write it during setup;
# the wizard's final step (and the post-install note) sets it back to 0644.
cp /opt/osticket/include/ost-sampleconfig.php /opt/osticket/include/ost-config.php
chown -R www-data:www-data /opt/osticket
chmod 664 /opt/osticket/include/ost-config.php
# Version stamp read by check_for_gh_release in ct/osticket.sh.
printf '%s\n' "${OSTICKET_VERSION}" >"${HOME:-/root}/.osticket"
msg_ok "Installed osTicket"

msg_info "Creating Updater"
# Used by update_script. Downloads the target release over HTTPS (upstream
# publishes no checksum for later releases, so the version stamp in the
# zip's bootstrap.php is cross-checked before anything is overlaid),
# overlays upload/ onto the live tree while preserving the wizard-written
# include/ost-config.php, and stamps ~/.osticket only on success.
cat <<'UPDATE_EOF' >/usr/local/bin/osticket-update
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/opt/osticket"
target="${1:-}"
if [[ -z "${target}" ]]; then
  echo "usage: osticket-update <version>" >&2
  exit 1
fi
target="${target#v}"
if [[ ! "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "refusing invalid version: ${target}" >&2
  exit 1
fi
if [[ ! -f "${APP_DIR}/include/ost-config.php" ]]; then
  echo "refusing to update: ${APP_DIR}/include/ost-config.php is missing" >&2
  exit 1
fi
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
zip="${tmp}/osTicket-v${target}.zip"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  "https://github.com/osticket/osticket/releases/download/v${target}/osTicket-v${target}.zip" -o "${zip}"
unzip -q -o "${zip}" -d "${tmp}/unpacked"
if [[ ! -f "${tmp}/unpacked/upload/bootstrap.php" ]]; then
  echo "refusing to update: release layout unexpected (no upload/bootstrap.php)" >&2
  exit 1
fi
if ! grep -q "THIS_VERSION', 'v${target}'" "${tmp}/unpacked/upload/bootstrap.php"; then
  echo "refusing to update: bootstrap.php version does not match v${target}" >&2
  exit 1
fi
cp -a "${APP_DIR}/include/ost-config.php" "${tmp}/ost-config.php.bak"
# Overlay onto a staging copy of the live root first, not onto the live
# tree: a cp failure there (e.g. disk full) leaves the running code
# untouched instead of partly overwritten. Only once the staging tree is
# complete is it swapped in; the previous tree is kept as .prev until that
# swap succeeds, so a failed swap can still roll back.
staging="${tmp}/staging"
cp -a "${APP_DIR}" "${staging}"
cp -a "${tmp}/unpacked/upload/." "${staging}/"
cp -a "${tmp}/ost-config.php.bak" "${staging}/include/ost-config.php"
chown -R www-data:www-data "${staging}"
# Stage the scripts helper tree the same way: overlaying it in place after
# the app swap could leave it partly overwritten on failure.
scripts_staging=""
if [[ -d /opt/osticket-scripts && -d "${tmp}/unpacked/scripts" ]]; then
  scripts_staging="${tmp}/staging-scripts"
  cp -a /opt/osticket-scripts "${scripts_staging}"
  cp -a "${tmp}/unpacked/scripts/." "${scripts_staging}/"
  chown -R www-data:www-data "${scripts_staging}" || true
fi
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
if [[ -n "${scripts_staging}" ]]; then
  scripts_prev="${tmp}/prev-scripts"
  scripts_swap_failed=0
  mv /opt/osticket-scripts "${scripts_prev}" || scripts_swap_failed=1
  if [[ "${scripts_swap_failed}" -eq 0 ]] &&
    ! mv "${scripts_staging}" /opt/osticket-scripts; then
    scripts_swap_failed=1
    rm -rf /opt/osticket-scripts
  fi
  if [[ "${scripts_swap_failed}" -eq 1 ]]; then
    echo "ERROR: staged scripts tree could not be swapped in; restoring previous trees" >&2
    [[ -d "${scripts_prev}" ]] && mv "${scripts_prev}" /opt/osticket-scripts || true
    rm -rf "${APP_DIR}"
    [[ -d "${prev}" ]] && mv "${prev}" "${APP_DIR}" || true
    exit 1
  fi
  chown -R www-data:www-data /opt/osticket-scripts || true
fi
chown -R www-data:www-data "${APP_DIR}"
printf '%s\n' "${target}" >"${HOME:-/root}/.osticket"
UPDATE_EOF
chmod 755 /usr/local/bin/osticket-update
msg_ok "Created Updater"

msg_info "Creating Apache VirtualHost"
cat <<EOF >/etc/apache2/sites-available/osticket.conf
<VirtualHost *:80>
  ServerName localhost
  DocumentRoot /opt/osticket

  <Directory /opt/osticket>
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
  </Directory>

  <DirectoryMatch "^/opt/osticket/include/">
    Require all denied
  </DirectoryMatch>

  ErrorLog \${APACHE_LOG_DIR}/osticket_error.log
  CustomLog \${APACHE_LOG_DIR}/osticket_access.log combined
</VirtualHost>
EOF
$STD a2enmod rewrite
$STD a2ensite osticket.conf
$STD a2dissite 000-default.conf
$STD systemctl restart apache2
msg_ok "Created Apache VirtualHost"

# Local CLI cron (api/cron.php refuses non-CLI calls): polls mailboxes and
# runs background tasks every five minutes, per upstream docs. It only
# does useful work once the wizard has written a real ost-config.php.
msg_info "Creating Cron Jobs"
cat <<'CRON_EOF' >/etc/cron.d/osticket
*/5 * * * * www-data /usr/bin/php /opt/osticket/api/cron.php >/dev/null 2>&1
CRON_EOF
chmod 644 /etc/cron.d/osticket
$STD systemctl enable cron
msg_ok "Created Cron Jobs"

motd_ssh
customize
cleanup_lxc
