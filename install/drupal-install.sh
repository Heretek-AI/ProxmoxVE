#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.drupal.org/project/drupal

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/friendica-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. Drupal 11.5.0 is the latest stable Drupal 11
# release (Dec 2026). It is pinned instead of Drupal 12.0.0 (the newest
# major) because 12.0.0 pins Symfony 8.2, for which no stable Drush
# release exists yet: the latest stable Drush 13.8.1 requires Symfony
# ^6 || ^7, so `composer require drush/drush` refuses to resolve against
# 12.0.0 (verified locally). 11.5.0 ships Symfony 7.4, satisfies
# Drush 13.8.1, keeps a supported upgrade path to Drupal 12 (sites must
# update to 11.5 or higher before 12), and stays on security support
# until August 2027. Bump all three pins together when moving.
DRUPAL_VERSION="11.5.0"
DRUPAL_SHA256="f2138ac02cbb90ef705990338b465cd6b35f418f974fb8fc9de1b8949c2e6b85"
DRUPAL_URL="https://ftp.drupal.org/files/projects/drupal-${DRUPAL_VERSION}.tar.gz"
# Latest stable Drush (13.8.1, Nov 2026). Drush is not bundled in the
# release tarball; upstream requires `composer require drush/drush`
# (drush.org install docs). Pinned exactly so the CLI behaves here
# matches the version verified against this pin.
DRUSH_VERSION="13.8.1"
APP_DIR="/opt/drupal"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  nginx
msg_ok "Installed Dependencies"

msg_info "Installing PHP 8.4-FPM"
# Drupal 11.5 requires PHP >=8.3.0 (core/composer.json) and ext-gd;
# setup_php's base set covers gd, intl, mbstring, xml, zip, pdo_mysql.
export PHP_VERSION="8.4"
PHP_FPM="YES" setup_php
msg_ok "Installed PHP"

setup_composer

setup_mariadb
MARIADB_DB_NAME="drupal" MARIADB_DB_USER="drupal" setup_mariadb_db

msg_info "Creating Drupal Updater"
cat <<'EOF' >/usr/local/bin/drupal-update
#!/usr/bin/env bash
# Downloads the pinned official Drupal release tarball from
# ftp.drupal.org, verifies its SHA-256 sum, and installs it under
# /opt/drupal (nginx + PHP-FPM docroot). Drush is then re-pinned from
# the live Composer requirements, and (only when an existing installed
# site is present) database updates + a cache rebuild run against
# MariaDB. Usage: drupal-update [version]
# The tarball for 11.x uses the legacy-project layout: the extracted
# tree root IS the docroot (index.php, core/, sites/, vendor/ at its
# top level), unlike the recommended-project web/ layout.
set -euo pipefail

DRUPAL_VERSION="${1:-11.5.0}"
app_dir="/opt/drupal"

case "${DRUPAL_VERSION}" in
11.5.0)
  expected="f2138ac02cbb90ef705990338b465cd6b35f418f974fb8fc9de1b8949c2e6b85"
  ;;
*)
  echo "ERROR: Drupal ${DRUPAL_VERSION} is not a pinned release; refusing to guess its checksum" >&2
  exit 1
  ;;
esac

asset="drupal-${DRUPAL_VERSION}.tar.gz"
base_url="https://ftp.drupal.org/files/projects"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

# Reject absolute or parent-traversing archive entries before anything
# is extracted to a staging tree the live swap will trust.
tar -tzf "${tmpdir}/${asset}" >"${tmpdir}/names.txt" || {
  echo "ERROR: cannot list ${asset} contents; refusing to deploy" >&2
  exit 1
}
if grep -Eq '^/|(^|/)\.\.(/|$)' "${tmpdir}/names.txt"; then
  echo "ERROR: ${asset} contains an absolute or parent-traversing path; refusing to deploy" >&2
  exit 1
fi

mkdir -p "${tmpdir}/extract"
tar -xzf "${tmpdir}/${asset}" -C "${tmpdir}/extract"
stage="${tmpdir}/extract/drupal-${DRUPAL_VERSION}"
[[ -f "${stage}/index.php" && -f "${stage}/core/composer.json" && -d "${stage}/vendor" && -d "${stage}/sites/default" ]] || {
  echo "ERROR: extracted ${asset} is missing index.php/core/vendor/sites; refusing to deploy" >&2
  exit 1
}

# Serialize concurrent updaters: .new/.old are shared paths, and without
# a lock a second run could delete the staging tree while the first is
# mid-swap. Hold an exclusive flock from before staging through swap
# cleanup; the lock is released automatically when this process exits.
parent="$(dirname "${app_dir}")"
exec 9>"/run/drupal-update.lock"
flock 9

# Recover an install left aside by a run that died without running its
# EXIT trap (e.g. SIGKILL): restore .drupal.old before anything below
# can delete it, so the preserved operator state survives.
if [[ ! -d "${app_dir}" && -d "${parent}/.drupal.old" ]]; then
  mv "${parent}/.drupal.old" "${app_dir}"
fi

# Preserve operator state across the swap, read from the live tree:
# settings.php holds the DB credentials, hash salt and config sync
# directory; files/ holds uploads; the sync directory holds exported
# configuration. Release tarballs ship only default.settings.php.
if [[ -f "${app_dir}/sites/default/settings.php" ]]; then
  cp -a "${app_dir}/sites/default/settings.php" "${stage}/sites/default/settings.php"
fi
if [[ -d "${app_dir}/sites/default/files" ]]; then
  mkdir -p "${stage}/sites/default/files"
  cp -a "${app_dir}/sites/default/files/." "${stage}/sites/default/files/"
fi
# Preserve the config sync directory named in the live settings.php.
sync_dir=""
if [[ -f "${app_dir}/sites/default/settings.php" ]]; then
  sync_dir="$(grep -E "[\$]settings\['config_sync_directory'\]" "${app_dir}/sites/default/settings.php" 2>/dev/null | head -n 1 | sed -E "s/.*'([^']+)'.*/\1/" || true)"
fi
if [[ -n "${sync_dir}" && -d "${app_dir}/${sync_dir}" ]]; then
  mkdir -p "${stage}/${sync_dir}"
  cp -a "${app_dir}/${sync_dir}/." "${stage}/${sync_dir}/"
fi

rm -rf "${parent}/.drupal.new"
mkdir -p "${parent}/.drupal.new"
cp -a "${stage}/." "${parent}/.drupal.new/"
chown -R www-data:www-data "${parent}/.drupal.new"

service_stopped=0
swap_completed=0
cleanup_update() {
  if [[ "${swap_completed}" -ne 1 && -d "${parent}/.drupal.old" &&
    ! -d "${app_dir}" ]]; then
    mv "${parent}/.drupal.old" "${app_dir}" 2>/dev/null || true
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start nginx 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_update EXIT

if systemctl is-active --quiet nginx 2>/dev/null; then
  service_stopped=1
  systemctl stop nginx
fi
rm -rf "${parent}/.drupal.old"
if [[ -d "${app_dir}" ]]; then
  mv "${app_dir}" "${parent}/.drupal.old"
fi
mv "${parent}/.drupal.new" "${app_dir}"
swap_completed=1
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start nginx
  service_stopped=0
fi
rm -rf "${parent}/.drupal.old"

# Database updates + cache rebuild follow the code swap. Only
# meaningful when an installed site was preserved (an update, not a
# first install); failure leaves the version file unwritten so a rerun
# retries instead of reporting the release as current.
if [[ -f "${app_dir}/sites/default/settings.php" && -x "${app_dir}/vendor/bin/drush" ]]; then
  runuser -u www-data -- "${app_dir}/vendor/bin/drush" -r "${app_dir}" updb -y || {
    echo "ERROR: drush updb failed; rerun drupal-update to retry" >&2
    exit 1
  }
  runuser -u www-data -- "${app_dir}/vendor/bin/drush" -r "${app_dir}" cache:rebuild || true
fi

# Record the deployed release so an identical rerun is a no-op. Written
# only after the swap (and updb, when applicable) succeeded, so a
# failed run retries on the next invocation; this also covers fresh
# installs, which run this same updater.
printf '%s\n' "${DRUPAL_VERSION}" >"${HOME}/.drupal"
echo "Installed Drupal ${DRUPAL_VERSION}"
EOF
chmod +x /usr/local/bin/drupal-update
msg_ok "Created Drupal Updater"

msg_info "Installing Drupal ${DRUPAL_VERSION}"
$STD drupal-update "${DRUPAL_VERSION}"
msg_ok "Installed Drupal ${DRUPAL_VERSION}"

msg_info "Installing Drush ${DRUSH_VERSION}"
# Drush is not bundled in the release tarball; upstream requires it as
# a Composer dependency of the site (drush.org install docs). Pin the
# exact version verified against Drupal 11.5.0 so a future Drush major
# cannot silently change the unattended install behaviour.
export COMPOSER_HOME="/root/.cache/composer"
$STD runuser -u www-data -- composer -d "${APP_DIR}" require "drush/drush:${DRUSH_VERSION}" --no-interaction --with-all-dependencies
if [[ ! -x "${APP_DIR}/vendor/bin/drush" ]]; then
  msg_error "Drush install did not produce ${APP_DIR}/vendor/bin/drush; check the Composer output above. Failing closed instead of skipping the unattended site install."
  exit 1
fi
msg_ok "Installed Drush ${DRUSH_VERSION}"

# Unattended site install. The admin password is generated here, never
# committed, and recorded only in /root/drupal-credentials (mode 600,
# created before any content is written, like MariaDB's ~/drupal.creds
# from setup_mariadb_db). Re-running the installer against an already
# installed site fails closed via drush instead of resetting the admin.
msg_info "Installing Drupal Site (unattended)"
drupal_site_name="${var_drupal_site_name:-Drupal}"
drupal_site_email="${var_drupal_site_email:-admin@example.com}"
drupal_admin_email="${var_drupal_admin_email:-admin@example.com}"
[[ "${drupal_site_name}" =~ ^[A-Za-z0-9._-]+$ ]] || {
  msg_error "Invalid var_drupal_site_name (allowed: letters, digits, dot, underscore and hyphen)"
  exit 1
}
# Drupal's mail validator requires a dotted domain (admin@localhost
# is rejected at install time), so require a dot after the @ here too
# and fail before any credential file is written.
[[ "${drupal_site_email}" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || {
  msg_error "Invalid var_drupal_site_email (expected an email with a dotted domain, e.g. admin@example.com)"
  exit 1
}
[[ "${drupal_admin_email}" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || {
  msg_error "Invalid var_drupal_admin_email (expected an email with a dotted domain, e.g. admin@example.com)"
  exit 1
}
DRUPAL_ADMIN_PASS="$(openssl rand -hex 24)"
umask 077
cat >"/root/drupal-credentials" <<CREDS
admin_username=admin
admin_password=${DRUPAL_ADMIN_PASS}
admin_email=${drupal_admin_email}
site_url=http://${LOCAL_IP}/
db_name=${MARIADB_DB_NAME}
db_user=${MARIADB_DB_USER}
CREDS
umask 022
chmod 600 "/root/drupal-credentials"

# The db-url password travels only in this process argument (visible
# in /proc during the install); it is the same credential already
# recorded in ~/drupal.creds (mode 600). Use 127.0.0.1 + the
# localhost-account password from setup_mariadb_db (socket-created
# 'drupal'@'localhost'); Drupal connects over TCP to 127.0.0.1, and
# MariaDB treats '127.0.0.1' as a distinct host from 'localhost', so
# create the TCP account explicitly (loopback-only bind by default).
$STD mariadb -u root -e "CREATE USER IF NOT EXISTS '${MARIADB_DB_USER}'@'127.0.0.1' IDENTIFIED BY '${MARIADB_DB_PASS}';"
$STD mariadb -u root -e "ALTER USER '${MARIADB_DB_USER}'@'127.0.0.1' IDENTIFIED BY '${MARIADB_DB_PASS}';"
$STD mariadb -u root -e "GRANT ALL ON \`${MARIADB_DB_NAME}\`.* TO '${MARIADB_DB_USER}'@'127.0.0.1';"
$STD mariadb -u root -e "FLUSH PRIVILEGES;"

$STD runuser -u www-data -- "${APP_DIR}/vendor/bin/drush" -r "${APP_DIR}" site:install standard \
  --db-url="mysql://${MARIADB_DB_USER}:${MARIADB_DB_PASS}@127.0.0.1/${MARIADB_DB_NAME}" \
  --account-name="admin" \
  --account-pass="${DRUPAL_ADMIN_PASS}" \
  --account-mail="${drupal_admin_email}" \
  --site-name="${drupal_site_name}" \
  --site-mail="${drupal_site_email}" \
  -y
if [[ ! -f "${APP_DIR}/sites/default/settings.php" ]]; then
  msg_error "Drush site:install did not create ${APP_DIR}/sites/default/settings.php; see drush output above. Admin password was NOT written anywhere new — check /root/drupal-credentials."
  exit 1
fi
chmod 0640 "${APP_DIR}/sites/default/settings.php"
mkdir -p "${APP_DIR}/sites/default/files"
chown -R www-data:www-data "${APP_DIR}/sites/default/files" "${APP_DIR}/sites/default/settings.php"
msg_ok "Installed Drupal Site"

msg_info "Configuring Nginx"
# Front-controller routing on the legacy-project docroot (the tarball
# root IS the web root: index.php at its top level). Dotfiles and
# sensitive extensions are denied like upstream's .htaccess does for
# Apache; PHP is handed to FPM with the realpath script filename.
# TLS termination and the public hostname are left to the operator's
# reverse proxy.
PHP_FPM_SOCK="$(get_php_fpm_socket)"
cat <<'EOF' >/etc/nginx/sites-available/drupal
server {
    listen 80;
    listen [::]:80;
    server_name _;

    root /opt/drupal;
    index index.php;
    charset utf-8;

    client_max_body_size 64m;

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~* \.php$ {
        try_files $uri =404;
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass unix:__PHP_FPM_SOCK__;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_buffers 16 16k;
        fastcgi_buffer_size 32k;
    }

    # Deny access to sensitive files (mirrors the tarball's .htaccess
    # FilesMatch deny list for the Apache stack).
    location ~* \.(engine|inc|install|make|module|profile|po|sh|sql|theme|twig|tpl|xtmpl|yml)(~|\.sw[op]|\.bak|\.orig|\.save)?$ {
        deny all;
    }
    location ~* ^/sites/.*/files/.*\.(php|phar|phtml|php\d+)$ {
        deny all;
    }
    location ~ /\. {
        deny all;
    }
}
EOF
sed -i "s|__PHP_FPM_SOCK__|${PHP_FPM_SOCK}|" /etc/nginx/sites-available/drupal
nginx_enable_site drupal
msg_ok "Configured Nginx"

msg_info "Waiting for Drupal"
attempts=0
until curl -s -o /dev/null http://127.0.0.1/; do
  attempts=$((attempts + 1))
  if [[ "${attempts}" -ge 30 ]]; then
    msg_error "Drupal did not become ready; see: journalctl -u nginx -u php8.4-fpm -n 50"
    exit 1
  fi
  sleep 2
done
msg_ok "Drupal is serving"

motd_ssh
customize
cleanup_lxc
