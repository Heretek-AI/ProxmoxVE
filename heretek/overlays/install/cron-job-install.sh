#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pschlan/cron-job.org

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

# Upstream publishes no releases or tags (verified: no git tags, the
# GitHub latest-release endpoint 404s), so the install pins the exact
# upstream commit this script was written against. The guest updater
# (cron-job-update, below) tracks origin/master from the clone.
CJO_COMMIT="24447560b060d71b37ff03c01ee6aecc7defeb62"
SRC_DIR="/opt/cron-job.org/source"
API_DIR="/var/www/cron-job.org/api"
FRONTEND_DIR="/var/www/cron-job.org/frontend"
CHRONOS_PREFIX="/opt/chronos"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  autoconf \
  automake \
  bison \
  build-essential \
  ca-certificates \
  cmake \
  curl \
  flex \
  git \
  jq \
  libboost-dev \
  libc-ares-dev \
  libcurl4-openssl-dev \
  libev-dev \
  libmariadb-dev \
  libsqlite3-dev \
  libssl-dev \
  libthrift-dev \
  locales \
  msmtp \
  msmtp-mta \
  nginx \
  openssl \
  pkg-config \
  redis-server \
  thrift-compiler
if [[ -f /etc/locale.gen ]]; then
  sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen
  $STD locale-gen en_US.UTF-8
fi
msg_ok "Installed Dependencies"

# Upstream's documented stack (README + docker-compose.yml) is two
# MySQL 8.3 databases: a master DB (users, groups, job->node mapping)
# and a node DB (job definitions/schedules run by chronos), plus
# Redis for API rate limiting/test runs. The MySQL-compatible server
# this container installs is MariaDB from Debian. Upstream starts
# MySQL with --sql_mode="" (docker-compose `command:`), so the same
# empty sql_mode is pinned here persistently.
setup_mariadb
cat <<'EOF' >/etc/mysql/mariadb.conf.d/99-cron-job.cnf
[mysqld]
sql_mode=""
EOF
$STD systemctl restart mariadb

MASTER_DB_PASS="$(openssl rand -hex 24)"
MARIADB_DB_NAME="cronjob_master" MARIADB_DB_USER="cjo_master" MARIADB_DB_PASS="${MASTER_DB_PASS}" setup_mariadb_db
NODE_DB_PASS="$(openssl rand -hex 24)"
MARIADB_DB_NAME="cronjob_node" MARIADB_DB_USER="cjo_node" MARIADB_DB_PASS="${NODE_DB_PASS}" setup_mariadb_db
msg_ok "Setup MariaDB Databases"

# The API runs on PHP 8.1 FPM upstream (api/Dockerfile: php:8.1-fpm
# with pdo_mysql, gd and the redis extension behind nginx); the
# frontend and status page are React apps built with Node 21 (their
# Dockerfiles). This installer uses Node 22 LTS to build the console
# frontend; the status-page frontend is not built (see the catalogue
# notes: public status pages need a status.<domain> vhost).
PHP_VERSION="8.1" PHP_FPM="YES" PHP_MODULE="gd,redis" setup_php
NODE_VERSION="22" setup_nodejs
msg_ok "Setup PHP 8.1 FPM and Node.js"

msg_info "Downloading cron-job.org ${CJO_COMMIT}"
$STD git clone --quiet https://github.com/pschlan/cron-job.org.git "${SRC_DIR}"
git -C "${SRC_DIR}" checkout --quiet "${CJO_COMMIT}"
$STD git -C "${SRC_DIR}" submodule update --init --depth 1 chronos/cctz chronos/json
msg_ok "Downloaded cron-job.org"

# chronos is the C++ executor daemon (README "chronos" section). The
# upstream Dockerfile builds c-ares/curl/thrift 0.13 from source on
# Ubuntu; on Debian 13 the distro thrift 0.19 compiler/library,
# libev, SQLite, Boost headers and libcurl (built with the c-ares
# resolver) provide the same CMake dependencies, verified against
# this pinned commit. Upstream's FindMySQLClient looks for
# libmysqlclient, which Debian ships as libmariadb, hence the compat
# symlink in the build tree (the binary still links libmariadb).
msg_info "Building chronos executor"
mkdir -p "${SRC_DIR}/build/mysql-compat"
ln -sf "$(ldconfig -p | awk '/libmariadb\.so/{print $NF; exit}')" "${SRC_DIR}/build/mysql-compat/libmysqlclient.so"
$STD cmake -S "${SRC_DIR}" -B "${SRC_DIR}/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="${CHRONOS_PREFIX}" \
  -DMySQLClient_INCLUDE_DIRS=/usr/include/mariadb \
  -DMySQLClient_LIBRARIES="${SRC_DIR}/build/mysql-compat/libmysqlclient.so"
$STD cmake --build "${SRC_DIR}/build" -j"$(nproc)"
$STD cmake --install "${SRC_DIR}/build"
[[ -x "${CHRONOS_PREFIX}/bin/chronos" ]]
msg_ok "Built chronos executor"

# Import the upstream schemas exactly as docker-compose does
# (struct_master.sql, the node registration from
# docker-data/config/config_master.sql — retargeted at this
# container's loopback node service instead of the compose service
# name — and the two phrases files the master DB serves mail
# templates from; struct_node.sql into the node DB).
msg_info "Importing Database Schemas"
mariadb -u root cronjob_master <"${SRC_DIR}/database/struct_master.sql"
mariadb -u root cronjob_master <"${SRC_DIR}/database/phrases_mail_template.sql"
mariadb -u root cronjob_master <"${SRC_DIR}/database/phrases_ssl_cert_expiry_notify.sql"
mariadb -u root cronjob_master <<EOF
REPLACE INTO \`node\`(\`nodeid\`,\`name\`,\`ip\`,\`public_ip\`,\`port\`,\`enabled\`) VALUES(1, 'Default (local)', '127.0.0.1', '${LOCAL_IP}', 9090, 1);
EOF
mariadb -u root cronjob_node <"${SRC_DIR}/database/struct_node.sql"
msg_ok "Imported Database Schemas"

msg_info "Building Frontend"
cat <<EOF >"${SRC_DIR}/frontend/src/utils/Config.js"
export const Config = {
  'productName': 'cron-job.org OSS',
  'baseURL': 'http://${LOCAL_IP}/',
  'twitterURL': null,
  'githubURL': null,
  'apiDocsURL': 'https://docs.cron-job.org/rest-api.html',
  'apiURL': '/api/',
  'sessionRefreshInterval': 10 * 60 * 1000,
  'languages': {
    'en': 'English',
    'da': 'Dansk',
    'de': 'Deutsch',
    'it': 'Italiano',
    'fr': 'Français',
    'ru': 'Русский',
    'zh_TW': '正體中文',
    'ro': 'Română',
    'pt_BR': 'Português Brasil',
    'zh_CN': '简体中文',
    'hu_HU': 'Magyar',
    'tr_TR': 'Türkçe',
    'ar': 'عربي',
    'id': 'Bahasa Indonesia',
    'es': 'Español',
    'uk': 'Українська'
  },
  'fallbackLanguage': 'en',
  'turnstileSiteKey': null,
  'privacyPolicyURL': '#',
  'termsOfServiceURL': '#',
  'refundPolicyURL': '#',
  'maxLogoSize': 1024 * 128,
  'enableStatusPages': false,
  'statusPageDomain': 'status.cron-job.localhost',
  'enableYubicoOTP': false,
  'donationBox': {
    'enable': false
  },
  'sustainingMembership': {
    'enable': false,
    'box': {
      'enable': false
    }
  },
  'footerLinks': []
};
EOF
cd "${SRC_DIR}/frontend"
$STD npm ci --no-audit --no-fund
$STD npm run build
[[ -f build/index.html ]]
mkdir -p "${FRONTEND_DIR}"
cp -a build/. "${FRONTEND_DIR}/"
cp "${SRC_DIR}/frontend/src/resources/logo.png" "${FRONTEND_DIR}/logo.png"
msg_ok "Built Frontend"

msg_info "Deploying API"
mkdir -p "${API_DIR}"
cp -a "${SRC_DIR}/api/." "${API_DIR}/"
rm -rf "${API_DIR}/docker"
msg_ok "Deployed API"

# Secrets are generated guest-locally (openssl rand, hex only so they
# embed safely in the PHP config and chronos.cfg) and written only
# into the two config files. The API refuses to run with empty
# secrets (docker-data/config/config.inc.php guards). The VERP secret
# is shared between the API and chronos notification mail.
msg_info "Writing Configuration"
SESSION_TOKEN_SECRET="$(openssl rand -hex 32)"
EMAIL_VERIFICATION_SECRET="$(openssl rand -hex 32)"
LOST_PASSWORD_SECRET="$(openssl rand -hex 32)"
ACCOUNT_CONFIRMATION_SECRET="$(openssl rand -hex 32)"
NOTIFICATION_CONFIRMATION_SECRET="$(openssl rand -hex 32)"
NOTIFICATION_HASH_SECRET="$(openssl rand -hex 32)"
VERP_SECRET="$(openssl rand -hex 32)"
STATUS_BADGE_SECRET="$(openssl rand -hex 32)"

# Adapted from upstream's docker-data/config/config.inc.php (which
# reads the same values from environment variables in compose) with
# native loopback DB/Redis endpoints and this container's URL.
cat <<'PHPEOF' >"${API_DIR}/config/config.inc.php"
<?php
date_default_timezone_set('UTC');

$config = array(
  'db' => array(
    'host'      => 'localhost',
    'user'      => 'cjo_master',
    'password'  => '__MASTER_DB_PASS__',
    'database'  => 'cronjob_master'
  ),
  'redis' => array(
    'host'      => '127.0.0.1',
    'port'      => 6379,
    'auth'      => false
  ),
  'projectName'                     => 'cron-job.org OSS',
  'projectURL'                      => 'http://__IP__/',
  'logoURL'                         => 'http://__IP__/logo.png',
  'frontendURL'                     => 'http://__IP__/',
  'statusBadgeURL'                  => 'http://__IP__/api/jobs/%d/%s/status-%d.svg',
  'statusPageDomain'                => 'status.cron-job.localhost',
  'sessionTokenLifetime'            => 15 * 60,
  'sessionTokenSecret'              => '__SESSION_SECRET__',
  'sessionTokenRefreshInterval'     => 15 * 60,
  'emailVerificationTokenLifetime'  => 3 * 86400,
  'emailVerificationTokenSecret'    => '__EMAIL_VERIFICATION_SECRET__',
  'lostPasswordTokenLifetime'       => 3 * 86400,
  'lostPasswordTokenSecret'         => '__LOST_PASSWORD_SECRET__',
  'accountConfirmationTokenLifetime'=> 3 * 86400,
  'accountConfirmationTokenSecret'  => '__ACCOUNT_CONFIRMATION_SECRET__',
  'notificationChannelConfirmationTokenSecret' => '__NOTIFICATION_CONFIRMATION_SECRET__',
  'notificationChannelConfirmationEmailHashSecret' => '__NOTIFICATION_HASH_SECRET__',
  'notificationChannelEmailCooldownSeconds' => 30,
  'notificationChannelEmailCreatesPerHour' => 5,
  'minPasswordLength'               => 8,
  'passwordSaltLength'              => 16,
  'statusPageUniqueIdLength'        => 8,
  'allowedLogoMimeTypes'             => ['image/png'],
  'fallbackLanguage'                => 'en',
  'languages'                       => ['en', 'de', 'fr'],
  'emailSender'                     => ['cron-job.org OSS', 'no-reply@cron-job.local'],
  'emailReturnPath'                 => 'bounce+%s@cron-job.local',
  'emailVerpSecret'                 => '__VERP_SECRET__',
  'turnstileSecretKey'              => null,
  'allowCredentialsOrigins'         => ['http://__IP__'],
  'refreshTokenValiditySeconds'     => 365 * 86400,
  'refreshTokenLength'              => 64,
  'testRunLifetime'                 => 5 * 60,
  'statusBadgeTokenSecret'          => '__STATUS_BADGE_SECRET__',
  'statusBadgeTokenLength'          => 16,
  'yubicoOTP' => array(
    'enable'      => false,
    'clientId'    => 'PLACE_CLIENT_ID_HERE',
    'secretKey'   => 'PLACE_SECRET_KEY_HERE'
  )
);
PHPEOF
sed -i \
  -e "s|__MASTER_DB_PASS__|${MASTER_DB_PASS}|g" \
  -e "s|__SESSION_SECRET__|${SESSION_TOKEN_SECRET}|g" \
  -e "s|__EMAIL_VERIFICATION_SECRET__|${EMAIL_VERIFICATION_SECRET}|g" \
  -e "s|__LOST_PASSWORD_SECRET__|${LOST_PASSWORD_SECRET}|g" \
  -e "s|__ACCOUNT_CONFIRMATION_SECRET__|${ACCOUNT_CONFIRMATION_SECRET}|g" \
  -e "s|__NOTIFICATION_CONFIRMATION_SECRET__|${NOTIFICATION_CONFIRMATION_SECRET}|g" \
  -e "s|__NOTIFICATION_HASH_SECRET__|${NOTIFICATION_HASH_SECRET}|g" \
  -e "s|__VERP_SECRET__|${VERP_SECRET}|g" \
  -e "s|__STATUS_BADGE_SECRET__|${STATUS_BADGE_SECRET}|g" \
  -e "s|__IP__|${LOCAL_IP}|g" \
  "${API_DIR}/config/config.inc.php"
chgrp www-data "${API_DIR}/config/config.inc.php"
chmod 640 "${API_DIR}/config/config.inc.php"

# chronos.cfg adapted from docker/chronos/chronos.cfg with native
# loopback endpoints (the native chronos/chronos.cfg example binds
# the thrift node/master services and metrics to 127.0.0.1 too) and
# the /var/lib/cron-job.org-data per-user SQLite log path unquoted
# from compose's volume.
id chronos >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin chronos
mkdir -p /etc/cron-job.org /var/lib/cron-job.org-data
chown chronos:chronos /var/lib/cron-job.org-data
cat <<'CFGEOF' >/etc/cron-job.org/chronos.cfg
mysql_host              	= localhost
mysql_user              	= cjo_node
mysql_pass              	= __NODE_DB_PASS__
mysql_db                	= cronjob_node
job_executor_enable         = 1
num_threads                 = 2
parallel_requests       	= 2048
num_monitoring_threads		= 1
parallel_monitoring_requests = 128
defer_monitor_jobs_ms       = 0
request_timeout         	= 30
request_max_size        	= 8192
max_failures         		= 15
blocked_subnets             = 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10 127.0.0.0/8
user_db_file_path_scheme	= /var/lib/cron-job.org-data/%u
user_db_file_name_scheme	= joblog-%m-%d.db
user_time_db_file_name_scheme   = timeseries-%y.db
user_agent					= Mozilla/4.0 (compatible)
default_lang                = en
notification_mail_from      = <bounce+%s@cron-job.local>
notification_mail_verp_secret = __VERP_SECRET__
notification_mail_sender    = "cron-job.org OSS" <no-reply@cron-job.local>
notification_mail_project_name = cron-job.org OSS
notification_mail_logo_url  = http://__IP__/logo.png
smtp_server                 = smtp://localhost
webhook_retry_max_attempts  = 3
webhook_retry_base_delay_ms = 2000
webhook_retry_max_delay_ms  = 30000
webhook_retry_queue_max     = 2048
node_id                     = 1
node_service_enable         = 1
master_mysql_host         	= localhost
master_mysql_user         	= cjo_master
master_mysql_pass         	= __MASTER_DB_PASS__
master_mysql_db           	= cronjob_master
node_service_port           = 9090
node_service_interface      = 127.0.0.1
master_service_enable         = 1
master_service_port           = 9091
master_service_interface      = 127.0.0.1
master_service_address        = 127.0.0.1
metrics_enable                = 1
metrics_port                  = 9098
metrics_interface             = 127.0.0.1
CFGEOF
sed -i \
  -e "s|__NODE_DB_PASS__|${NODE_DB_PASS}|g" \
  -e "s|__MASTER_DB_PASS__|${MASTER_DB_PASS}|g" \
  -e "s|__VERP_SECRET__|${VERP_SECRET}|g" \
  -e "s|__IP__|${LOCAL_IP}|g" \
  /etc/cron-job.org/chronos.cfg
chgrp chronos /etc/cron-job.org/chronos.cfg
chmod 640 /etc/cron-job.org/chronos.cfg

# PHP mail() hands off to msmtp (api/Dockerfile ships msmtp-mta with
# the same account shape). No relay is configured by default: point
# `host` at a real SMTP server (and chronos.cfg's smtp_server at the
# same server) before relying on registration/confirmation mail.
cat <<'EOF' >/etc/msmtprc
account        cjo
host           localhost
port           25
tls_starttls   off
auth           off
from           no-reply@cron-job.local

account default: cjo
EOF
chmod 644 /etc/msmtprc
msg_ok "Wrote Configuration"

# Seed a verified admin so the instance is usable before any SMTP
# relay exists (upstream registration requires an emailed
# confirmation link). The insert mirrors UserManager::createAccount
# in api/resources/User.php at the pinned commit — status
# STATUS_VERIFIED (1) instead of STATUS_CREATED, password hash
# sha1(md5(password) . salt) — with a generated password recorded
# only in /root/cron-job-credentials.
msg_info "Seeding Admin Account"
ADMIN_PASSWORD="$(openssl rand -hex 18)"
cat <<'PHEOF' >/root/.cron-job-seed.php
<?php
require '/var/www/cron-job.org/api/config/config.inc.php';
$pdo = new PDO('mysql:host=' . $config['db']['host'] . ';dbname=' . $config['db']['database'],
  $config['db']['user'], $config['db']['password']);
$email = 'admin@cron-job.local';
$stmt = $pdo->prepare('SELECT COUNT(*) FROM `user` WHERE `email` = ?');
$stmt->execute([$email]);
if (intval($stmt->fetchColumn()) === 0) {
  $chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  $salt = '';
  for ($i = 0; $i < intval($config['passwordSaltLength']); $i++) {
    $salt .= $chars[random_int(0, strlen($chars) - 1)];
  }
  $stmt = $pdo->prepare('INSERT INTO `user` '
    . '(`status`,`email`,`password`,`password_salt`,`firstname`,`lastname`,`signup_ip`,`signup_date`,`verification_date`,`timezone`,`lastlogin_lang`) '
    . 'VALUES(1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)');
  $stmt->execute([
    $email,
    sha1(md5($argv[1]) . $salt),
    $salt,
    'Admin',
    'cron-job',
    '127.0.0.1',
    time(),
    time(),
    'UTC',
    'en'
  ]);
}
PHEOF
php /root/.cron-job-seed.php "${ADMIN_PASSWORD}"
rm -f /root/.cron-job-seed.php

umask 077
cat <<EOF >/root/cron-job-credentials
admin_email=admin@cron-job.local
admin_password=${ADMIN_PASSWORD}
master_db_name=cronjob_master
master_db_user=cjo_master
master_db_password=${MASTER_DB_PASS}
node_db_name=cronjob_node
node_db_user=cjo_node
node_db_password=${NODE_DB_PASS}
EOF
umask 022
chmod 600 /root/cron-job-credentials
msg_ok "Seeded Admin Account"

chown -R root:www-data "${API_DIR}" "${FRONTEND_DIR}"
find "${API_DIR}" "${FRONTEND_DIR}" -type d -exec chmod 755 {} \;
find "${API_DIR}" "${FRONTEND_DIR}" -type f -exec chmod 644 {} \;
chmod 640 "${API_DIR}/config/config.inc.php"

msg_info "Creating Updater"
# Used by update_script. Fetches the new upstream commit and builds
# chronos + the frontend in staging BEFORE stopping anything; only
# then are chronos/php-fpm/nginx stopped, the trees swapped and a
# bounded probe (frontend index + the API's executor-nodes.json,
# which queries the master DB) required — otherwise the previous
# chronos binary, frontend and API trees are restored. The version
# marker ~/.cron-job is written only after that verified start.
# Database schema upgrades are NOT applied automatically: upstream
# ships them as one-off files under database/upgrade_*.sql, so review
# those against your databases before relying on a schema change.
cat <<'UPDATE_EOF' >/usr/local/bin/cron-job-update
#!/usr/bin/env bash
set -euo pipefail
SRC_DIR="/opt/cron-job.org/source"
CHRONOS_PREFIX="/opt/chronos"
FRONTEND_DIR="/var/www/cron-job.org/frontend"
API_DIR="/var/www/cron-job.org/api"
MARKER="${HOME:-/root}/.cron-job"

if [[ ! -d "${SRC_DIR}/.git" ]]; then
  echo "refusing to update: ${SRC_DIR} is not a cron-job.org clone" >&2
  exit 1
fi
if [[ ! -f "${API_DIR}/config/config.inc.php" ]]; then
  echo "refusing to update: ${API_DIR}/config/config.inc.php is missing" >&2
  exit 1
fi

# Resolve and fetch the target before anything is stopped.
git -C "${SRC_DIR}" fetch --quiet origin master
target="${1:-}"
if [[ -z "${target}" ]]; then
  target="$(git -C "${SRC_DIR}" rev-parse FETCH_HEAD)"
fi
if [[ ! "${target}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "refusing invalid target commit: ${target}" >&2
  exit 1
fi

PHP_VER="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null || true)"
FPM_UNIT="php${PHP_VER}-fpm"
was_chronos=0
was_fpm=0
was_nginx=0
if systemctl is-active --quiet chronos; then was_chronos=1; fi
if systemctl is-active --quiet "${FPM_UNIT}"; then was_fpm=1; fi
if systemctl is-active --quiet nginx; then was_nginx=1; fi

tmp="$(mktemp -d)"
stopped=0
cleanup_updater() {
  if [[ "${stopped}" -eq 1 ]]; then
    if [[ "${was_chronos}" -eq 1 ]]; then systemctl start chronos 2>/dev/null || true; fi
    if [[ "${was_fpm}" -eq 1 ]]; then systemctl start "${FPM_UNIT}" 2>/dev/null || true; fi
    if [[ "${was_nginx}" -eq 1 ]]; then systemctl start nginx 2>/dev/null || true; fi
  fi
  rm -rf "${tmp}"
}
trap cleanup_updater EXIT

# Stage a copy of the source at the target commit and build there.
stage="${tmp}/stage"
mkdir -p "${stage}"
cp -a "${SRC_DIR}" "${stage}/src"
rm -rf "${stage}/src/frontend/node_modules" "${stage}/src/frontend/build" "${stage}/src/build"
git -C "${stage}/src" checkout --quiet "${target}"
git -C "${stage}/src" submodule update --init --depth 1 chronos/cctz chronos/json
if [[ ! -f "${stage}/src/frontend/src/utils/Config.js" && -f "${SRC_DIR}/frontend/src/utils/Config.js" ]]; then
  cp "${SRC_DIR}/frontend/src/utils/Config.js" "${stage}/src/frontend/src/utils/Config.js"
fi

build_dir="${tmp}/chronos-build"
prefix="${tmp}/prefix"
mkdir -p "${build_dir}/mysql-compat"
ln -sf "$(ldconfig -p | awk '/libmariadb\.so/{print $NF; exit}')" "${build_dir}/mysql-compat/libmysqlclient.so"
cmake -S "${stage}/src" -B "${build_dir}" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="${prefix}" \
  -DMySQLClient_INCLUDE_DIRS=/usr/include/mariadb \
  -DMySQLClient_LIBRARIES="${build_dir}/mysql-compat/libmysqlclient.so"
cmake --build "${build_dir}" -j"$(nproc)"
cmake --install "${build_dir}"
if [[ ! -x "${prefix}/bin/chronos" ]]; then
  echo "ERROR: staged chronos binary missing; refusing to update" >&2
  exit 1
fi

cd "${stage}/src/frontend"
npm ci --no-audit --no-fund
npm run build
if [[ ! -f build/index.html ]]; then
  echo "ERROR: staged frontend build missing; refusing to update" >&2
  exit 1
fi
cp src/resources/logo.png build/

# The live API config (DB credentials + generated secrets) is the
# one operator file in the API tree; carry it into the new tree.
cp "${API_DIR}/config/config.inc.php" "${tmp}/config.inc.php"

# Everything below replaces the live trees; the previous trees are
# kept under ${tmp}/prev until the probe passes.
prev="${tmp}/prev"
mkdir -p "${prev}"
stopped=1
systemctl stop chronos 2>/dev/null || true
systemctl stop "${FPM_UNIT}" 2>/dev/null || true
systemctl stop nginx 2>/dev/null || true

mv "${CHRONOS_PREFIX}/bin/chronos" "${prev}/chronos"
mv "${CHRONOS_PREFIX}/lib/libchronos-protocol.so" "${prev}/libchronos-protocol.so"
mv "${FRONTEND_DIR}" "${prev}/frontend"
mv "${API_DIR}" "${prev}/api"
mv "${prefix}/bin/chronos" "${CHRONOS_PREFIX}/bin/chronos"
mv "${prefix}/lib/libchronos-protocol.so" "${CHRONOS_PREFIX}/lib/libchronos-protocol.so"
mv "${stage}/src/frontend/build" "${FRONTEND_DIR}"
mv "${stage}/src/api" "${API_DIR}"
rm -rf "${API_DIR}/docker"
cp "${tmp}/config.inc.php" "${API_DIR}/config/config.inc.php"
chgrp www-data "${API_DIR}/config/config.inc.php"
chmod 640 "${API_DIR}/config/config.inc.php"
chown -R root:www-data "${API_DIR}" "${FRONTEND_DIR}"
find "${API_DIR}" "${FRONTEND_DIR}" -type d -exec chmod 755 {} \;
find "${API_DIR}" "${FRONTEND_DIR}" -type f -exec chmod 644 {} \;
chmod 640 "${API_DIR}/config/config.inc.php"

if [[ "${was_chronos}" -eq 1 ]]; then systemctl start chronos; fi
if [[ "${was_fpm}" -eq 1 ]]; then systemctl start "${FPM_UNIT}"; fi
if [[ "${was_nginx}" -eq 1 ]]; then systemctl start nginx; fi

if [[ "${was_chronos}" -eq 1 || "${was_fpm}" -eq 1 || "${was_nginx}" -eq 1 ]]; then
  healthy=0
  for _ in $(seq 1 30); do
    if curl -fsS --max-time 3 http://127.0.0.1/api/executor-nodes.json >/dev/null 2>&1 &&
      curl -fsS --max-time 3 http://127.0.0.1/ 2>/dev/null | grep -q 'id="root"'; then
      healthy=1
      break
    fi
    sleep 2
  done
  if [[ "${healthy}" != "1" ]]; then
    echo "ERROR: updated cron-job.org did not answer the startup probe; restoring previous trees" >&2
    systemctl stop chronos "${FPM_UNIT}" nginx 2>/dev/null || true
    rm -rf "${CHRONOS_PREFIX}/bin/chronos" "${CHRONOS_PREFIX}/lib/libchronos-protocol.so" "${FRONTEND_DIR}" "${API_DIR}"
    mv "${prev}/chronos" "${CHRONOS_PREFIX}/bin/chronos"
    mv "${prev}/libchronos-protocol.so" "${CHRONOS_PREFIX}/lib/libchronos-protocol.so"
    mv "${prev}/frontend" "${FRONTEND_DIR}"
    mv "${prev}/api" "${API_DIR}"
    if [[ "${was_chronos}" -eq 1 ]]; then systemctl start chronos 2>/dev/null || true; fi
    if [[ "${was_fpm}" -eq 1 ]]; then systemctl start "${FPM_UNIT}" 2>/dev/null || true; fi
    if [[ "${was_nginx}" -eq 1 ]]; then systemctl start nginx 2>/dev/null || true; fi
    stopped=0
    exit 1
  fi
fi

stopped=0
git -C "${SRC_DIR}" checkout --quiet "${target}" || echo "WARN: could not refresh ${SRC_DIR} to ${target}" >&2
printf '%s\n' "${target}" >"${MARKER}"
echo "Installed cron-job.org ${target}"
UPDATE_EOF
chmod 755 /usr/local/bin/cron-job-update
msg_ok "Created Updater"

msg_info "Creating chronos Service"
cat <<'EOF' >/etc/systemd/system/chronos.service
[Unit]
Description=cron-job.org chronos executor
After=network.target mariadb.service redis-server.service
Wants=network.target

[Service]
Type=simple
User=chronos
Group=chronos
Environment=LC_ALL=en_US.utf8
ExecStart=/opt/chronos/bin/chronos /etc/cron-job.org/chronos.cfg
Restart=on-failure
RestartSec=1s
LimitNOFILE=65535
ProtectSystem=strict
ReadWritePaths=/var/lib/cron-job.org-data
PrivateTmp=true
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created chronos Service"

# nginx collapses upstream's compose `www` + `frontend` services
# (docker/www/default.conf routes /api to the php-fpm API and /
# to the built frontend) into this single vhost.
msg_info "Creating Nginx VirtualHost"
PHP_SOCK=$(get_php_fpm_socket)
cat <<'EOF' >/etc/nginx/sites-available/cron-job
server {
    listen 80;
    server_name _;
    root /var/www/cron-job.org/frontend;
    index index.html;

    add_header X-Frame-Options "SAMEORIGIN";
    add_header X-Content-Type-Options "nosniff";
    client_max_body_size 16m;

    location / {
        try_files $uri $uri/ /index.html;
    }

    location /api {
        fastcgi_split_path_info ^(/api)(/.+)$;
        fastcgi_pass unix:__PHP_SOCK__;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME /var/www/cron-job.org/api/index.php;
        fastcgi_param PATH_INFO $fastcgi_path_info;
        fastcgi_read_timeout 300;
    }

    location ~ /\..* {
        deny all;
    }

    error_log /var/log/nginx/cron-job_error.log;
    access_log /var/log/nginx/cron-job_access.log combined;
}
EOF
sed -i "s|__PHP_SOCK__|${PHP_SOCK}|" /etc/nginx/sites-available/cron-job
nginx_enable_site cron-job
msg_ok "Created Nginx VirtualHost"

# The version marker is written only after a verified start: the
# bounded probe proves nginx serves the built frontend and the PHP
# API answers executor-nodes.json (which reads the master `node`
# table seeded above), with chronos active alongside.
msg_info "Starting Services"
PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')
$STD systemctl enable --now chronos redis-server "php${PHP_VER}-fpm" nginx
healthy=0
for _ in $(seq 1 30); do
  if systemctl is-active --quiet chronos &&
    curl -fsS --max-time 3 http://127.0.0.1/api/executor-nodes.json >/dev/null 2>&1 &&
    curl -fsS --max-time 3 http://127.0.0.1/ 2>/dev/null | grep -q 'id="root"'; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  msg_error "cron-job.org did not answer the startup probe; check journalctl -u chronos -u nginx and /var/log/nginx/cron-job_error.log"
  exit 1
fi
printf '%s\n' "${CJO_COMMIT}" >"${HOME:-/root}/.cron-job"
msg_ok "Started Services"

motd_ssh
customize
cleanup_lxc
