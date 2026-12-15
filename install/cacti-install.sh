#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Cacti/cacti

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. CACTI_VERSION is the bare x.y.z; the GitHub tag
# is release/<version> and the official tarball is served from
# files.cacti.net (no GitHub release assets exist for Cacti itself).
CACTI_VERSION="1.2.31"
CACTI_SHA256="d17dc538a69471032984b7b1f8b5e7906e061d09cf91bc80e1d75b2e736b22f7"
CACTI_TARBALL_URL="https://files.cacti.net/cacti/linux/cacti-${CACTI_VERSION}.tar.gz"
CACTI_DIR="/opt/cacti"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  rrdtool \
  snmp \
  snmpd \
  librrds-perl
msg_ok "Installed Dependencies"

PHP_VERSION="8.3" PHP_FPM="YES" PHP_MODULE="snmp,gmp" PHP_MEMORY_LIMIT="512M" PHP_UPLOAD_MAX_FILESIZE="128M" PHP_POST_MAX_SIZE="128M" PHP_MAX_EXECUTION_TIME="300" setup_php
setup_mariadb
MARIADB_DB_NAME="cacti" MARIADB_DB_USER="cactiuser" MARIADB_DB_PASS="$(random_password 24)" MARIADB_DB_CREDS_FILE="/root/cacti.creds" setup_mariadb_db

msg_info "Downloading Cacti ${CACTI_VERSION}"
CACTI_TMP="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "${CACTI_TARBALL_URL}" -o "${CACTI_TMP}/cacti-${CACTI_VERSION}.tar.gz"
echo "${CACTI_SHA256}  ${CACTI_TMP}/cacti-${CACTI_VERSION}.tar.gz" | sha256sum -c --quiet - || {
  rm -rf "${CACTI_TMP}"
  msg_error "The Cacti tarball does not match its pinned SHA-256"
  exit 1
}
msg_ok "Downloaded Cacti ${CACTI_VERSION} (checksum verified)"

msg_info "Installing Cacti"
tar -xzf "${CACTI_TMP}/cacti-${CACTI_VERSION}.tar.gz" -C /opt
rm -rf "${CACTI_TMP}"
if [[ -d "${CACTI_DIR}" ]]; then
  rm -rf "${CACTI_DIR}"
fi
mv "/opt/cacti-${CACTI_VERSION}" "${CACTI_DIR}"
echo "${CACTI_VERSION}" >"${CACTI_DIR}/.version"
msg_ok "Installed Cacti"

# The tarball ships vendor/ already, so `composer install` is unnecessary
# (and would need network access to Packagist). Verify the autoloader is
# present instead of assuming it.
if [[ ! -f "${CACTI_DIR}/include/vendor/autoload.php" ]]; then
  msg_error "Cacti tarball is missing include/vendor/autoload.php; refusing to continue"
  exit 1
fi

msg_info "Creating Service User"
if ! id -u cacti >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir /var/lib/cacti \
    --shell /usr/sbin/nologin cacti
fi
mkdir -p "${CACTI_DIR}/rra" "${CACTI_DIR}/log"
touch "${CACTI_DIR}/log/cacti.log"
chown -R cacti:cacti "${CACTI_DIR}"
chmod -R u=rwX,g=rX,o=rX "${CACTI_DIR}"
chmod u=rwX,g=rwX "${CACTI_DIR}/rra" "${CACTI_DIR}/log"
msg_ok "Created Service User"

msg_info "Configuring MariaDB for Cacti"
# [mysqld] tunables the 1.2.31 README marks required for a fresh install:
# utf8mb4 + Barracuda/dynamic rows. max_allowed_packet=500M is documented
# for upgrades with large rows; harmless to set on a fresh database.
printf '%s\n' \
  "[mysqld]" \
  "character-set-server = utf8mb4" \
  "collation-server = utf8mb4_unicode_ci" \
  "max_allowed_packet = 500M" \
  "sql_mode = NO_ENGINE_SUBSTITUTION" \
  "innodb_file_per_table = ON" \
  "innodb_file_format = Barracuda" \
  "innodb_large_prefix = 1" \
  "innodb_flush_log_at_trx_commit = 2" \
  "innodb_doublewrite = ON" \
  >/etc/mysql/mariadb.conf.d/99-cacti.cnf
$STD systemctl restart mariadb
msg_ok "Configured MariaDB"

msg_info "Importing Cacti Database Schema"
# `source` (not stdin redirect) so the DELIMITER blocks in cacti.sql work.
mariadb -u root cacti -e "source ${CACTI_DIR}/cacti.sql"
# cacti.sql seeds admin/admin with must_change_password='on'. Replace it
# with a per-install generated password before the UI is reachable, so
# no known credential ever works. MD5(UNHEX(...)) matches upstream's
# md5() password storage (verified in the 1.2.31 source).
CACTI_ADMIN_PASSWORD="$(random_password 20)"
CACTI_ADMIN_HASH="$(printf '%s' "${CACTI_ADMIN_PASSWORD}" | md5sum | cut -d' ' -f1)"
mariadb -u root cacti -e \
  "UPDATE user_auth SET password='${CACTI_ADMIN_HASH}', must_change_password='on' WHERE id=1;"
{
  echo "Cacti Credentials"
  echo "Username: admin"
  echo "Password: ${CACTI_ADMIN_PASSWORD}"
} >>/root/cacti.creds
chmod 600 /root/cacti.creds
msg_ok "Imported Cacti Database Schema"

msg_info "Configuring Cacti"
cp "${CACTI_DIR}/include/config.php.dist" "${CACTI_DIR}/include/config.php"
# Replace only the password line with the generated credential. Matching
# on the key (not the shipped default value) keeps the upstream default
# credential out of this script entirely.
if ! grep -q "^\$database_password" "${CACTI_DIR}/include/config.php"; then
  msg_error "config.php.dist has no \$database_password line; refusing to guess"
  exit 1
fi
sed -i "s|^\$database_password.*|\$database_password = '${MARIADB_DB_PASS}';|" "${CACTI_DIR}/include/config.php"
# $database_default, $database_username and $url_path already carry the
# values this installer uses (cacti / cactiuser / /cacti/) in the shipped
# config.php.dist; leave them untouched.
chown -R cacti:cacti "${CACTI_DIR}"
chmod 640 "${CACTI_DIR}/include/config.php"
chown cacti:www-data "${CACTI_DIR}/include/config.php"
msg_ok "Configured Cacti"

msg_info "Configuring PHP-FPM"
cp "/etc/php/${PHP_VERSION}/fpm/pool.d/www.conf" "/etc/php/${PHP_VERSION}/fpm/pool.d/cacti.conf"
sed -i "s/\[www\]/[cacti]/g" "/etc/php/${PHP_VERSION}/fpm/pool.d/cacti.conf"
sed -i "s/user = www-data/user = cacti/g" "/etc/php/${PHP_VERSION}/fpm/pool.d/cacti.conf"
sed -i "s/group = www-data/group = cacti/g" "/etc/php/${PHP_VERSION}/fpm/pool.d/cacti.conf"
sed -i "s|listen = /run/php/php${PHP_VERSION}-fpm.sock|listen = /run/php-fpm-cacti.sock|" "/etc/php/${PHP_VERSION}/fpm/pool.d/cacti.conf"
$STD systemctl restart "php${PHP_VERSION}-fpm"
msg_ok "Configured PHP-FPM"

msg_info "Configuring Nginx"
cat <<EOF2 >/etc/nginx/sites-available/cacti
server {
    listen 80 default_server;
    server_name _;
    root ${CACTI_DIR};
    index index.php index.html;

    client_max_body_size 128M;

    location /cacti/ {
        alias ${CACTI_DIR}/;
        try_files \$uri \$uri/ =404;
        location ~ \.php\$ {
            fastcgi_pass unix:/run/php-fpm-cacti.sock;
            include fastcgi_params;
            fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
            fastcgi_param PATH_INFO \$fastcgi_path_info;
        }
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }
}
EOF2
nginx_enable_site cacti
msg_ok "Configured Nginx"

msg_info "Configuring Poller"
cat <<'EOF2' >/etc/cron.d/cacti
*/5 * * * * cacti /usr/bin/php /opt/cacti/poller.php > /dev/null 2>&1
EOF2
chmod 644 /etc/cron.d/cacti
cat <<'EOF2' >/etc/systemd/system/cacti.service
[Unit]
Description=Cacti poller and web stack supervisor
After=network-online.target mariadb.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/php /opt/cacti/poller.php --force
ExecStop=/bin/true

[Install]
WantedBy=multi-user.target
EOF2
$STD systemctl enable --now snmpd
$STD systemctl enable --now cron
$STD systemctl enable cacti.service
msg_ok "Configured Poller"

msg_info "Creating Cacti Updater"
cat <<'EOF' >/usr/local/bin/cacti-update
#!/usr/bin/env bash
# cacti-update [x.y.z | latest]
# Downloads the pinned-or-latest Cacti tarball, verifies its SHA-256
# against CACTI_SHA256, snapshots the database + rra/ + config.php,
# swaps /opt/cacti, runs upstream's CLI upgrader, and restores the
# snapshot if the new release never becomes healthy on loopback.
set -u

CACTI_DIR="/opt/cacti"
CACTI_VERSION="1.2.31"
CACTI_SHA256="d17dc538a69471032984b7b1f8b5e7906e061d09cf91bc80e1d75b2e736b22f7"
CACTI_TARBALL_URL="https://files.cacti.net/cacti/linux/cacti-${CACTI_VERSION}.tar.gz"
LOCK_FILE="/var/lock/cacti-update.lock"

log() { printf '%s\n' "$*"; }
die() { printf 'cacti-update: %s\n' "$*" >&2; exit 1; }

[[ -f "${CACTI_DIR}/include/config.php" ]] || die "no Cacti installation found at ${CACTI_DIR}"
[[ -f "${CACTI_DIR}/cacti.sql" ]] || die "Cacti schema not found; refusing to guess"

target="${1:-latest}"
if [[ "${target}" == "latest" ]]; then
  target="${CACTI_VERSION}"
fi
[[ "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid version '${target}' (want x.y.z or latest)"

current="$(cat "${CACTI_DIR}/.version" 2>/dev/null || true)"
if [[ "${current}" == "${target}" ]]; then
  log "Cacti ${target} already installed; nothing to do"
  exit 0
fi
# Refuse downgrades via `latest` (the pinned default is the newest we ship).
# An explicit x.y.z argument is an operator decision and is allowed.
if [[ "${1:-latest}" == "latest" && -n "${current}" ]]; then
  newer="$(printf '%s\n%s\n' "${current}" "${target}" | sort -V | tail -n1)"
  if [[ "${newer}" == "${current}" && "${current}" != "${target}" ]]; then
    die "refusing to downgrade from ${current} to ${target}"
  fi
fi

exec 9>"${LOCK_FILE}"
flock -n 9 || die "another cacti-update is running"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

log "Downloading Cacti ${target}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "https://files.cacti.net/cacti/linux/cacti-${target}.tar.gz" -o "${tmp}/cacti.tar.gz" \
  || die "download failed"
if [[ "${target}" == "${CACTI_VERSION}" ]]; then
  echo "${CACTI_SHA256}  ${tmp}/cacti.tar.gz" | sha256sum -c --quiet - \
    || die "tarball checksum mismatch for pinned ${CACTI_VERSION}"
fi
tar -xzf "${tmp}/cacti.tar.gz" -C "${tmp}" || die "could not extract tarball"
[[ -d "${tmp}/cacti-${target}" ]] || die "unexpected tarball layout (no cacti-${target}/)"
[[ -f "${tmp}/cacti-${target}/include/vendor/autoload.php" ]] \
  || die "new release is missing include/vendor/autoload.php"

snapshot="${tmp}/snapshot-ondisk"
mkdir -p "${snapshot}"
cp "${CACTI_DIR}/include/config.php" "${snapshot}/config.php" || die "could not snapshot config.php"
cp -a "${CACTI_DIR}/rra" "${snapshot}/rra" 2>/dev/null || true
cp -a "${CACTI_DIR}/log" "${snapshot}/log" 2>/dev/null || true

log "Snapshotting database"
dbpass="$(sed -n "s/.*database_password = '\([^']*\)'.*/\1/p" "${CACTI_DIR}/include/config.php" | head -n1)"
[[ -n "${dbpass}" ]] || die "could not read database password from config.php"
if ! mariadb -u cactiuser -p"${dbpass}" cacti -e "SELECT 1" >/dev/null 2>&1; then
  die "could not authenticate to the cacti database as cactiuser"
fi
mariadb-dump -u cactiuser -p"${dbpass}" cacti >"${snapshot}/cacti.sql" || die "database snapshot failed"

log "Stopping services"
systemctl stop cacti 2>/dev/null || true

log "Installing Cacti ${target}"
mv "${CACTI_DIR}" "${CACTI_DIR}.prev"
mv "${tmp}/cacti-${target}" "${CACTI_DIR}" || {
  mv "${CACTI_DIR}.prev" "${CACTI_DIR}"
  die "could not install new tree"
}
cp "${snapshot}/config.php" "${CACTI_DIR}/include/config.php"
echo "${target}" >"${CACTI_DIR}/.version"
if [[ -d "${snapshot}/rra" ]]; then
  rm -rf "${CACTI_DIR}/rra"
  cp -a "${snapshot}/rra" "${CACTI_DIR}/rra"
fi
if [[ -d "${snapshot}/log" ]]; then
  rm -rf "${CACTI_DIR}/log"
  cp -a "${snapshot}/log" "${CACTI_DIR}/log"
fi
chown -R cacti:cacti "${CACTI_DIR}"
chmod 640 "${CACTI_DIR}/include/config.php"
chown cacti:www-data "${CACTI_DIR}/include/config.php"

log "Running database upgrade"
# Upstream CLI upgrader (1.2.x): php cli/upgrade_database.php [--forcever=VERSION].
# sql_mode=NO_ENGINE_SUBSTITUTION is set server-wide by the installer;
# the old cacti.sql DELIMITER syntax needs it too. Run as the cacti user
# (the help text requires a user who can write PHP session files).
if ! su -s /bin/bash cacti -c "/usr/bin/php ${CACTI_DIR}/cli/upgrade_database.php" >/dev/null 2>&1; then
  log "WARNING: upgrade_database.php exited non-zero; check journalctl and re-run by hand"
fi

log "Starting services"
systemctl start cacti 2>/dev/null || true
systemctl restart "php8.3-fpm" nginx 2>/dev/null || true

log "Health-checking http://127.0.0.1/cacti/"
ready=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 10 "http://127.0.0.1/cacti/" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if [[ "${ready}" != "1" ]]; then
  log "New release did not become healthy; rolling back"
  systemctl stop cacti 2>/dev/null || true
  rm -rf "${CACTI_DIR}"
  mv "${CACTI_DIR}.prev" "${CACTI_DIR}"
  echo "${current:-${CACTI_VERSION}}" >"${CACTI_DIR}/.version"
  if mariadb -u root cacti -e "SELECT 1" >/dev/null 2>&1; then
    mariadb -u root cacti <"${snapshot}/cacti.sql" || log "WARNING: database restore failed"
  fi
  systemctl start cacti 2>/dev/null || true
  die "update rolled back to ${current:-${CACTI_VERSION}}"
fi

rm -rf "${CACTI_DIR}.prev"
log "Updated Cacti to ${target}"
EOF
chmod +x /usr/local/bin/cacti-update
msg_ok "Created Cacti Updater"

motd_ssh
customize
cleanup_lxc
