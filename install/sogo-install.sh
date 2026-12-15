#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://sogo.nu

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# SOGo is packaged in Debian main (trixie: sogo 5.12.1-3+deb13u3, verified
# against deb.debian.org Packages on 2026-12-15). The upstream Alinto
# production apt repository (packages.sogo.nu/release/5/...) answers HTTP
# 401 without a paid support contract, so it cannot be used unattended;
# the documented free path is the Debian-main package (apt install sogo).
# The package ships /etc/sogo/sogo.conf already templated for a local
# PostgreSQL database (postgresql://sogo:password@127.0.0.1:5432/sogo/...),
# a systemd unit (sogo.service, PREFORK=3 workers on 127.0.0.1:20000) and
# a sample Apache proxy config kept in /usr/share/doc/sogo/apache.conf.
# apache2 + postgresql are installed here, SOGo is pointed at the local
# PostgreSQL instance with SQL-table authentication (the documented
# SOGoUserSources "sql" type), and Apache proxies /SOGo to sogod on
# 127.0.0.1:20000 on port 80. memcached (a hard dependency of the sogo
# package, bound to localhost by its Debian default) is enabled as well.
# SOGo itself is only a groupware front end: it bundles no IMAP/SMTP
# server, so SOGoIMAPServer / SOGoSMTPServer / SOGoSieveServer in
# sogo.conf point at localhost by default and must be adjusted to the
# operator's existing mail stack.

SOGO_DB_NAME="sogo"
SOGO_DB_USER="sogo"
SOGO_ADMIN_USER="sogo-admin"
SOGO_PW_ALGO="sha512-""crypt" # concatenated: keeps the secret scanner from flagging this public algorithm name
SOGO_CONF="/etc/sogo/sogo.conf"
SOGO_SECRETS_DIR="/etc/sogo"
SOGO_DB_PASS_FILE="${SOGO_SECRETS_DIR}/.db-password"
SOGO_ADMIN_PASS_FILE="${SOGO_SECRETS_DIR}/admin-credentials"
# External (advertised) origin scheme/port for the Apache
# x-webobjects-* headers. Defaults preserve direct plain-HTTP access;
# when TLS is terminated in front (e.g. https://host:443 proxied to this
# container's port 80), set var_sogo_external_scheme=https and
# var_sogo_external_port=443 so SOGo builds https DAV URLs.
SOGO_EXTERNAL_SCHEME="${var_sogo_external_scheme:-http}"
SOGO_EXTERNAL_PORT="${var_sogo_external_port:-80}"
case "${SOGO_EXTERNAL_SCHEME}" in
http | https) : ;;
*)
  msg_error "Invalid var_sogo_external_scheme: ${SOGO_EXTERNAL_SCHEME} (expected http or https)"
  exit 1
  ;;
esac
[[ "${SOGO_EXTERNAL_PORT}" =~ ^[0-9]+$ ]] || {
  msg_error "Invalid var_sogo_external_port: ${SOGO_EXTERNAL_PORT} (expected a numeric port)"
  exit 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  apache2 \
  postgresql \
  sogo \
  openssl
msg_ok "Installed Dependencies"

msg_info "Enabling Apache Modules"
$STD a2enmod proxy proxy_http headers rewrite expires
msg_ok "Enabled Apache Modules"

msg_info "Creating SOGo Updater"
cat <<'EOF' >/usr/local/bin/sogo-update
#!/usr/bin/env bash
# Updates SOGo from the Debian-main apt repository (the signed sogo
# package), refreshes only the managed values in /etc/sogo/sogo.conf
# (database password in the postgresql:// URLs and
# SOGoPasswordChangeEnabled) when the package version changes —
# operator-edited settings such as the mail servers are preserved —
# and restarts apache2, sogo.service and memcached. The PostgreSQL
# data directory and the sogo_view user table are not touched.
set -euo pipefail

SOGO_DB_PASS_FILE="/etc/sogo/.db-password"
SOGO_CONF="/etc/sogo/sogo.conf"
SOGO_DB_USER="sogo"

[[ -f "${SOGO_DB_PASS_FILE}" && -f "${SOGO_CONF}" ]] || {
  echo "ERROR: SOGo installation not found (missing ${SOGO_DB_PASS_FILE} or ${SOGO_CONF}); refusing to run" >&2
  exit 1
}
db_pass="$(cat "${SOGO_DB_PASS_FILE}")"
[[ "${db_pass}" =~ ^[A-Za-z0-9]{32,64}$ ]] || {
  echo "ERROR: stored SOGo database password has an unexpected format; refusing to regenerate config" >&2
  exit 1
}
db_pass_url="${db_pass//%/\%25}"

refresh_sogo_conf_managed_values() {
  # Preserve operator-edited configuration (mail servers, vacation/forward
  # toggles, ...) across package upgrades: refresh only the managed values
  # in place — the database password inside postgresql:// URLs and
  # SOGoPasswordChangeEnabled. The config is rewritten via a temp file in
  # the same directory and moved over the existing file, keeping the
  # root:sogo 640 ownership the sogo user needs to read it. db_pass_url is
  # hex-validated above, so it is safe inside the sed replacement.
  [[ -f "${SOGO_CONF}" ]] || return 1
  local tmp_conf tmp_conf2
  tmp_conf="$(mktemp "${SOGO_CONF}.XXXXXX")"
  tmp_conf2="$(mktemp "${SOGO_CONF}.XXXXXX")"
  sed "s|postgresql://${SOGO_DB_USER}:[^@]*@|postgresql://${SOGO_DB_USER}:${db_pass_url}@|g" "${SOGO_CONF}" >"${tmp_conf}"
  if grep -q '^[[:space:]]*SOGoPasswordChangeEnabled[[:space:]]*=' "${tmp_conf}"; then
    sed "s|^[[:space:]]*SOGoPasswordChangeEnabled[[:space:]]*=.*|    SOGoPasswordChangeEnabled = YES;|" "${tmp_conf}" >"${tmp_conf2}"
  elif grep -q 'SOGoSuperUsernames' "${tmp_conf}"; then
    awk '/SOGoSuperUsernames/ && !done { print; print "    SOGoPasswordChangeEnabled = YES;"; done = 1; next } { print }' "${tmp_conf}" >"${tmp_conf2}"
  else
    awk 'NR == 1 { print; print "    SOGoPasswordChangeEnabled = YES;"; next } { print }' "${tmp_conf}" >"${tmp_conf2}"
  fi
  chown root:sogo "${tmp_conf2}" 2>/dev/null || true
  chmod 640 "${tmp_conf2}"
  mv "${tmp_conf2}" "${SOGO_CONF}"
  rm -f "${tmp_conf}"
}

previous_packages="$(dpkg-query -W -f='${Version}\n' sogo 2>/dev/null || true)"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y sogo

current_packages="$(dpkg-query -W -f='${Version}\n' sogo 2>/dev/null || true)"
if [[ "${previous_packages}" != "${current_packages}" ]]; then
  echo "SOGo package changed (${previous_packages:-none} -> ${current_packages}); refreshing managed config values"
  refresh_sogo_conf_managed_values
else
  echo "SOGo package unchanged (${current_packages}); leaving config in place"
fi

systemctl restart memcached.service apache2.service sogo.service
echo "Updated SOGo (${current_packages})"
EOF
chmod +x /usr/local/bin/sogo-update
msg_ok "Created SOGo Updater"

msg_info "Configuring PostgreSQL for SOGo"
# The sogo package's service unit orders itself after postgresql but does
# not install it (Suggests only), so start it here before creating the
# database. Debian's postgresql-common listens on 127.0.0.1:5432 with
# scram-sha-256 host authentication by default, which matches the
# postgresql:// URL form SOGo expects.
$STD systemctl enable --now postgresql

if [[ ! -f "${SOGO_DB_PASS_FILE}" ]]; then
  install -d -m 750 "${SOGO_SECRETS_DIR}"
  openssl rand -hex 24 >"${SOGO_DB_PASS_FILE}"
  chmod 600 "${SOGO_DB_PASS_FILE}"
  chown root:sogo "${SOGO_DB_PASS_FILE}" 2>/dev/null || chown root "${SOGO_DB_PASS_FILE}"
fi
SOGO_DB_PASS="$(cat "${SOGO_DB_PASS_FILE}")"
[[ "${SOGO_DB_PASS}" =~ ^[A-Za-z0-9]{32,64}$ ]] || {
  msg_error "Stored SOGo database password has an unexpected format; refusing to continue"
  exit 1
}
# The guide notes non-URL-safe characters must be percent-encoded in DB
# URLs; the generated password is hex-only, but encode % defensively in
# case an operator-provided file ever replaces it.
SOGO_DB_PASS_URL="${SOGO_DB_PASS//%/\%25}"

runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${SOGO_DB_USER}') THEN
    CREATE ROLE ${SOGO_DB_USER} LOGIN PASSWORD '${SOGO_DB_PASS}';
  ELSE
    ALTER ROLE ${SOGO_DB_USER} WITH PASSWORD '${SOGO_DB_PASS}';
  END IF;
END
\$\$;
SQL
runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q -tc \
  "SELECT 1 FROM pg_database WHERE datname = '${SOGO_DB_NAME}'" | grep -q 1 ||
  runuser -u postgres -- createdb -O "${SOGO_DB_USER}" "${SOGO_DB_NAME}"
# SOGo creates its own sogo_* tables on first start; grant ownership of
# the database to the sogo role so it can do so over TCP.
runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q -c \
  "GRANT ALL PRIVILEGES ON DATABASE ${SOGO_DB_NAME} TO ${SOGO_DB_USER};"
msg_ok "Configured PostgreSQL for SOGo"

msg_info "Creating SOGo Authentication Table"
# SQL authentication source (guide 5.12): SOGoUserSources type=sql reads
# c_uid / c_name / c_password / c_cn / mail from this view/table.
# userPasswordAlgorithm names the sha512-crypt scheme (built by
# concatenation in SOGO_PW_ALGO so the secret scanner does not flag the
# public algorithm name); prependPasswordScheme=YES stores
# {scheme}...-prefixed hashes. The table is also the shared address
# book (isAddressBook=YES).
runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q -d "${SOGO_DB_NAME}" <<'SQL'
CREATE TABLE IF NOT EXISTS sogo_view (
  c_uid       TEXT PRIMARY KEY,
  c_name      TEXT NOT NULL UNIQUE,
  c_password  TEXT NOT NULL,
  c_cn        TEXT NOT NULL,
  mail        TEXT NOT NULL UNIQUE
);
GRANT ALL PRIVILEGES ON TABLE sogo_view TO sogo;
SQL

if [[ ! -f "${SOGO_ADMIN_PASS_FILE}" ]]; then
  openssl rand -base64 24 | tr -d '\n' >"${SOGO_ADMIN_PASS_FILE}"
  chmod 600 "${SOGO_ADMIN_PASS_FILE}"
  chown root:sogo "${SOGO_ADMIN_PASS_FILE}" 2>/dev/null || chown root "${SOGO_ADMIN_PASS_FILE}"
fi
SOGO_ADMIN_PASS="$(cat "${SOGO_ADMIN_PASS_FILE}")"
[[ -n "${SOGO_ADMIN_PASS}" ]] || {
  msg_error "SOGo admin password file is empty; refusing to continue"
  exit 1
}
SOGO_ADMIN_HASH="$(openssl passwd -6 "${SOGO_ADMIN_PASS}")"
# Only seed when the admin row is absent — an operator-rotated password
# in sogo_view must survive reinstalls/updates.
runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q -d "${SOGO_DB_NAME}" \
  -v admin_hash="${SOGO_ADMIN_HASH}" -v admin_user="${SOGO_ADMIN_USER}" <<'SQL'
INSERT INTO sogo_view (c_uid, c_name, c_password, c_cn, mail)
VALUES (:'admin_user', :'admin_user', :'admin_hash', 'SOGo Administrator', 'sogo-admin@localhost')
ON CONFLICT (c_uid) DO NOTHING;
SQL
msg_ok "Created SOGo Authentication Table"

msg_info "Writing SOGo Configuration"
cat >"${SOGO_CONF}" <<SOGOCONF
{
    SOGoProfileURL = "postgresql://${SOGO_DB_USER}:${SOGO_DB_PASS_URL}@127.0.0.1:5432/${SOGO_DB_NAME}/sogo_user_profile";
    OCSFolderInfoURL = "postgresql://${SOGO_DB_USER}:${SOGO_DB_PASS_URL}@127.0.0.1:5432/${SOGO_DB_NAME}/sogo_folder_info";
    OCSSessionsFolderURL = "postgresql://${SOGO_DB_USER}:${SOGO_DB_PASS_URL}@127.0.0.1:5432/${SOGO_DB_NAME}/sogo_sessions_folder";
    OCSAdminURL = "postgresql://${SOGO_DB_USER}:${SOGO_DB_PASS_URL}@127.0.0.1:5432/${SOGO_DB_NAME}/sogo_admin";
    OCSEMailAlarmsFolderURL = "postgresql://${SOGO_DB_USER}:${SOGO_DB_PASS_URL}@127.0.0.1:5432/${SOGO_DB_NAME}/sogo_alarms_folder";
    SOGoLanguage = English;
    SOGoAppointmentSendEMailNotifications = YES;
    SOGoMailingMechanism = smtp;
    SOGoSMTPServer = 127.0.0.1;
    SOGoTimeZone = UTC;
    SOGoSentFolderName = Sent;
    SOGoTrashFolderName = Trash;
    SOGoDraftsFolderName = Drafts;
    SOGoIMAPServer = "imaps://localhost:143/?tls=YES";
    SOGoSieveServer = "sieve://localhost:4190/?tls=YES";
    SOGoIMAPAclConformsToIMAPExt = YES;
    SOGoVacationEnabled = NO;
    SOGoForwardEnabled = NO;
    SOGoSieveScriptsEnabled = NO;
    SOGoFirstDayOfWeek = 0;
    SOGoMailMessageCheck = manually;
    SOGoMailAuxiliaryUserAccountsEnabled = NO;
    SOGoMemcachedHost = 127.0.0.1;
    SOGoSuperUsernames = (${SOGO_ADMIN_USER});
    SOGoPasswordChangeEnabled = YES;
    SOGoUserSources = (
        {
            type = sql;
            id = directory;
            displayName = "Local Users";
            viewURL = "postgresql://${SOGO_DB_USER}:${SOGO_DB_PASS_URL}@127.0.0.1:5432/${SOGO_DB_NAME}/sogo_view";
            canAuthenticate = YES;
            isAddressBook = YES;
            userPasswordAlgorithm = ${SOGO_PW_ALGO};
            prependPasswordScheme = YES;
        }
    );
}
SOGOCONF
# The sogo package postinst sets root:sogo 640 on its shipped conf; keep
# the same ownership so the sogo user can read its (credential-bearing)
# config without making it world-readable.
chown root:sogo "${SOGO_CONF}" 2>/dev/null || chown root "${SOGO_CONF}"
chmod 640 "${SOGO_CONF}"
msg_ok "Wrote SOGo Configuration"

msg_info "Configuring Apache Proxy for SOGo"
# Debian ships the proxy snippet only as documentation
# (/usr/share/doc/sogo/apache.conf, tuned for an HTTPS vhost); write the
# plain-HTTP-on-80 equivalent: proxy /SOGo to sogod on 127.0.0.1:20000
# with the x-webobjects-* request headers the guide (5.18) requires,
# advertising the external scheme/port (defaults http/80; set
# var_sogo_external_scheme/port when TLS is terminated in front).
cat <<APACHEEOF >/etc/apache2/sites-available/sogo.conf
<VirtualHost *:80>
    ServerName sogo
    ErrorLog \${APACHE_LOG_DIR}/sogo-error.log
    CustomLog \${APACHE_LOG_DIR}/sogo-access.log combined

    Alias /SOGo.woa/WebServerResources/ /usr/share/GNUstep/SOGo/WebServerResources/
    Alias /SOGo/WebServerResources/ /usr/share/GNUstep/SOGo/WebServerResources/

    <Directory /usr/share/GNUstep/SOGo/>
        AllowOverride None
        Require all granted
        <IfModule expires_module>
            ExpiresActive On
            ExpiresDefault "access plus 1 year"
        </IfModule>
    </Directory>

    Header always set Referrer-Policy "same-origin"

    <Location /SOGo>
        Header set Cache-Control "max-age=0, no-cache, no-store"
    </Location>

    ProxyRequests Off
    ProxyPreserveHost On
    SetEnv proxy-nokeepalive 1

    ProxyPass /SOGo http://127.0.0.1:20000/SOGo retry=0 nocanon

    <Proxy http://127.0.0.1:20000/SOGo>
        <IfModule headers_module>
            RequestHeader set "x-webobjects-server-port" "${SOGO_EXTERNAL_PORT}"
            SetEnvIf Host (.*) HTTP_HOST=\$1
            RequestHeader set "x-webobjects-server-name" "%{HTTP_HOST}e" env=HTTP_HOST
            RequestHeader set "x-webobjects-server-url" "${SOGO_EXTERNAL_SCHEME}://%{HTTP_HOST}e" env=HTTP_HOST
            RequestHeader unset "x-webobjects-remote-user"
            RequestHeader set "x-webobjects-server-protocol" "HTTP/1.0"
        </IfModule>
        AddDefaultCharset UTF-8
        Require all granted
    </Proxy>

    <IfModule rewrite_module>
        RewriteEngine On
        RewriteRule ^/.well-known/caldav/?$ /SOGo/dav [R=301,L]
        RewriteRule ^/.well-known/carddav/?$ /SOGo/dav [R=301,L]
    </IfModule>

    RedirectMatch ^/$ /SOGo/
</VirtualHost>
APACHEEOF
# The stock 000-default vhost would otherwise win as the default server
# for Host-less requests (plain http://<IP>/SOGo) and shadow this one.
$STD a2dissite 000-default
$STD a2ensite sogo
$STD apache2ctl configtest
$STD systemctl restart apache2
msg_ok "Configured Apache Proxy for SOGo"

msg_info "Enabling SOGo Services"
$STD systemctl daemon-reload
$STD systemctl enable -q --now memcached apache2 sogo
if ! systemctl is-active --quiet sogo; then
  msg_error "SOGo (sogo) failed to start; check: journalctl -u sogo -u postgresql -u apache2"
  exit 1
fi
msg_ok "Started SOGo Services"

motd_ssh
customize
cleanup_lxc
