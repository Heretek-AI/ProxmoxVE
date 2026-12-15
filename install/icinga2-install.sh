#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://icinga.com

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
  curl \
  wget \
  gnupg \
  openssl \
  gawk \
  mariadb-server \
  mariadb-client
msg_ok "Installed Dependencies"

msg_info "Adding Icinga Package Repository"
# Official Icinga apt repository, per https://icinga.com/docs/icinga-2/latest/doc/02-installation/01-Debian
# and https://icinga.com/docs/icinga-db/latest/doc/02-Installation/Debian/ :
# the icinga-archive-keyring package installs the signing keyring, and the
# deb822 source pins it via Signed-By, so apt verifies every package from
# packages.icinga.com against that key.
CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
VERSION_ID_VALUE="$(. /etc/os-release && echo "${VERSION_ID:-}")"
if [[ -z "${CODENAME}" || -z "${VERSION_ID_VALUE}" ]]; then
  msg_error "Could not determine the Debian codename/version from /etc/os-release; aborting"
  exit 1
fi
KEYRING_DEB="/tmp/icinga-archive-keyring_latest+debian${VERSION_ID_VALUE}.deb"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 120 \
  -o "${KEYRING_DEB}" "https://packages.icinga.com/icinga-archive-keyring_latest+debian${VERSION_ID_VALUE}.deb"
$STD apt-get install -y "${KEYRING_DEB}"
rm -f "${KEYRING_DEB}"
if [[ ! -s /usr/share/keyrings/icinga-archive-keyring.gpg ]]; then
  msg_error "Icinga archive keyring missing at /usr/share/keyrings/icinga-archive-keyring.gpg; aborting"
  exit 1
fi
cat >/etc/apt/sources.list.d/icinga.sources <<EOF
Types: deb deb-src
URIs: https://packages.icinga.com/debian/
Suites: icinga-${CODENAME}
Components: main
Signed-By: /usr/share/keyrings/icinga-archive-keyring.gpg
EOF
$STD apt-get update
msg_ok "Added Icinga Package Repository"

msg_info "Installing Icinga2"
# icinga2 + monitoring-plugins: the daemon and the external check plugins
# its example config needs. icingadb-redis: the IcingaDB Redis server
# (listens on 127.0.0.1:6380, preconfigured for the IcingaDB components).
# icingadb: daemon syncing Redis to MariaDB. icingaweb2 + icingacli +
# icingadb-web: the web UI (icingaweb2 Depends on apache2 | httpd and php,
# so apt pulls the web server and PHP in).
$STD apt-get install -y \
  icinga2 \
  monitoring-plugins \
  icingadb-redis \
  icingadb \
  icingaweb2 \
  icingacli \
  icingadb-web
msg_ok "Installed Icinga2"

msg_info "Generating Credentials"
# All secrets are generated at install time and stored only in
# /root/.icinga2-credentials (mode 600). Nothing secret is hardcoded.
CRED_FILE="/root/.icinga2-credentials"
DB_PASS_ICINGADB="$(openssl rand -hex 24)"
DB_PASS_ICINGAWEB="$(openssl rand -hex 24)"
API_PASS_ICINGAWEB="$(openssl rand -hex 24)"
WEB_ADMIN_USER="icingaadmin"
WEB_ADMIN_PASS="$(openssl rand -hex 16)"
for secret in "${DB_PASS_ICINGADB}" "${DB_PASS_ICINGAWEB}" "${API_PASS_ICINGAWEB}" "${WEB_ADMIN_PASS}"; do
  if [[ -z "${secret}" ]]; then
    msg_error "Failed to generate a credential; aborting"
    exit 1
  fi
done
umask 077
cat >"${CRED_FILE}" <<EOF
# Icinga2 LXC installer — generated credentials (mode 600, root only)
# MariaDB — Icinga DB daemon (database: icingadb)
ICINGADB_DB_USER=icingadb
ICINGADB_DB_PASSWORD=${DB_PASS_ICINGADB}
# MariaDB — Icinga Web (database: icingaweb2)
ICINGAWEB_DB_USER=icingaweb2
ICINGAWEB_DB_PASSWORD=${DB_PASS_ICINGAWEB}
# Icinga Web admin (created on first install run)
ICINGAWEB_ADMIN_USER=${WEB_ADMIN_USER}
ICINGAWEB_ADMIN_PASSWORD=${WEB_ADMIN_PASS}
# Icinga2 API user "icingadb-web" (Icinga DB Web command transport)
ICINGA2_API_USER=icingadb-web
ICINGA2_API_PASSWORD=${API_PASS_ICINGAWEB}
EOF
chmod 600 "${CRED_FILE}"
umask 022
msg_ok "Generated Credentials"

msg_info "Configuring MariaDB"
$STD systemctl enable --now mariadb
if ! systemctl is-active --quiet mariadb; then
  msg_error "MariaDB failed to start; check: journalctl -u mariadb"
  exit 1
fi
# Single SQL-string concat (no pipelines): the heredoc is fed directly, so
# passwords never appear in a process list. CREATE USER/GRANT are
# idempotent; the schema import below is skipped when icingadb already has
# its tables (re-runs).
mysql -u root <<EOF
CREATE DATABASE IF NOT EXISTS icingadb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS icingaweb2 CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'icingadb'@'localhost' IDENTIFIED BY '${DB_PASS_ICINGADB}';
ALTER USER 'icingadb'@'localhost' IDENTIFIED BY '${DB_PASS_ICINGADB}';
CREATE USER IF NOT EXISTS 'icingaweb2'@'localhost' IDENTIFIED BY '${DB_PASS_ICINGAWEB}';
ALTER USER 'icingaweb2'@'localhost' IDENTIFIED BY '${DB_PASS_ICINGAWEB}';
GRANT ALL ON icingadb.* TO 'icingadb'@'localhost';
GRANT ALL ON icingaweb2.* TO 'icingaweb2'@'localhost';
FLUSH PRIVILEGES;
EOF
TABLE_COUNT="$(mysql -u root -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'icingadb';")"
if [[ "${TABLE_COUNT}" == "0" ]]; then
  mysql -u root icingadb </usr/share/icingadb/schema/mysql/schema.sql
fi
TABLE_COUNT="$(mysql -u root -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'icingaweb2';")"
if [[ "${TABLE_COUNT}" == "0" ]]; then
  mysql -u root icingaweb2 </usr/share/icingaweb2/schema/mysql.schema.sql
fi
msg_ok "Configured MariaDB"

msg_info "Configuring IcingaDB"
# Replace the package's CHANGEME password with the generated one via the
# documented password_file option (config.example.yml: the password can be
# stored in a separate file). The service runs as User=icingadb, so the
# password file must be readable by that user — group-readable is avoided
# by keeping it in an icingadb-owned directory with mode 600 owned by the
# service user.
mkdir -p /etc/icingadb/secrets
printf '%s' "${DB_PASS_ICINGADB}" >/etc/icingadb/secrets/database-password
chown -R icingadb:icingadb /etc/icingadb/secrets
chmod 600 /etc/icingadb/secrets/database-password
sed -i '/^  password: CHANGEME$/d' /etc/icingadb/config.yml
if grep -q '^  password_file:' /etc/icingadb/config.yml; then
  sed -i 's|^  password_file:.*|  password_file: /etc/icingadb/secrets/database-password|' /etc/icingadb/config.yml
else
  sed -i '/^  user: icingadb$/a\  password_file: /etc/icingadb/secrets/database-password' /etc/icingadb/config.yml
fi
if ! grep -q '^  password_file: /etc/icingadb/secrets/database-password$' /etc/icingadb/config.yml || grep -q 'CHANGEME' /etc/icingadb/config.yml; then
  msg_error "Failed to wire the IcingaDB database password_file; check /etc/icingadb/config.yml"
  exit 1
fi
msg_ok "Configured IcingaDB"

msg_info "Configuring Icinga2 API and Features"
$STD icinga2 feature enable icingadb
$STD icinga2 api setup
# Uncomment the shipped enforce_filter_expression_permission line (docs
# recommend it; it becomes the default with v2.17).
sed -i 's|^\s*//\s*enforce_filter_expression_permission = true|  enforce_filter_expression_permission = true|' /etc/icinga2/features-enabled/api.conf
# The API password was just auto-generated by `icinga2 api setup` into
# conf.d/api-users.conf. It is a local single-node setup (per the Icinga2
# docs, manage API credentials in conf.d/api-users.conf on the master).
API_SETUP_PASS="$(awk '/password = "/{gsub(/"/,"",$3); print $3; exit}' /etc/icinga2/conf.d/api-users.conf)"
if [[ -z "${API_SETUP_PASS}" ]]; then
  msg_error "Could not read the generated Icinga2 API password from /etc/icinga2/conf.d/api-users.conf; aborting"
  exit 1
fi
cat >>/root/.icinga2-credentials <<EOF
# Icinga2 API user "root" (from: icinga2 api setup)
ICINGA2_API_ROOT_PASSWORD=${API_SETUP_PASS}
EOF
chmod 600 "${CRED_FILE}"
# Icinga DB Web command transport user, with the documented permission set
# (docs/icinga-db-web Configuration: actions/*, objects/query/*,
# objects/modify/*, status/query). If a future package ships an
# icingadb-web ApiUser, this appended object would duplicate it — remove
# any pre-existing definition first.
if grep -q '^object ApiUser "icingadb-web"' /etc/icinga2/conf.d/api-users.conf; then
  msg_error "An ApiUser \"icingadb-web\" already exists in /etc/icinga2/conf.d/api-users.conf; refusing to duplicate it"
  exit 1
fi
cat >>/etc/icinga2/conf.d/api-users.conf <<EOF

object ApiUser "icingadb-web" {
  password = "${API_PASS_ICINGAWEB}"
  permissions = [ "actions/*", "objects/modify/*", "objects/query/*", "status/query" ]
}
EOF
msg_ok "Configured Icinga2 API and Features"

msg_info "Configuring Icinga Web"
# Replicate the setup wizard's file writes (verified against the shipped
# wizard code in icingaweb2 2.14.1: AuthenticationStep, UserGroupStep,
# ResourceStep, GeneralConfigStep). Files land under /etc/icingaweb2 with
# mode 640 owned by www-data:icingaweb2 — the same ownership the package
# uses for its config directory.
WEB_CONF_DIR=/etc/icingaweb2
install -d -o www-data -g icingaweb2 -m 750 "${WEB_CONF_DIR}" "${WEB_CONF_DIR}/modules"
cat >"${WEB_CONF_DIR}/config.ini" <<'EOF'
[global]
config_resource = "icingaweb_db"
[logging]
log = "file"
level = "ERROR"
facility = "user"
application = "icingaweb2"
request_id = "0"
EOF
cat >"${WEB_CONF_DIR}/resources.ini" <<EOF
[icingaweb_db]
type = "db"
db = "mysql"
host = "localhost"
port = "3306"
dbname = "icingaweb2"
username = "icingaweb2"
password = "${DB_PASS_ICINGAWEB}"
charset = "utf8"

[icingadb]
type = "db"
db = "mysql"
host = "localhost"
port = "3306"
dbname = "icingadb"
username = "icingadb"
password = "${DB_PASS_ICINGADB}"
charset = "utf8"
EOF
cat >"${WEB_CONF_DIR}/authentication.ini" <<'EOF'
[icingaweb_db]
backend = "db"
resource = "icingaweb_db"
EOF
cat >"${WEB_CONF_DIR}/groups.ini" <<'EOF'
[icingaweb_db]
backend = "db"
resource = "icingaweb_db"
EOF
cat >"${WEB_CONF_DIR}/roles.ini" <<EOF
[Administrators]
users        = "${WEB_ADMIN_USER}"
groups       = "Administrators"
permissions  = "*"
EOF
for ini in config.ini resources.ini authentication.ini groups.ini roles.ini; do
  chown www-data:icingaweb2 "${WEB_CONF_DIR}/${ini}"
  chmod 640 "${WEB_CONF_DIR}/${ini}"
done
# Create the admin user in the icingaweb2 database. Icinga Web 2.14.1
# authenticates with PHP password_verify(), so the stored hash must come
# from password_hash() (a SHA-256 hex digest would never verify). The
# SQL identifiers are the physical schema names (icingaweb_user.name /
# active / password_hash), not the backend aliases.
ADMIN_HASH="$(printf '%s' "${WEB_ADMIN_PASS}" | php -r 'echo password_hash(stream_get_contents(STDIN), PASSWORD_DEFAULT);' 2>/dev/null || true)"
if [[ -z "${ADMIN_HASH}" ]]; then
  msg_error "Failed to hash the Icinga Web admin password; aborting (is PHP available?)"
  exit 1
fi
mysql -u root icingaweb2 <<EOF
INSERT INTO icingaweb_user (name, active, password_hash) VALUES ('${WEB_ADMIN_USER}', 1, '${ADMIN_HASH}')
ON DUPLICATE KEY UPDATE password_hash = VALUES(password_hash), active = 1;
EOF
# Enable the icingadb module (creates modules.enabled under the config dir).
$STD icingacli module enable icingadb
# icingadb module config: resource name + Redis defaults (the module
# ships src/Config/Redis.php; a local Redis on 127.0.0.1:6380 is the
# icingadb-redis package default, and no auth is configured on it).
install -d -o www-data -g icingaweb2 -m 750 "${WEB_CONF_DIR}/modules/icingadb"
cat >"${WEB_CONF_DIR}/modules/icingadb/config.ini" <<'EOF'
[icingadb]
resource = "icingadb"
EOF
cat >"${WEB_CONF_DIR}/modules/icingadb/redis.ini" <<'EOF'
[redis]
host = "127.0.0.1"
port = "6380"
EOF
cat >"${WEB_CONF_DIR}/modules/icingadb/commandtransports.ini" <<EOF
[icinga2]
transport = "api"
host = "127.0.0.1"
port = "5665"
username = "icingadb-web"
password = "${API_PASS_ICINGAWEB}"
EOF
# Command transports carry the API password: keep them root + www-data
# readable only (640, group icingaweb2 — the web server user is in it).
for ini in config.ini redis.ini commandtransports.ini; do
  chown root:icingaweb2 "${WEB_CONF_DIR}/modules/icingadb/${ini}"
  chmod 640 "${WEB_CONF_DIR}/modules/icingadb/${ini}"
done
$STD a2enmod rewrite
msg_ok "Configured Icinga Web"

msg_info "Enabling Services"
# Validate the on-disk configuration BEFORE (re)starting anything, then
# explicitly restart: `enable --now` does not reload an already-active
# service (package installation starts icinga2 before the API/`icingadb`
# features above are enabled), so a start-only operation could leave the
# running daemon on its initial configuration.
if ! icinga2 daemon -C >/dev/null 2>&1; then
  msg_error "Icinga2 configuration validation failed; check: icinga2 daemon -C"
  exit 1
fi
$STD systemctl enable --now icingadb-redis icingadb icinga2 apache2
$STD systemctl restart icingadb-redis icingadb icinga2 apache2
for svc in icingadb-redis icingadb icinga2 apache2; do
  if ! systemctl is-active --quiet "${svc}"; then
    msg_error "${svc} failed to start; check: journalctl -u ${svc}"
    exit 1
  fi
done
if ! curl -fsS --proto '=http' --max-time 10 -o /dev/null "http://127.0.0.1/icingaweb2/"; then
  msg_error "Icinga Web did not answer on http://127.0.0.1/icingaweb2/; check: journalctl -u apache2"
  exit 1
fi
msg_ok "Started Services"

motd_ssh
customize
cleanup_lxc
