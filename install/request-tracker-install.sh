#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://requesttracker.com/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. Debian 13 (trixie) ships only RT 5.0.7 as
# request-tracker5; request-tracker6 (6.0.3) is an ITP filed 2026-08 and is
# not in stable, so the current RT 6.0.4 is installed from the official
# bestpractical.com tarball instead of apt.
# SHA-256 verified against the downloaded tarball on 2026-12-15:
#   0db34899b0462e63c15d0cb23308deac1fe0b84104c65c1e528fedeb52fc33e3
RT_VERSION="6.0.4"
RT_SHA256="0db34899b0462e63c15d0cb23308deac1fe0b84104c65c1e528fedeb52fc33e3"
RT_TARBALL="rt-${RT_VERSION}.tar.gz"
RT_URL="https://download.bestpractical.com/pub/rt/release/${RT_TARBALL}"
# One private scratch dir for the tarball, the build tree and the one-time
# root-password file. Fixed /tmp paths would let a local user plant files
# (e.g. a GNUmakefile, which GNU make prefers over Makefile) that root
# would extract into and build. mktemp -d creates a 0700 dir atomically.
WORK_DIR="$(mktemp -d /tmp/rt-build.XXXXXX)"
BUILD_DIR="${WORK_DIR}/src"
RT_ROOT_PASS_FILE="${WORK_DIR}/rt-root-password"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  apache2 \
  libapache2-mod-fcgid \
  ca-certificates \
  curl \
  cpanminus \
  gcc \
  libc6-dev \
  libexpat1-dev \
  libmariadb-dev \
  libmariadb-dev-compat \
  libssl-dev \
  make \
  perl \
  tar \
  unzip
msg_ok "Installed Dependencies"

# setup_mariadb installs mariadb-server + mariadb-client; the client
# availability check must therefore run after it, not before.
setup_mariadb

msg_info "Checking MariaDB Availability"
if ! command -v mariadb >/dev/null 2>&1 && ! command -v mysql >/dev/null 2>&1; then
  msg_error "MariaDB client not found after setup_mariadb; cannot configure the RT database."
  exit 1
fi
msg_ok "Checked MariaDB Availability"

MARIADB_DB_NAME="rt6" MARIADB_DB_USER="rt_user" setup_mariadb_db

msg_info "Downloading Request Tracker ${RT_VERSION}"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --remove-on-error -o "${WORK_DIR}/${RT_TARBALL}" "${RT_URL}"
echo "${RT_SHA256}  ${WORK_DIR}/${RT_TARBALL}" | sha256sum -c - >/dev/null ||
  {
    msg_error "SHA-256 verification failed for downloaded RT tarball; refusing to install."
    rm -f "${WORK_DIR}/${RT_TARBALL}"
    exit 1
  }
msg_ok "Downloaded Request Tracker ${RT_VERSION}"

msg_info "Extracting Request Tracker"
extract_cleanup() { rm -rf "${WORK_DIR}" 2>/dev/null || true; }
mkdir -p "${BUILD_DIR}"
if ! tar -xzf "${WORK_DIR}/${RT_TARBALL}" --strip-components=1 -C "${BUILD_DIR}" || [[ ! -x ${BUILD_DIR}/configure ]]; then
  msg_error "Failed to extract RT tarball."
  extract_cleanup
  exit 1
fi
msg_ok "Extracted Request Tracker"

pushd "${BUILD_DIR}" >/dev/null || exit 1
# catch_errors installed the framework on_exit handler as the EXIT trap;
# chain (do not replace) it: clean the workspace, then re-enter exit with
# the original status so on_exit still sees and reports it.
rt_exit_cleanup() {
  local _rc=$?
  popd >/dev/null 2>&1 || true
  extract_cleanup
  trap - EXIT
  if declare -f on_exit >/dev/null 2>&1; then
    # on_exit reads $? as the exit code, so restore it before calling:
    # a helper returning _rc sets $? without tripping set -e (condition
    # context), and both branches reach on_exit with $? == _rc. The
    # framework on_exit then exits with that code itself.
    _rt_set_rc() { return "$_rc"; }
    if _rt_set_rc; then
      on_exit
    else
      on_exit
    fi
  fi
  exit "$_rc"
}
trap 'rt_exit_cleanup' EXIT

msg_info "Configuring Request Tracker"
if [[ ! -x ./configure ]]; then
  msg_error "Missing configure script in extracted RT sources."
  exit 1
fi
if ! ./configure \
  --prefix=/opt/rt6 \
  --with-db-type=MariaDB \
  --with-web-handler=fastcgi \
  --with-web-user=www-data \
  --with-web-group=www-data \
  --with-rt-group=www-data \
  --with-db-database=rt6 \
  --with-db-rt-user=rt_user; then
  msg_error "Configuring Request Tracker failed."
  exit 1
fi
msg_ok "Configured Request Tracker"

msg_info "Installing Perl Dependencies"
# Plain `make fixdeps`/`make testdeps` pass no flags, so
# rt-test-dependencies defaults to SQLite and never installs or checks
# DBD::mysql; the MariaDB database setup would then fail at runtime. Use
# --with-mariadb --with-fastcgi for both, via cpanminus
# (RT_FIX_DEPS_CMD=cpanm): only cpanm/cpm honor the DBD::mysql version
# range (>= 2.1018, != 4.042, < 5.001), the CPAN shell ignores ranges.
# RT_FIX_DEPS_CMD also skips the check_cpan() path in resolve_dep().
if ! RT_FIX_DEPS_CMD=cpanm perl sbin/rt-test-dependencies --install --with-mariadb --with-fastcgi; then
  msg_error "Installing Perl dependencies for RT failed."
  exit 1
fi
if ! perl sbin/rt-test-dependencies --with-mariadb --with-fastcgi; then
  msg_error "Perl dependency check for RT still failing after fixdeps."
  exit 1
fi
msg_ok "Installed Perl Dependencies"

msg_info "Installing Request Tracker"
if ! make install; then
  msg_error "Installing Request Tracker failed."
  exit 1
fi
msg_ok "Installed Request Tracker"

# Site configuration. RT_SiteConfig.pm is the only file that survives
# `make install` on upgrade (it is only installed when absent), so all
# site-specific settings live here. The database password comes from
# setup_mariadb_db (also saved to ~/request-tracker.creds by core).
# WebSecureCookies is disabled because this LXC serves plain HTTP on
# port 80 by default; enable TLS in front of Apache and set it back to 1
# (with WebPort 443 if applicable) for production use.
# Default WebDomain: an explicit var_rt_web_domain wins, then an IP passed
# in the environment, then the container's own first IP address (IPv4
# preferred, IPv6 when the container has no IPv4). The host sets IP as a
# non-exported shell variable, so ${IP:-localhost} alone always resolved
# to localhost inside the container; derive the address here instead so
# WebDomain/WebBaseURL point at the container.
RT_WEB_DOMAIN="${var_rt_web_domain:-${IP:-}}"
if [[ -z "$RT_WEB_DOMAIN" ]]; then
  RT_WEB_DOMAIN="$(hostname -I 2>/dev/null | awk '{addr6=""; for (i=1; i<=NF; i++) { if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit} if ($i ~ /:/ && addr6 == "") addr6=$i } if (addr6 != "") print addr6}')"
fi
RT_WEB_DOMAIN="${RT_WEB_DOMAIN:-localhost}"
# Accept a bracketed IPv6 literal from the environment too: WebDomain
# stores the bare address; brackets are only for URLs (RT_WEB_URL_HOST).
RT_WEB_DOMAIN="${RT_WEB_DOMAIN#[}"
RT_WEB_DOMAIN="${RT_WEB_DOMAIN%]}"
if [[ "$RT_WEB_DOMAIN" == *:* ]]; then
  if [[ ! "$RT_WEB_DOMAIN" =~ ^[0-9A-Fa-f:.]+$ ]]; then
    msg_warn "Invalid RT_WEB_DOMAIN '${RT_WEB_DOMAIN}', falling back to localhost."
    RT_WEB_DOMAIN="localhost"
  fi
elif [[ ! "$RT_WEB_DOMAIN" =~ ^[A-Za-z0-9._-]+$ ]]; then
  msg_warn "Invalid RT_WEB_DOMAIN '${RT_WEB_DOMAIN}', falling back to localhost."
  RT_WEB_DOMAIN="localhost"
fi
RT_WEB_URL_HOST="${RT_WEB_DOMAIN}"
if [[ "$RT_WEB_DOMAIN" == *:* ]]; then
  RT_WEB_URL_HOST="[${RT_WEB_DOMAIN}]"
fi

msg_info "Writing RT Site Configuration"
cat >/opt/rt6/etc/RT_SiteConfig.pm <<SITEEOF
use utf8;
Set( \$rtname, '${RT_WEB_DOMAIN}' );
Set( \$WebDomain, '${RT_WEB_DOMAIN}' );
Set( \$WebPort, 80 );
Set( \$WebBaseURL, 'http://${RT_WEB_URL_HOST}' );
Set( \$WebSecureCookies, 0 );
Set( \$DatabaseType, 'MariaDB' );
Set( \$DatabaseHost, 'localhost' );
Set( \$DatabaseName, 'rt6' );
Set( \$DatabaseUser, 'rt_user' );
Set( \$DatabasePassword, '${MARIADB_DB_PASS}' );
Set( \$DatabaseAdmin, 'root' );
1;
SITEEOF
chmod 0640 /opt/rt6/etc/RT_SiteConfig.pm
chown root:www-data /opt/rt6/etc/RT_SiteConfig.pm 2>/dev/null || chown root:root /opt/rt6/etc/RT_SiteConfig.pm
msg_ok "Wrote RT Site Configuration"

# One-time RT superuser password: rt-setup-database creates the `root`
# user with the upstream default (`password`) unless --root-password-file
# is given. Generate a random password, hand it over via a 0600 file, and
# keep a root-only copy for the operator. Never use the upstream default.
RT_ROOT_PASS_DEST="/root/.rt-root-password"
{
  umask 077
  openssl rand -base64 18 | tr -dc 'a-zA-Z0-9' | head -c 20 >"${RT_ROOT_PASS_FILE}"
}
chmod 0600 "${RT_ROOT_PASS_FILE}"
install -m 0600 "${RT_ROOT_PASS_FILE}" "${RT_ROOT_PASS_DEST}"

msg_info "Initializing Request Tracker Database"
if ! /opt/rt6/sbin/rt-setup-database --action init --skip-create --dba-user root --root-password-file "${RT_ROOT_PASS_FILE}" </dev/null; then
  msg_error "Initializing the RT database failed."
  rm -f "${RT_ROOT_PASS_FILE}"
  exit 1
fi
rm -f "${RT_ROOT_PASS_FILE}"
msg_ok "Initialized Request Tracker Database"

msg_info "Configuring Apache"
# mod_fcgid requires the prefork MPM (docs/web_deployment.pod); switch the
# dedicated LXC from the Debian default event MPM.
$STD a2dismod mpm_event >/dev/null 2>&1 || true
$STD a2dismod mpm_worker >/dev/null 2>&1 || true
$STD a2enmod mpm_prefork >/dev/null 2>&1 || true
$STD a2enmod fcgid >/dev/null 2>&1 || true
$STD a2enmod setenvif >/dev/null 2>&1 || true
# mod_speling and mod_cache are documented to break RT; make sure they
# are off even if a base image enabled them.
$STD a2dismod speling >/dev/null 2>&1 || true
$STD a2dismod cache >/dev/null 2>&1 || true

mkdir -p /var/log/apache2 /opt/rt6/var/log
cat >/etc/apache2/sites-available/request-tracker.conf <<'VHOSTEOF'
<VirtualHost *:80>
    ServerAdmin webmaster@localhost
    AddDefaultCharset UTF-8

    FcgidMaxRequestLen 1073741824
    FcgidBusyTimeout 300

    ScriptAlias / /opt/rt6/sbin/rt-server.fcgi/

    DocumentRoot "/opt/rt6/share/html"
    <Directory "/opt/rt6/share/html">
        Require all granted
    </Directory>
    <Location />
        Require all granted
        Options +ExecCGI
        AddHandler fcgid-script fcgi
    </Location>

    ErrorLog /var/log/apache2/request-tracker_error.log
    CustomLog /var/log/apache2/request-tracker_access.log combined
</VirtualHost>
VHOSTEOF

$STD a2dissite 000-default.conf >/dev/null 2>&1 || true
$STD a2ensite request-tracker.conf
if ! apache2ctl configtest; then
  msg_error "Apache configuration test failed for Request Tracker."
  exit 1
fi
msg_ok "Configured Apache"

msg_info "Starting Apache"
# `enable --now` only starts the unit when it is inactive; Debian normally
# starts apache2 during the package install above, so the new MPM/vhost
# written above would never load. Enable, then restart unconditionally.
# Separate || guards (not `enable && restart || error`, SC2015): each
# failure must be reported on its own.
$STD systemctl enable apache2 || {
  msg_error "Failed to enable apache2; check journalctl -u apache2."
  exit 1
}
$STD systemctl restart apache2 || {
  msg_error "Failed to start apache2; check journalctl -u apache2."
  exit 1
}
msg_ok "Started Apache"

popd >/dev/null || true
extract_cleanup

msg_info "Request Tracker Ready (Patience)"
msg_ok "Request Tracker is ready at http://${RT_WEB_URL_HOST}/ — superuser 'root', one-time password in ${RT_ROOT_PASS_DEST} (mode 0600). Change it immediately after first login."

motd_ssh
customize
cleanup_lxc
