#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lirantal/daloradius

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# daloRADIUS is a PHP web manager for a FreeRADIUS server; the web UI
# alone manages nothing. Upstream's own Debian installer
# (setup/install.sh at tag 2.4) therefore installs the whole native
# stack on one host: MariaDB, FreeRADIUS 3.0 with the SQL module
# pointed at that database, Apache + mod_php with the daloRADIUS
# operator (:8000) and user (:80) vhosts, seeds the daloRADIUS +
# FreeRADIUS schemas, and generates random DB credentials plus a
# random first operator password. This installer follows that exact
# scope and ordering (see upstream setup/install.sh), with two
# deliberate hardening differences, both documented where they occur:
#   1. The database is created with a random name/user/password
#      (upstream does the same) and the MariaDB root account is left
#      on socket auth (upstream's mariadb_secure() empties the root
#      password; we never touch root credentials).
#   2. The first operator password is stored as a password_hash()
#      digest (upstream writes the plaintext and relies on the app's
#      transparent re-hash at first login) and the upstream sample's
#      well-known dashboard secret / maintenance test secret are
#      replaced with random per-instance values. Fresh installs at
#      2.4 already create operators.password as VARCHAR(95) and the
#      login path uses password_verify() (see
#      app/operators/library/operator_auth.php), so a hashed seed is
#      the state the app itself converges to after first login.
# Pinned upstream release: tag 2.4 = commit c66615d1... (2026-10-08);
# the tarball SHA-256 below was recorded from two independent
# downloads of that exact archive. Updates go through
# /usr/bin/update (ct/daloradius.sh), which re-verifies the same pin
# and never touches the database or the operator config.
DALO_VERSION="2.4"
DALO_COMMIT="c66615d130db0545a490e8fb63e7f9c5bb9d756a"
DALO_SHA256="1b2047577b633086aa964e46157339f7a679113d3978c95d99d5f01f546d8811"
DALO_ROOT="/var/www/daloradius"
DALO_CONF="${DALO_ROOT}/app/common/includes/daloradius.conf.php"
FR_ROOT="/etc/freeradius/3.0"
FR_MODS="${FR_ROOT}/mods-available"
FR_MODS_EN="${FR_ROOT}/mods-enabled"
FR_SITES="${FR_ROOT}/sites-available"
FR_SITES_EN="${FR_ROOT}/sites-enabled"

# FreeRADIUS's Debian unit sets ProtectKernelTunables=yes, which needs
# a mount namespace for /proc/sys. Upstream's installer probes this
# with systemd-run and aborts in an LXC without nesting; ct/daloradius.sh
# enables var_nesting, and we re-check here so a hand-built container
# without nesting fails fast with the reason instead of after a
# half-finished install.
msg_info "Checking FreeRADIUS service namespace support"
if ! command -v systemd-run >/dev/null 2>&1; then
  msg_error "systemd-run is required to validate service namespace support; refusing to continue"
  exit 1
fi
if ! systemd-run --wait --collect --quiet -p ProtectKernelTunables=yes /bin/true >/dev/null 2>&1; then
  msg_error "This container cannot run services with protected kernel tunables (FreeRADIUS requires it). Enable nesting on the LXC (var_nesting=1) and retry."
  exit 1
fi
msg_ok "Service namespace support OK"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  mariadb-server \
  mariadb-client \
  freeradius \
  freeradius-common \
  freeradius-mysql \
  freeradius-utils \
  apache2 \
  libapache2-mod-php \
  php \
  php-cli \
  php-mysql \
  php-mbstring \
  php-common \
  php-curl \
  php-gd \
  php-ldap \
  php-mail \
  php-mail-mime \
  php-net-smtp \
  php-xml \
  git \
  rsyslog \
  ca-certificates
msg_ok "Installed Dependencies"

# PDO MySQL is daloRADIUS's only validated database path (upstream
# README: "The installation paths target MariaDB with the PDO MySQL
# driver (pdo_mysql)"). Refuse to continue if the driver is missing
# rather than installing a web UI that cannot reach its database.
if ! php -r 'exit(class_exists("PDO") && in_array("mysql", PDO::getAvailableDrivers(), true) ? 0 : 1);' >/dev/null 2>&1; then
  msg_error "Required PDO MySQL driver is unavailable; refusing to continue"
  exit 1
fi
msg_ok "PDO MySQL driver available"

# Alphabet for every generated secret below (single definition:
# DB credentials, daloRADIUS secrets, first operator password).
RAND_ALNUM="A-Za-z0-9"

# Random per-instance database identity, same shape as upstream's
# generator (user_<6>, pass<12>, radius_<6>) so nothing about the
# schema or config layout differs from upstream's own installs.
DB_HOST="localhost"
DB_PORT="3306"
DB_USER="user_$(tr -dc "${RAND_ALNUM}" </dev/urandom | head -c 6)"
DB_PASS="$(tr -dc "${RAND_ALNUM}" </dev/urandom | head -c 12)"
DB_SCHEMA="radius_$(tr -dc "${RAND_ALNUM}" </dev/urandom | head -c 6)"
if [[ -z "${DB_USER}" || -z "${DB_PASS}" || -z "${DB_SCHEMA}" ]]; then
  msg_error "Failed to generate database credentials; refusing to continue"
  exit 1
fi

msg_info "Downloading daloRADIUS ${DALO_VERSION}"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits for.
# Replacing it (and then clearing it) would break that reporting, so
# every failure branch below cleans up DALO_TMP explicitly.
DALO_TMP="$(mktemp -d)"
if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "https://github.com/lirantal/daloradius/archive/refs/tags/${DALO_VERSION}.tar.gz" -o "${DALO_TMP}/daloradius.tar.gz"; then
  msg_error "Download of daloRADIUS ${DALO_VERSION} failed; refusing to install"
  rm -rf "$DALO_TMP"
  exit 1
fi
if ! echo "${DALO_SHA256}  ${DALO_TMP}/daloradius.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for daloRADIUS ${DALO_VERSION}; refusing to install"
  rm -rf "$DALO_TMP"
  exit 1
fi
msg_ok "Verified daloRADIUS ${DALO_VERSION} checksum"

mkdir -p "${DALO_TMP}/new"
if ! tar xzf "${DALO_TMP}/daloradius.tar.gz" -C "${DALO_TMP}/new" --strip-components=1 ||
  [[ ! -f "${DALO_TMP}/new/app/common/includes/daloradius.conf.php.sample" ]] ||
  [[ ! -f "${DALO_TMP}/new/contrib/db/mariadb-daloradius.sql" ]] ||
  [[ ! -f "${DALO_TMP}/new/contrib/db/fr3-mariadb-freeradius.sql" ]] ||
  [[ ! -f "${DALO_TMP}/new/setup/install.sh" ]]; then
  msg_error "Failed to extract daloRADIUS ${DALO_VERSION} (unexpected tarball layout); refusing to install"
  rm -rf "$DALO_TMP"
  exit 1
fi
if [[ -e "${DALO_ROOT}" ]]; then
  msg_error "${DALO_ROOT} already exists; refusing to overwrite an existing installation"
  rm -rf "$DALO_TMP"
  exit 1
fi
cp -a "${DALO_TMP}/new" "${DALO_ROOT}"
rm -rf "$DALO_TMP"
printf '%s\n' "${DALO_COMMIT}" >"${DALO_ROOT}/VERSION"
msg_ok "Installed daloRADIUS ${DALO_VERSION} source to ${DALO_ROOT}"

# MariaDB: start it, create the daloRADIUS database + least-privilege
# application user via root socket auth (Debian's default), and load
# the four upstream schemas in upstream's order:
#   fr3-mariadb-freeradius.sql        (FreeRADIUS rlm_sql tables)
#   mariadb-daloradius.sql            (daloRADIUS tables + seed data)
#   mariadb-daloradius-dictionaries.sql
#   update-performance-indexes.sql
# then the one-off migrations under contrib/db/migrations/ that the
# 2.4 release installer applies on a fresh install (the 2025-03
# operator-password-hashing and 2026-09 group migrations; later
# migrations are feature-gated and the 2.4 installer applies every
# file in that directory on a fresh database, so we do the same).
# The application user is granted ONLY its own schema. Root keeps
# socket auth; we never set or empty a root password.
msg_info "Starting MariaDB"
$STD systemctl enable --now mariadb
msg_ok "Started MariaDB"

# Client defaults file for the app user, mode 0600 in /root: the
# password must never travel on a command line (visible in ps) or
# sit world-readable. Removed again before the install finishes.
DB_CNF="$(mktemp /root/.daloradius-db.XXXXXX)"
chmod 600 "$DB_CNF"
cat >"$DB_CNF" <<EOF
[client]
database=${DB_SCHEMA}
host=${DB_HOST}
port=${DB_PORT}
user=${DB_USER}
password=${DB_PASS}
EOF

msg_info "Creating daloRADIUS Database"
# Identifiers are generated from [A-Za-z0-9_] above and the password
# is expanded inside single quotes: no caller-controlled text can
# reach this SQL (there is no prompt input in this installer).
if ! mariadb -u root <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_SCHEMA}\`;
CREATE USER IF NOT EXISTS '${DB_USER}'@'${DB_HOST}' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_SCHEMA}\`.* TO '${DB_USER}'@'${DB_HOST}';
FLUSH PRIVILEGES;
SQL
then
  msg_error "Failed to create daloRADIUS database/user"
  rm -f "$DB_CNF"
  exit 1
fi
msg_ok "Created daloRADIUS Database"

msg_info "Loading daloRADIUS Database Schemas"
for schema in \
  "${DALO_ROOT}/contrib/db/fr3-mariadb-freeradius.sql" \
  "${DALO_ROOT}/contrib/db/mariadb-daloradius.sql" \
  "${DALO_ROOT}/contrib/db/mariadb-daloradius-dictionaries.sql" \
  "${DALO_ROOT}/contrib/db/update-performance-indexes.sql"; do
  if ! mariadb --defaults-extra-file="$DB_CNF" <"$schema"; then
    msg_error "Failed to load schema ${schema}; refusing to continue with a half-seeded database"
    rm -f "$DB_CNF"
    exit 1
  fi
done
for migration in "${DALO_ROOT}/contrib/db/migrations/"*.sql; do
  [[ -e "$migration" ]] || continue
  if ! mariadb --defaults-extra-file="$DB_CNF" <"$migration"; then
    msg_error "Failed to apply migration ${migration}; refusing to continue"
    rm -f "$DB_CNF"
    exit 1
  fi
done
msg_ok "Loaded daloRADIUS Database Schemas"

# FreeRADIUS SQL module: point rlm_sql at the MariaDB instance this
# installer created and enable it, following upstream setup/install.sh
# (disable the stock TLS block, dialect mysql, driver rlm_sql_mysql,
# read clients from the nas table). The mods-enabled symlinks are
# guarded so a reinstall never fails on an existing link.
msg_info "Configuring FreeRADIUS SQL Module"
FR_SQL="${FR_MODS}/sql"
if [[ ! -f "$FR_SQL" ]]; then
  msg_error "FreeRADIUS SQL module config not found at ${FR_SQL}; refusing to continue"
  rm -f "$DB_CNF"
  exit 1
fi
# Same edits as upstream setup/install.sh freeradius_setup_sql_mod().
sed -Ei '/^[\t\s#]*tls\s+\{/,/[\t\s#]*\}/ s/^/#/' "$FR_SQL" || { msg_error "Failed to disable TLS block in FreeRADIUS SQL module"; rm -f "$DB_CNF"; exit 1; }
sed -Ei 's/^[\t\s#]*dialect\s+=\s+.*$/\tdialect = "mysql"/g' "$FR_SQL" || { msg_error "Failed to set SQL dialect"; rm -f "$DB_CNF"; exit 1; }
sed -Ei 's/^[\t\s#]*driver\s+=\s+"rlm_sql_null"/\tdriver = "rlm_sql_${dialect}"/g' "$FR_SQL" || { msg_error "Failed to set SQL driver"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s/^[\t\s#]*server\s+=\s+\"localhost\"/\tserver = \"${DB_HOST}\"/g" "$FR_SQL" || { msg_error "Failed to set SQL server"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s/^[\t\s#]*port\s+=\s+[0-9]+/\tport = ${DB_PORT}/g" "$FR_SQL" || { msg_error "Failed to set SQL port"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s/^[\t\s#]*login\s+=\s+\"radius\"/\tlogin = \"${DB_USER}\"/g" "$FR_SQL" || { msg_error "Failed to set SQL login"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s/^[\t\s#]*password\s+=\s+\"radpass\"/\tpassword = \"${DB_PASS}\"/g" "$FR_SQL" || { msg_error "Failed to set SQL password"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s/^[\t\s#]*radius_db\s+=\s+\"radius\"/\tradius_db = \"${DB_SCHEMA}\"/g" "$FR_SQL" || { msg_error "Failed to set SQL radius_db"; rm -f "$DB_CNF"; exit 1; }
sed -Ei 's/^[\t\s#]*read_clients\s+=\s+.*$/\tread_clients = yes/g' "$FR_SQL" || { msg_error "Failed to enable read_clients"; rm -f "$DB_CNF"; exit 1; }
sed -Ei 's/^[\t\s#]*client_table\s+=\s+.*$/\tclient_table = "nas"/g' "$FR_SQL" || { msg_error "Failed to set client_table"; rm -f "$DB_CNF"; exit 1; }
if [[ ! -L "${FR_MODS_EN}/sql" ]]; then
  ln -s "$FR_SQL" "${FR_MODS_EN}/sql" || { msg_error "Failed to enable FreeRADIUS SQL module"; rm -f "$DB_CNF"; exit 1; }
fi
chown freerad:freerad "$FR_SQL" "${FR_MODS_EN}/sql" 2>/dev/null || true
chmod 0640 "$FR_SQL" 2>/dev/null || true
msg_ok "Configured FreeRADIUS SQL Module"

msg_info "Configuring FreeRADIUS SQL Counter and Session Tracking"
FR_COUNTER="${FR_MODS}/sqlcounter"
if [[ -f "$FR_COUNTER" ]]; then
  sed -Ei 's/^[[:space:]#]*dialect[[:space:]]+=[[:space:]]+.*$/\tdialect = "mysql"/g' "$FR_COUNTER" || { msg_error "Failed to configure FreeRADIUS sqlcounter module"; rm -f "$DB_CNF"; exit 1; }
  if [[ ! -L "${FR_MODS_EN}/sqlcounter" ]]; then
    ln -s "$FR_COUNTER" "${FR_MODS_EN}/sqlcounter" || { msg_error "Failed to enable FreeRADIUS sqlcounter module"; rm -f "$DB_CNF"; exit 1; }
  fi
  chown freerad:freerad "$FR_COUNTER" "${FR_MODS_EN}/sqlcounter" 2>/dev/null || true
else
  msg_info "FreeRADIUS sqlcounter module not shipped by this package; skipping Max-All-Session counter setup"
fi

# Enable SQL-backed session tracking + noresetcounter in the default
# site, using the same transforms as upstream setup/install.sh.
# Idempotent: each one no-ops when its marker is already present, and
# every transform fails loudly instead of silently half-applying.
FR_DEFAULT="${FR_SITES}/default"
if [[ -f "$FR_DEFAULT" ]]; then
  FR_TMP="$(mktemp)"
  if grep -q '^[[:space:]]*noresetcounter[[:space:]]*$' "$FR_DEFAULT"; then
    rm -f "$FR_TMP"
  else
    if ! awk '
      BEGIN { in_authorize = 0; added = 0 }
      /^authorize[[:space:]]*[{]/ { in_authorize = 1 }
      in_authorize && !added && /^[[:space:]]*-sql$/ { print; print "\tnoresetcounter"; added = 1; next }
      /^authenticate[[:space:]]*[{]/ { in_authorize = 0 }
      { print }
      END { exit added ? 0 : 1 }
    ' "$FR_DEFAULT" >"$FR_TMP"; then
      rm -f "$FR_TMP"
      msg_error "Failed to add noresetcounter to FreeRADIUS authorize section"
      rm -f "$DB_CNF"
      exit 1
    fi
    mv "$FR_TMP" "$FR_DEFAULT"
  fi

  FR_TMP="$(mktemp)"
  if ! awk '
    BEGIN { in_session = 0; in_post_auth = 0; session_sql = 0; sql_session_start = 0 }
    /^session[[:space:]]*[{]/ { in_session = 1 }
    in_session && /^[[:space:]]*#[[:space:]]*sql[[:space:]]*$/ { print "\tsql"; session_sql = 1; next }
    in_session && /^[[:space:]]*sql[[:space:]]*$/ { session_sql = 1 }
    in_session && /^}/ { in_session = 0 }
    /^post-auth[[:space:]]*[{]/ { in_post_auth = 1 }
    in_post_auth && /^[[:space:]]*#[[:space:]]*sql_session_start[[:space:]]*$/ { print "\tsql_session_start"; sql_session_start = 1; next }
    in_post_auth && /^[[:space:]]*sql_session_start[[:space:]]*$/ { sql_session_start = 1 }
    in_post_auth && /^}/ { in_post_auth = 0 }
    { print }
    END { exit (session_sql && sql_session_start) ? 0 : 1 }
  ' "$FR_DEFAULT" >"$FR_TMP"; then
    rm -f "$FR_TMP"
    msg_error "Failed to enable SQL session tracking in FreeRADIUS default site"
    rm -f "$DB_CNF"
    exit 1
  fi
  mv "$FR_TMP" "$FR_DEFAULT"

  # Ensure the default site is enabled and owned by freerad.
  if [[ -e "${FR_SITES_EN}/default" && ! -L "${FR_SITES_EN}/default" ]]; then
    msg_error "${FR_SITES_EN}/default exists but is not a symbolic link; refusing to overwrite it"
    rm -f "$DB_CNF"
    exit 1
  fi
  if [[ ! -L "${FR_SITES_EN}/default" ]]; then
    ln -s "$FR_DEFAULT" "${FR_SITES_EN}/default" || { msg_error "Failed to enable FreeRADIUS default site"; rm -f "$DB_CNF"; exit 1; }
  fi
  chown freerad:freerad "$FR_DEFAULT" 2>/dev/null || true
else
  msg_info "FreeRADIUS default site not found at ${FR_DEFAULT}; skipping site transforms (package defaults apply)"
fi
msg_ok "Configured FreeRADIUS SQL Counter and Session Tracking"

# daloRADIUS application config: copy the upstream sample and point
# it at the database created above (same five substitutions as
# upstream setup/install.sh), then replace the sample's well-known
# secrets ('sillykey' dashboard heartbeat secret and the 'testing123'
# maintenance test-user RADIUS secret) with random per-instance
# values. The sample's default DB user/pass/name never survive: the
# five CONFIG_DB_* lines are fully rewritten. Mode 0660 owned by
# www-data (upstream uses 0664; tighter is safe because both Apache
# vhosts run as www-data).
msg_info "Configuring daloRADIUS"
mkdir -p /var/log/apache2/daloradius/operators /var/log/apache2/daloradius/users
mkdir -p "${DALO_ROOT}/var/log" "${DALO_ROOT}/var/backup"
chown -R www-data:www-data "${DALO_ROOT}/var"
chmod -R 0775 "${DALO_ROOT}/var"
cp "${DALO_CONF}.sample" "${DALO_CONF}"
sed -Ei "s|^.*CONFIG_DB_HOST'\].*$|\$configValues['CONFIG_DB_HOST'] = '${DB_HOST}';|" "${DALO_CONF}" || { msg_error "Failed to set CONFIG_DB_HOST"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s|^.*CONFIG_DB_PORT'\].*$|\$configValues['CONFIG_DB_PORT'] = '${DB_PORT}';|" "${DALO_CONF}" || { msg_error "Failed to set CONFIG_DB_PORT"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s|^.*CONFIG_DB_USER'\].*$|\$configValues['CONFIG_DB_USER'] = '${DB_USER}';|" "${DALO_CONF}" || { msg_error "Failed to set CONFIG_DB_USER"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s|^.*CONFIG_DB_PASS'\].*$|\$configValues['CONFIG_DB_PASS'] = '${DB_PASS}';|" "${DALO_CONF}" || { msg_error "Failed to set CONFIG_DB_PASS"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s|^.*CONFIG_DB_NAME'\].*$|\$configValues['CONFIG_DB_NAME'] = '${DB_SCHEMA}';|" "${DALO_CONF}" || { msg_error "Failed to set CONFIG_DB_NAME"; rm -f "$DB_CNF"; exit 1; }
DALO_DASHBOARD_SECRET="$(tr -dc "${RAND_ALNUM}" </dev/urandom | head -c 32)"
DALO_TEST_SECRET="$(tr -dc "${RAND_ALNUM}" </dev/urandom | head -c 16)"
if [[ -z "${DALO_DASHBOARD_SECRET}" || -z "${DALO_TEST_SECRET}" ]]; then
  msg_error "Failed to generate daloRADIUS secrets; refusing to continue with upstream sample defaults"
  rm -f "$DB_CNF"
  exit 1
fi
sed -Ei "s|^.*CONFIG_DASHBOARD_DALO_SECRETKEY'\].*$|\$configValues['CONFIG_DASHBOARD_DALO_SECRETKEY'] = '${DALO_DASHBOARD_SECRET}';|" "${DALO_CONF}" || { msg_error "Failed to set dashboard secret"; rm -f "$DB_CNF"; exit 1; }
sed -Ei "s|^.*CONFIG_MAINT_TEST_USER_RADIUSSECRET'\].*$|\$configValues['CONFIG_MAINT_TEST_USER_RADIUSSECRET'] = '${DALO_TEST_SECRET}';|" "${DALO_CONF}" || { msg_error "Failed to set maintenance test secret"; rm -f "$DB_CNF"; exit 1; }
chown www-data:www-data "${DALO_CONF}"
chmod 0660 "${DALO_CONF}"
chown www-data:www-data "${DALO_ROOT}/contrib/scripts/dalo-crontab" 2>/dev/null || true
msg_ok "Configured daloRADIUS"

# First operator: replace the seeded administrator/'radius' password
# with a random one stored as a password_hash() digest. The digest is
# computed by PHP itself (no shell/openssl approximation) and written
# through a PDO prepared statement reading the DB credentials from
# the app config, so neither password nor digest ever appears on a
# command line or in the MariaDB process list. A failed update is
# fatal: an install that silently kept 'radius' would ship a known
# default credential.
DALO_ADMIN_USER="administrator"
DALO_ADMIN_PASS="$(tr -dc "${RAND_ALNUM}" </dev/urandom | head -c 16)"
if [[ -z "${DALO_ADMIN_PASS}" ]]; then
  msg_error "Failed to generate administrator password; refusing to continue"
  rm -f "$DB_CNF"
  exit 1
fi
msg_info "Setting daloRADIUS Administrator Password"
if ! DALO_ADMIN_PASS="$DALO_ADMIN_PASS" DALO_CONF_PATH="$DALO_CONF" php -r '
  $pass = getenv("DALO_ADMIN_PASS");
  if (!is_string($pass) || $pass === "") { fwrite(STDERR, "missing password\n"); exit(1); }
  $configValues = [];
  $confPath = getenv("DALO_CONF_PATH");
  if (!is_string($confPath) || $confPath === "") { fwrite(STDERR, "missing config path\n"); exit(1); }
  require $confPath;
  $dsn = "mysql:host=" . $configValues["CONFIG_DB_HOST"] . ";port=" . $configValues["CONFIG_DB_PORT"] . ";dbname=" . $configValues["CONFIG_DB_NAME"];
  $pdo = new PDO($dsn, $configValues["CONFIG_DB_USER"], $configValues["CONFIG_DB_PASS"], [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
  $hash = password_hash($pass, PASSWORD_DEFAULT);
  $stmt = $pdo->prepare("UPDATE operators SET password = :hash WHERE username = :user");
  $stmt->execute(["hash" => $hash, "user" => "administrator"]);
  if ($stmt->rowCount() < 1) { fwrite(STDERR, "administrator row not found\n"); exit(1); }
' ; then
  msg_error "Failed to set administrator password hash; refusing to continue (the seeded default password was NOT kept)"
  rm -f "$DB_CNF"
  exit 1
fi
msg_ok "Set daloRADIUS Administrator Password"

# Apache: upstream runs two vhosts from one tree - operators on
# :8000 (DocumentRoot app/operators) and the user portal on :80
# (DocumentRoot app/users) - with the docroot-deny hardening below.
# Written exactly as upstream setup/install.sh writes them, including
# the envvars/ports indirection daloRADIUS relies on. Default sites
# are disabled first so nothing else answers on 80/8000.
msg_info "Configuring Apache"
find /etc/apache2/sites-enabled/ -type l -delete
cat >>/etc/apache2/envvars <<'EOF'

# daloRADIUS users interface port
export DALORADIUS_USERS_PORT=80

# daloRADIUS operators interface port
export DALORADIUS_OPERATORS_PORT=8000

# daloRADIUS package root directory
export DALORADIUS_ROOT_DIRECTORY=/var/www/daloradius

# daloRADIUS administrator's email
export DALORADIUS_SERVER_ADMIN=admin@daloradius.example.org
EOF
cat > /etc/apache2/ports.conf <<'EOF'
# daloRADIUS
Listen ${DALORADIUS_USERS_PORT}
Listen ${DALORADIUS_OPERATORS_PORT}
EOF
cat > /etc/apache2/sites-available/operators.conf <<'EOF'
<VirtualHost *:${DALORADIUS_OPERATORS_PORT}>
  ServerAdmin ${DALORADIUS_SERVER_ADMIN}
  DocumentRoot ${DALORADIUS_ROOT_DIRECTORY}/app/operators

  <Directory ${DALORADIUS_ROOT_DIRECTORY}/app/operators>
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
  </Directory>

  # server-side only: PDF notification templates and helpers, never fetched directly
  <Directory ${DALORADIUS_ROOT_DIRECTORY}/app/operators/notifications>
    AllowOverride None
    Require all denied
  </Directory>

  <Directory ${DALORADIUS_ROOT_DIRECTORY}>
    Require all denied
  </Directory>

  ErrorLog ${APACHE_LOG_DIR}/daloradius/operators/error.log
  CustomLog ${APACHE_LOG_DIR}/daloradius/operators/access.log combined
</VirtualHost>
EOF
cat > /etc/apache2/sites-available/users.conf <<'EOF'
<VirtualHost *:${DALORADIUS_USERS_PORT}>
  ServerAdmin ${DALORADIUS_SERVER_ADMIN}
  DocumentRoot ${DALORADIUS_ROOT_DIRECTORY}/app/users

  <Directory ${DALORADIUS_ROOT_DIRECTORY}/app/users>
    Options -Indexes +FollowSymLinks
    AllowOverride None
    Require all granted
  </Directory>

  # server-side only: PDF notification templates and helpers, never fetched directly
  <Directory ${DALORADIUS_ROOT_DIRECTORY}/app/users/notifications>
    AllowOverride None
    Require all denied
  </Directory>

  <Directory ${DALORADIUS_ROOT_DIRECTORY}>
    Require all denied
  </Directory>

  ErrorLog ${APACHE_LOG_DIR}/daloradius/users/error.log
  CustomLog ${APACHE_LOG_DIR}/daloradius/users/access.log combined
</VirtualHost>
EOF
a2enmod php >/dev/null 2>&1 || true
a2ensite operators.conf users.conf
msg_ok "Configured Apache"

msg_info "Starting Services"
$STD systemctl enable mariadb freeradius apache2
$STD systemctl restart mariadb
$STD systemctl restart freeradius
$STD systemctl restart apache2
msg_ok "Started Services"
rm -f "$DB_CNF"

# daloRADIUS has no dedicated service unit of its own: readiness is
# MariaDB answering, FreeRADIUS active with both UDP sockets bound,
# and both Apache vhosts serving HTTP. Probe all of it with a bounded
# loop before reporting success so a broken stack fails the install
# here instead of at first login.
msg_info "Checking daloRADIUS Health"
DALO_HEALTHY=0
for attempt in $(seq 1 30); do
  if mariadb -u root -N -e "SELECT 1" >/dev/null 2>&1 &&
    systemctl is-active --quiet freeradius &&
    ss -uln | grep -q ':1812' &&
    ss -uln | grep -q ':1813' &&
    curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:8000/ 2>/dev/null &&
    curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:80/ 2>/dev/null; then
    DALO_HEALTHY=1
    break
  fi
  sleep 2
done
if [[ "${DALO_HEALTHY}" != "1" ]]; then
  msg_error "daloRADIUS did not become healthy within 60 seconds (MariaDB, FreeRADIUS UDP 1812/1813, Apache 80/8000). Check: journalctl -u freeradius -u apache2 -u mariadb"
  exit 1
fi
msg_ok "daloRADIUS is healthy (RADIUS UDP 1812/1813, user portal :80, operators :8000)"

msg_info "Creating Credentials File"
install -m 0600 -o root -g root /dev/null /root/daloradius-credentials
cat > /root/daloradius-credentials <<EOF
daloRADIUS Credentials
======================
Operators URL:  http://<container-ip>:8000
Users URL:      http://<container-ip>:80
RADIUS auth:    UDP 1812   (add NAS devices in the web UI; clients are read from the nas table)
RADIUS acct:    UDP 1813

Operator login (first login, change the password immediately):
  Username: ${DALO_ADMIN_USER}
  Password: ${DALO_ADMIN_PASS}

Database (this container only, full access to the radius schema):
  Host:   ${DB_HOST}:${DB_PORT}
  User:   ${DB_USER}
  Pass:   ${DB_PASS}
  Schema: ${DB_SCHEMA}
  Config: ${DALO_CONF} (mode 0660, www-data)

FreeRADIUS SQL module config: ${FR_ROOT}/mods-available/sql (mode 0640)
Rotate the operator password in the web UI (Operators) or by editing
the operators row; rotate the DB password with:
  ALTER USER '${DB_USER}'@'${DB_HOST}' IDENTIFIED BY '<new>';
and update BOTH ${DALO_CONF} and ${FR_ROOT}/mods-available/sql, then
  systemctl restart freeradius apache2
Before exposing ports 80/8000 or 1812/1813 beyond a trusted network,
put daloRADIUS behind HTTPS (see doc/setup/ssl-config.md upstream).
EOF
chmod 0600 /root/daloradius-credentials
msg_ok "Created Credentials File"

motd_ssh
customize
cleanup_lxc
