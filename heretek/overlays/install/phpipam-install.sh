#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/phpipam/phpipam

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release tarball from the phpipam/phpipam GitHub
# release v1.9.4 (published 2026-12-13). Upstream publishes
# phpipam-v<ver>-1.{tgz,zip} plus a SHA256.txt sidecar; the tgz
# SHA-256 below is that sidecar's value for this release
# (re-verified 2026-12-15 by downloading both assets and hashing
# the tarball locally).
#
# The PHP version matters: phpIPAM 1.9.x supports PHP 8.2-8.5
# (upstream README and functions/checks/check_php_build.php),
# and Debian 13 ships PHP 8.4. This is exactly the mismatch that
# got the old community-scripts phpIPAM script removed in
# Jan 2026 (1.7.x capped at PHP 8.3 while images shipped 8.4),
# so PHP is pinned to 8.4 explicitly below instead of inheriting
# whatever the base image defaults to.
PHPIPAM_VERSION="1.9.4"
PHPIPAM_TARBALL="phpipam-v${PHPIPAM_VERSION}-1.tgz"
PHPIPAM_SHA256="c4ce35eaf788712fd625b481faaf1742442d327968ad12f64afd5adbe060a5fb"
PHPIPAM_URL="https://github.com/phpipam/phpipam/releases/download/v${PHPIPAM_VERSION}/${PHPIPAM_TARBALL}"
PHPIPAM_DIR="/opt/phpipam"
export PHP_VERSION="8.4"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  unzip
msg_ok "Installed Dependencies"

# setup_php's base module set (cli, common, curl, dom, gd, gmp,
# mbstring, xml, zip, ...) plus its extended set (mysql, which
# provides pdo_mysql) covers every extension that
# check_php_build.php requires; session, sockets, filter,
# openssl, gettext, iconv and ctype are php-common built-ins.
# PEAR is the one requirement outside setup_php's module list:
# phpIPAM's build check fails every page without the PEAR class,
# so install Debian's php-pear if the phpbuild did not ship it.
PHP_FPM="YES" setup_php
if [[ ! -f /usr/share/php/PEAR.php ]]; then
  msg_info "Installing PEAR support"
  $STD apt-get install -y php-pear
  msg_ok "Installed PEAR support"
fi
setup_mariadb
MARIADB_DB_NAME="phpipam" MARIADB_DB_USER="phpipam" \
  MARIADB_DB_PASS="$(random_password 24)" \
  MARIADB_DB_CREDS_FILE="/root/phpipam_db.creds" setup_mariadb_db

msg_info "Downloading phpIPAM ${PHPIPAM_VERSION}"
PHPIPAM_TMP="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  -o "${PHPIPAM_TMP}/${PHPIPAM_TARBALL}" "${PHPIPAM_URL}"
echo "${PHPIPAM_SHA256}  ${PHPIPAM_TMP}/${PHPIPAM_TARBALL}" | sha256sum -c --quiet - || {
  rm -rf "${PHPIPAM_TMP}"
  msg_error "The phpIPAM tarball does not match its pinned SHA-256"
  exit 1
}
msg_ok "Downloaded phpIPAM ${PHPIPAM_VERSION} (checksum verified)"

msg_info "Installing phpIPAM ${PHPIPAM_VERSION}"
mkdir -p "${PHPIPAM_DIR}"
tar --no-same-owner -xzf "${PHPIPAM_TMP}/${PHPIPAM_TARBALL}" -C "${PHPIPAM_DIR}" --strip-components=1
rm -rf "${PHPIPAM_TMP}"
if [[ ! -f "${PHPIPAM_DIR}/config.dist.php" || ! -f "${PHPIPAM_DIR}/db/SCHEMA.sql" ]]; then
  msg_error "Extracted phpIPAM tree is missing config.dist.php/db/SCHEMA.sql; the tarball layout changed?"
  exit 1
fi
msg_ok "Installed phpIPAM ${PHPIPAM_VERSION}"

# phpIPAM 1.9 moved all web code under public/ and switched to
# Composer packages at the project root (vendor/ is not shipped
# in the tarball). Install them now (upstream UPDATE.md:
# `composer install --no-dev --no-scripts`) and refuse to
# continue without the autoloader: check_php_build.php hard-fails
# every page when Composer packages are missing.
msg_info "Installing phpIPAM Composer Dependencies"
if ! (cd "${PHPIPAM_DIR}" && COMPOSER_ALLOW_SUPERUSER=1 php composer.phar install --no-dev --no-scripts --no-interaction --prefer-dist); then
  msg_error "Composer install failed for phpIPAM; refusing to continue"
  exit 1
fi
if [[ ! -f "${PHPIPAM_DIR}/vendor/autoload.php" ]]; then
  msg_error "phpIPAM install is missing vendor/autoload.php after Composer; refusing to continue"
  exit 1
fi
msg_ok "Installed phpIPAM Composer Dependencies"

msg_info "Configuring phpIPAM"
cp "${PHPIPAM_DIR}/config.dist.php" "${PHPIPAM_DIR}/config.php"
# Replace only the database password line with the generated
# credential. Matching on the key (not the shipped default
# value) keeps upstream's sample password out of this script.
if ! grep -q "^\$db\['pass'\]" "${PHPIPAM_DIR}/config.php"; then
  msg_error "config.dist.php has no \$db['pass'] line; refusing to guess"
  exit 1
fi
PHPIPAM_DB_PASS_ESCAPED="${MARIADB_DB_PASS//\\/\\\\}"
PHPIPAM_DB_PASS_ESCAPED="${PHPIPAM_DB_PASS_ESCAPED//&/\\&}"
PHPIPAM_DB_PASS_ESCAPED="${PHPIPAM_DB_PASS_ESCAPED//|/\\|}"
sed -i "s|^\$db\['pass'\] = .*|\$db['pass'] = '${PHPIPAM_DB_PASS_ESCAPED}';|" "${PHPIPAM_DIR}/config.php"
# Lock the web installer: SCHEMA.sql is imported directly below,
# so /app/install must never be reachable again (the nginx 404s
# further down enforce the same from the web layer).
if ! grep -q "^\$disable_installer" "${PHPIPAM_DIR}/config.php"; then
  msg_error "config.dist.php has no \$disable_installer line; refusing to continue"
  exit 1
fi
sed -i "s|^\$disable_installer = .*|\$disable_installer = true;|" "${PHPIPAM_DIR}/config.php"
php -l "${PHPIPAM_DIR}/config.php" >/dev/null || {
  msg_error "Generated config.php fails php -l; refusing to continue"
  exit 1
}
chown -R www-data:www-data "${PHPIPAM_DIR}"
chown root:www-data "${PHPIPAM_DIR}/config.php"
chmod 0640 "${PHPIPAM_DIR}/config.php"
msg_ok "Configured phpIPAM"

msg_info "Importing phpIPAM Database Schema"
mariadb -u root phpipam <"${PHPIPAM_DIR}/db/SCHEMA.sql"
msg_ok "Imported phpIPAM Database Schema"

# SCHEMA.sql seeds Admin/ipamadmin (the well-known upstream
# default). Replace it with a per-install generated password via
# upstream's own crypt_user_pass(), before nginx serves the UI,
# so the known default never works. The password never touches
# a command line: it passes through a mode-0600 temp file that
# is removed as soon as it has been consumed.
msg_info "Setting phpIPAM Admin Password"
PHPIPAM_ADMIN_PASSWORD="$(random_password 20)"
if [[ -z "${PHPIPAM_ADMIN_PASSWORD}" ]]; then
  msg_error "Failed to generate the phpIPAM Admin password"
  exit 1
fi
phpipam_secret_dir="$(mktemp -d)"
chmod 0700 "${phpipam_secret_dir}"
printf '%s' "${PHPIPAM_ADMIN_PASSWORD}" >"${phpipam_secret_dir}/adminpass"
chmod 0600 "${phpipam_secret_dir}/adminpass"
cat >"${phpipam_secret_dir}/reset-admin.php" <<'PHP'
<?php
require_once '/opt/phpipam/functions/functions.php';
disable_php_errors();
$Database = new Database_PDO;
$User = new User($Database, true);
$password = trim((string) file_get_contents($argv[1]));
if (strlen($password) < 8) {
    fwrite(STDERR, "Admin password missing or too short\n");
    exit(1);
}
$Database->updateObject('users', ['password' => $User->crypt_user_pass($password), 'passChange' => 'Yes', 'id' => 1], 'id');
echo "OK\n";
PHP
if ! php "${phpipam_secret_dir}/reset-admin.php" "${phpipam_secret_dir}/adminpass"; then
  rm -rf "${phpipam_secret_dir}"
  msg_error "Failed to set the phpIPAM Admin password"
  exit 1
fi
rm -rf "${phpipam_secret_dir}"
msg_ok "Set phpIPAM Admin Password"

# Version marker lives outside the app tree so updates (which
# swap /opt/phpipam wholesale) can read the installed version
# before and after the swap.
mkdir -p /etc/phpipam
printf '%s\n' "${PHPIPAM_VERSION}" >/etc/phpipam/version
chmod 0644 /etc/phpipam/version

msg_info "Configuring Nginx"
PHP_SOCK="$(get_php_fpm_socket)"
cat <<EOF >/etc/nginx/sites-available/phpipam
server {
    listen 80 default_server;
    server_name _;
    root ${PHPIPAM_DIR}/public;
    index index.php;
    client_max_body_size 128M;

    # The web installer/upgrade screens stay unreachable: the
    # schema is imported by this installer and upgraded via CLI
    # (functions/upgrade_queries.php), never through the browser.
    location ~ ^/(install|upgrade)/ {
        return 404;
    }
    # Upstream ships "Deny from all" .htaccess files in the two
    # upload staging directories; mirror that here.
    location ~ ^/app/(admin/import-export/upload|subnets/import-subnet/upload)/ {
        return 404;
    }
    location ~ /\.(?!well-known).* {
        return 404;
    }

    # phpIPAM routes on REQUEST_URI path segments (its Rewrite
    # class), so unknown paths fall back to the front controller
    # with the original URI preserved; /api/... is detected
    # there (first segment "api") and dispatched to the API.
    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        try_files \$uri =404;
        fastcgi_pass unix:${PHP_SOCK};
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param PATH_INFO \$fastcgi_path_info;
        include fastcgi_params;
    }
}
EOF
nginx_enable_site phpipam
$STD systemctl restart nginx
$STD systemctl enable "php${PHP_VERSION}-fpm" nginx
msg_ok "Configured Nginx"

msg_info "Creating phpIPAM Updater"
cat <<'EOF' >/usr/local/bin/phpipam-update
#!/usr/bin/env bash
# phpipam-update [x.y.z | latest]
# Downloads the newest phpIPAM 1.9.x release tarball from GitHub
# (or the explicit x.y.z given), verifies its SHA-256 against
# upstream's published SHA256.txt sidecar (the pinned value for
# the install-time release), snapshots the database +
# config.php, swaps /opt/phpipam, composer-installs, applies
# upstream's upgrade_queries SQL for the old version,
# health-checks the login page on loopback, and rolls tree +
# database back if the new release never becomes healthy.
# Only 1.9.x installs created by this installer are handled;
# anything else is refused so legacy/manual layouts are upgraded
# by hand per upstream UPDATE.md.
set -u

PHPIPAM_DIR="/opt/phpipam"
MARKER="/etc/phpipam/version"
PINNED_VERSION="1.9.4"
PINNED_SHA256="c4ce35eaf788712fd625b481faaf1742442d327968ad12f64afd5adbe060a5fb"
LOCK_FILE="/var/lock/phpipam-update.lock"

log() { printf '%s\n' "$*"; }
die() { printf 'phpipam-update: %s\n' "$*" >&2; exit 1; }

[[ -f "${PHPIPAM_DIR}/config.php" ]] || die "no phpIPAM installation found at ${PHPIPAM_DIR}"
[[ -f "${MARKER}" ]] || die "no version marker at ${MARKER}; refusing to guess the installed version"

current="$(cat "${MARKER}")"
[[ "${current}" =~ ^1\.9\.[0-9]+$ ]] || die "installed version '${current}' is not a 1.9.x release from this installer; upgrade manually per upstream UPDATE.md"

target="${1:-latest}"
if [[ "${target}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    'https://api.github.com/repos/phpipam/phpipam/releases/latest' | jq -r '.tag_name // empty')"
  [[ "${tag}" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || die "could not resolve the latest phpIPAM release tag from GitHub"
  target="${BASH_REMATCH[1]}"
fi
[[ "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid version '${target}' (want x.y.z or latest)"
[[ "${target}" =~ ^1\.9\.[0-9]+$ ]] || die "this updater only handles 1.9.x releases (got ${target}); upgrade manually per upstream UPDATE.md"

if [[ "${current}" == "${target}" ]]; then
  log "phpIPAM ${target} already installed; nothing to do"
  exit 0
fi
# Refuse downgrades via `latest`. An explicit x.y.z argument is
# an operator decision and is allowed.
if [[ "${1:-latest}" == "latest" ]]; then
  newer="$(printf '%s\n%s\n' "${current}" "${target}" | sort -V | tail -n1)"
  if [[ "${newer}" == "${current}" ]]; then
    die "refusing to downgrade from ${current} to ${target}"
  fi
fi

exec 9>"${LOCK_FILE}"
flock -n 9 || die "another phpipam-update is running"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

tarball="phpipam-v${target}-1.tgz"
url="https://github.com/phpipam/phpipam/releases/download/v${target}/${tarball}"

log "Downloading phpIPAM ${target}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  -o "${tmp}/${tarball}" "${url}" || die "download failed for ${url}"

if [[ "${target}" == "${PINNED_VERSION}" ]]; then
  expected_sha="${PINNED_SHA256}"
else
  expected_sha="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://github.com/phpipam/phpipam/releases/download/v${target}/SHA256.txt" | awk -v f="${tarball}" '$2 == f {print $1}' | head -n 1)"
fi
[[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]] || die "could not read a valid SHA-256 for ${tarball}"
echo "${expected_sha}  ${tmp}/${tarball}" | sha256sum -c --quiet - || die "tarball checksum mismatch for phpIPAM ${target}"
log "Verified phpIPAM ${target} SHA-256"

log "Extracting phpIPAM ${target}"
mkdir -p "${tmp}/tree"
tar --no-same-owner -xzf "${tmp}/${tarball}" -C "${tmp}/tree" --strip-components=1 || die "could not extract tarball"
[[ -f "${tmp}/tree/config.dist.php" && -f "${tmp}/tree/db/SCHEMA.sql" ]] || die "unexpected tarball layout"

log "Installing Composer dependencies for ${target}"
if ! (cd "${tmp}/tree" && COMPOSER_ALLOW_SUPERUSER=1 php composer.phar install --no-dev --no-scripts --no-interaction --prefer-dist); then
  die "composer install failed for ${target}; leaving ${current} unchanged"
fi
[[ -f "${tmp}/tree/vendor/autoload.php" ]] || die "new release is missing vendor/autoload.php; leaving ${current} unchanged"

# The PHP-FPM unit name follows the active PHP version.
php_short="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)"
[[ "${php_short}" =~ ^[0-9]+\.[0-9]+$ ]] || die "could not determine the active PHP version"
fpm_unit="php${php_short}-fpm"

snapshot="${tmp}/snapshot"
mkdir -p "${snapshot}"
cp "${PHPIPAM_DIR}/config.php" "${snapshot}/config.php" || die "could not snapshot config.php"

log "Stopping services"
systemctl stop nginx "${fpm_unit}" 2>/dev/null || true

dbpass="$(sed -n "s/.*\$db\['pass'\] = '\([^']*\)'.*/\1/p" "${PHPIPAM_DIR}/config.php" | head -n1)"
[[ -n "${dbpass}" ]] || die "could not read database password from config.php"
if ! mariadb -u phpipam -p"${dbpass}" -e "SELECT 1" phpipam >/dev/null 2>&1; then
  systemctl start nginx "${fpm_unit}" 2>/dev/null || true
  die "could not authenticate to the phpipam database as phpipam"
fi
if ! mariadb-dump -u phpipam -p"${dbpass}" phpipam >"${snapshot}/phpipam.sql"; then
  systemctl start nginx "${fpm_unit}" 2>/dev/null || true
  die "database snapshot failed"
fi

# Upgrades are selected by the decimal "<version>.<dbversion>"
# pair stored in settings (1.94.48 for a 1.9.4 install), which
# is what upstream's web upgrader compares against. Passing
# the dotted visible version (1.9.4) to upgrade_queries.php
# instead string-matches wrong and re-emits already-applied
# ALTERs (verified against the 1.9.4 tree: arg 1.9.4 re-emits
# the 1.9.46-1.9.48 migrations), so read the pair from the DB.
db_pair="$(mariadb -u phpipam -p"${dbpass}" -N -e "SELECT CONCAT(version, '.', dbversion) FROM settings WHERE id = 1;" phpipam 2>/dev/null || true)"
if [[ ! "${db_pair}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  systemctl start nginx "${fpm_unit}" 2>/dev/null || true
  die "could not read the installed version/dbversion pair from the settings table"
fi

# Recovery helper, usable once the swap below has begun: puts
# the previous tree back, restores the database snapshot, resets
# the version marker, and restarts. config.php inside the
# restored tree is the snapshotted one, so credentials match
# the restored database either way.
rollback() {
  log "Rolling back to phpIPAM ${current}"
  systemctl stop nginx "${fpm_unit}" 2>/dev/null || true
  if [[ -d "${PHPIPAM_DIR}.prev" ]]; then
    rm -rf "${PHPIPAM_DIR}"
    mv "${PHPIPAM_DIR}.prev" "${PHPIPAM_DIR}"
  else
    log "WARNING: previous tree ${PHPIPAM_DIR}.prev is missing; manual recovery required"
  fi
  if [[ -f "${snapshot}/phpipam.sql" ]]; then
    mariadb -u phpipam -p"${dbpass}" phpipam <"${snapshot}/phpipam.sql" || log "WARNING: database restore failed"
  fi
  printf '%s\n' "${current}" >"${MARKER}"
  systemctl start nginx "${fpm_unit}" 2>/dev/null || true
  die "update rolled back to ${current}"
}

log "Installing phpIPAM ${target}"
cp "${snapshot}/config.php" "${tmp}/tree/config.php"
chown -R www-data:www-data "${tmp}/tree"
chown root:www-data "${tmp}/tree/config.php"
chmod 0640 "${tmp}/tree/config.php"
mv "${PHPIPAM_DIR}" "${PHPIPAM_DIR}.prev" || die "could not move current tree aside"
mv "${tmp}/tree" "${PHPIPAM_DIR}" || rollback

log "Upgrading phpIPAM database ${current} -> ${target}"
if ! php "${PHPIPAM_DIR}/functions/upgrade_queries.php" "${db_pair}" >"${tmp}/upgrade.sql" 2>/dev/null; then
  rollback
fi
if [[ -s "${tmp}/upgrade.sql" ]]; then
  mariadb -u phpipam -p"${dbpass}" phpipam <"${tmp}/upgrade.sql" || rollback
fi

log "Starting services"
systemctl start nginx "${fpm_unit}" 2>/dev/null || true

log "Health-checking http://127.0.0.1/"
ready=0
for _ in $(seq 1 30); do
  if curl -fsSL --connect-timeout 2 --max-time 5 http://127.0.0.1/ 2>/dev/null | grep -qi "phpipam"; then
    ready=1
    break
  fi
  sleep 2
done
if [[ "${ready}" != "1" ]]; then
  rollback
fi

# Advance the version marker only now, after the verified
# start: a rolled-back update must never leave the marker
# claiming the new version is installed.
printf '%s\n' "${target}" >"${MARKER}"
rm -rf "${PHPIPAM_DIR}.prev"
log "Updated phpIPAM to ${target}"
EOF
chmod +x /usr/local/bin/phpipam-update
msg_ok "Created phpIPAM Updater"

msg_info "Saving Credentials"
LOCAL_IP="${LOCAL_IP:-$(hostname -I | awk '{print $1}')}"
install -m 600 /dev/null /root/phpipam.creds
cat <<EOF >/root/phpipam.creds
phpIPAM Credentials
URL: http://${LOCAL_IP}/
Username: Admin
Password: ${PHPIPAM_ADMIN_PASSWORD}
Database: phpipam (user phpipam; generated password in /root/phpipam_db.creds and in /opt/phpipam/config.php)
Change the Admin password and email immediately after your first login.
EOF
chmod 600 /root/phpipam.creds
unset PHPIPAM_ADMIN_PASSWORD MARIADB_DB_PASS
msg_ok "Saved Credentials"

# nginx_enable_site reloads nginx, but a first start can still
# race PHP-FPM socket creation. Wait (bounded by an overall
# deadline, each probe by its own timeouts) until the login
# page answers before claiming success.
msg_info "Waiting for phpIPAM HTTP server"
phpipam_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsSL --connect-timeout 2 --max-time 5 http://127.0.0.1/ 2>/dev/null | grep -qi "phpipam"; then
    phpipam_ready=1
    break
  fi
  sleep 3
done
if [[ "${phpipam_ready}" != "1" ]]; then
  msg_error "phpIPAM did not become ready on port 80 (check: journalctl -u nginx -u php${PHP_VERSION}-fpm -n 50)"
  exit 1
fi
msg_ok "phpIPAM is ready"

motd_ssh
customize
cleanup_lxc
