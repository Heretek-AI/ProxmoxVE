#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://koha-community.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Koha settings. All values can be preset for unattended installs.
#   KOHA_VERSION        Tap package version (default: 26.11.00, the
#                       version pinned by homebrew-tap Formula/koha.rb
#                       and pkg/packages.json; keep in step; "latest"
#                       is rejected because the per-package release
#                       manifest is releases-shaped and tap_pkg_install
#                       latest resolves against packages/artifacts)
#   KOHA_HOST           Listen address for the starman/plack HTTP
#                       server (default: var_koha_host from the ct
#                       script, else 127.0.0.1, the tap formula service
#                       bind; upstream Debian Apache default is port
#                       80 on all interfaces, internal Plack 8080)
#   KOHA_PORT           Listen port (default: var_koha_port from the
#                       ct script, else 18118, the tap registry port)
#   KOHA_ADMIN_USER     First superlibrarian userid (default: koha);
#                       its generated one-time password lands only in
#                       /root/koha-credentials.txt (mode 0600)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package koha-latest rolling release)
# This LXC consumes the Heretek-AI/homebrew-tap standalone koha
# package, an honest text-keg wrapper over the pinned official Koha
# 26.11.00 source tarball. The host side installs the Debian
# koha-perldeps Perl module closure (Koha needs ~170 CPAN modules),
# starman, MariaDB 11+/Debian mariadb-server and idzebra-2.0; the
# launcher renders koha-conf.xml/log4perl.conf/Zebra configs under
# /opt/koha/var/koha/etc from the keg templates and serves upstream
# Debian plack.psgi through starman on loopback /opac and /intranet.
# The installer generates the MariaDB password and all Koha env
# secrets once into the mode-0600 /opt/koha/koha.env (and the generated
# admin password into /root/koha-credentials.txt, mode 0600, root
# only); values are never printed, and an existing env/config file is
# preserved, never regenerated over. Zebra search daemon supervision,
# SIP, RabbitMQ workers and cronjobs are outside this launcher (see the
# notes printed at the end and the catalog entry).
KOHA_VERSION="${KOHA_VERSION:-26.11.00}"
KOHA_HOST="${KOHA_HOST:-${var_koha_host:-127.0.0.1}}"
KOHA_PORT="${KOHA_PORT:-${var_koha_port:-18118}}"
KOHA_ADMIN_USER="${KOHA_ADMIN_USER:-koha}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg. It holds
# the MariaDB password and Koha secrets (encryption/API/Zebra/bcrypt),
# so it is mode 0600 and parsed by the launcher, never sourced as shell.
KOHA_ENV_FILE="/opt/koha/koha.env"
KOHA_VAR_DIR="/opt/koha/var/koha"
KOHA_CONF_FILE="/opt/koha/var/koha/etc/koha-conf.xml"
KOHA_DB_CREDS_FILE="/root/koha-db-credentials.txt"
KOHA_CREDS_FILE="/root/koha-credentials.txt"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Koha's Perl dependency closure follows upstream debian/control
# koha-perldeps (every package exists in Debian 13/trixie); installed
# as a named list so the long apt invocation stays reviewable.
KOHA_PERL_DEPS=(
  libalgorithm-checkdigits-perl
  libalgorithm-munkres-perl
  libanyevent-http-perl
  libanyevent-perl
  libarchive-extract-perl
  libarchive-zip-perl
  libarray-utils-perl
  libauth-googleauth-perl
  libauthen-cas-client-perl
  libbiblio-endnotestyle-perl
  libbusiness-isbn-perl
  libbusiness-issn-perl
  libbytes-random-secure-perl
  libcache-memcached-fast-safe-perl
  libcache-memcached-perl
  libcgi-compile-perl
  libcgi-emulate-psgi-perl
  libcgi-pm-perl
  libcgi-session-driver-memcached-perl
  libcgi-session-perl
  libclass-accessor-perl
  libclass-factory-util-perl
  libclass-inspector-perl
  libclone-perl
  libcrypt-cbc-perl
  libcrypt-eksblowfish-perl
  libcrypt-openssl-bignum-perl
  libcrypt-openssl-rsa-perl
  libdata-ical-perl
  libdate-calc-perl
  libdate-manip-perl
  libdatetime-event-ical-perl
  libdatetime-format-ical-perl
  libdatetime-format-mysql-perl
  libdatetime-perl
  libdatetime-timezone-perl
  libdbd-mysql-perl
  libdbd-sqlite3-perl
  libdbi-perl
  libdbix-class-schema-loader-perl
  libdbix-runsql-perl
  libdevel-cover-perl
  libdigest-sha-perl
  libemail-address-perl
  libemail-date-perl
  libemail-messageid-perl
  libemail-sender-perl
  libemail-stuffer-perl
  libexception-class-perl
  libfile-libmagic-perl
  libfile-slurp-perl
  libfont-ttf-perl
  libgd-barcode-perl
  libgd-perl
  libgetopt-long-descriptive-perl
  libgit-wrapper-perl
  libgraphics-magick-perl
  libgravatar-url-perl
  libhtml-format-perl
  libhtml-fromansi-tiny-perl
  libhtml-parser-perl
  libhtml-scrubber-perl
  libhttp-cookies-perl
  libhttp-message-perl
  libhttp-oai-perl
  libhttp-tiny-perl
  libintl-perl
  libjson-perl
  libjson-validator-perl
  liblibrary-callnumber-lc-perl
  liblingua-ispell-perl
  liblingua-stem-perl
  liblingua-stem-snowball-perl
  liblist-moreutils-perl
  liblocale-currency-format-perl
  liblocale-po-perl
  liblog-log4perl-perl
  liblwp-protocol-https-perl
  libmarc-charset-perl
  libmarc-file-mij-perl
  libmarc-lint-perl
  libmarc-record-perl
  libmarc-xml-perl
  libmodern-perl-perl
  libmodule-bundled-files-perl
  libmodule-cpanfile-perl
  libmodule-load-conditional-perl
  libmodule-pluggable-perl
  libmojo-jwt-perl
  libmojolicious-perl
  libmojolicious-plugin-oauth2-perl
  libmojolicious-plugin-openapi-perl
  libmojolicious-plugin-renderfile-perl
  libmoo-perl
  libnet-cidr-perl
  libnet-ldap-perl
  libnet-netmask-perl
  libnet-oauth2-authorizationserver-perl
  libnet-server-perl
  libnet-sftp-foreign-perl
  libnet-stomp-perl
  libnet-z3950-simpleserver-perl
  libnet-z3950-zoom-perl
  libnumber-format-perl
  libopenoffice-oodoc-perl
  libparallel-forkmanager-perl
  libpdf-api2-perl
  libpdf-fromhtml-perl
  libpdf-reuse-barcode-perl
  libpdf-reuse-perl
  libpdf-table-perl
  libplack-middleware-logwarn-perl
  libplack-middleware-reverseproxy-perl
  libpod-coverage-perl
  libreadonly-perl
  libscalar-list-utils-perl
  libschedule-at-perl
  libsearch-elasticsearch-perl
  libselenium-remote-driver-perl
  libsereal-decoder-perl
  libsereal-encoder-perl
  libsms-send-perl
  libsql-translator-perl
  libstring-random-perl
  libstruct-diff-perl
  libsys-cpu-perl
  libtemplate-perl
  libtemplate-plugin-gettext-perl
  libtemplate-plugin-htmltotext-perl
  libtemplate-plugin-json-escape-perl
  libtemplate-plugin-json-perl
  libtemplate-plugin-stash-perl
  libtest-deep-perl
  libtest-exception-perl
  libtest-harness-perl
  libtest-mockmodule-perl
  libtest-mockobject-perl
  libtest-mocktime-perl
  libtest-nowarnings-perl
  libtest-perltidy-perl
  libtest-simple-perl
  libtest-strict-perl
  libtest-warn-perl
  libtest-www-mechanize-perl
  libtest-yaml-valid-perl
  libtext-bidi-perl
  libtext-csv-encoded-perl
  libtext-csv-perl
  libtext-csv-xs-perl
  libtext-iconv-perl
  libtext-pdf-perl
  libtext-unidecode-perl
  libtime-fake-perl
  libtry-tiny-perl
  libuniversal-can-perl
  liburi-perl
  libuuid-perl
  libwww-csrf-perl
  libwww-perl
  libxml-dumper-perl
  libxml-libxml-perl
  libxml-libxslt-perl
  libxml-rss-perl
  libxml-sax-perl
  libxml-sax-writer-perl
  libxml-simple-perl
  libxml-writer-perl
  libyaml-libyaml-perl
  starman
)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file or starman bind.
koha_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

koha_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! koha_port_valid KOHA_PORT "$KOHA_PORT"; then
  exit 1
fi
if ! koha_host_valid "$KOHA_HOST"; then
  msg_error "Invalid KOHA_HOST value: $KOHA_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$KOHA_VERSION" == "latest" || ! "$KOHA_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$KOHA_VERSION" == *".."* ]]; then
  msg_error "Invalid KOHA_VERSION value: $KOHA_VERSION (expected an exact version such as 26.11.00)"
  exit 1
fi
if [[ ! "$KOHA_ADMIN_USER" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,74}$ ]]; then
  msg_error "Invalid KOHA_ADMIN_USER value: $KOHA_ADMIN_USER (expected 1-75 letters, digits, . _ -)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed non-secret keys below.
koha_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOHA_ENV_FILE" 2>/dev/null | tail -n 1
}

# KOHA_HOST/KOHA_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
koha_env_host() {
  local host=""
  if [[ -s "$KOHA_ENV_FILE" ]]; then
    host="$(koha_env_value KOHA_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$KOHA_HOST" ;;
  *)
    if ! koha_host_valid "$host"; then
      host="$KOHA_HOST"
    fi
    ;;
  esac
  printf '%s\n' "$host"
}

koha_env_port() {
  local port=""
  if [[ -s "$KOHA_ENV_FILE" ]]; then
    port="$(koha_env_value KOHA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$KOHA_PORT" ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KOHA_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
koha_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the Koha OPAC entry script. Once starman/Koha
# accepts requests, GET /opac/opac-main.pl answers 200 (or a 301/302/
# 303 redirect on a fresh/redirected OPAC path); 500 or a connection
# failure keeps the install/update waiting until the deadline.
koha_health_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  200 | 301 | 302 | 303) return 0 ;;
  *) return 1 ;;
  esac
}

koha_wait_for_health() {
  local probe_host port timeout deadline probe_url
  probe_host="$(koha_probe_host "$(koha_env_host)")"
  port="$(koha_env_port)"
  probe_url="http://${probe_host}:${port}/opac/opac-main.pl"
  timeout="${KOHA_PROBE_TIMEOUT:-180}"
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if koha_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the mode-0600 env file once. The caller has already generated
# and exported the secret variables; an existing non-empty file is
# preserved byte-for-byte (never regenerate a DB password or key over
# an existing Koha data directory).
koha_seed_env_file() {
  if [[ -s "$KOHA_ENV_FILE" ]]; then
    msg_info "Existing ${KOHA_ENV_FILE} preserved; secrets not regenerated"
    return 0
  fi
  mkdir -p "$(dirname "$KOHA_ENV_FILE")"
  (
    umask 077
    {
      printf '# Koha service environment (parsed by the koha launcher, mode 0600).\n'
      printf '# Apply edits with: systemctl restart koha\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# DB password breaks the matching MariaDB role, a new encryption key\n'
      printf '# cannot decrypt stored values, and a new bcrypt setting changes\n'
      printf '# pseudonymized transaction hashing.\n'
      printf 'KOHA_DB_HOST=127.0.0.1\n'
      printf 'KOHA_DB_PORT=3306\n'
      printf 'KOHA_DB_NAME=koha\n'
      printf 'KOHA_DB_USER=koha\n'
      printf 'KOHA_DB_PASS=%s\n' "${koha_db_password:?}"
      printf 'KOHA_ZEBRA_PASS=%s\n' "${koha_zebra_password:?}"
      printf 'KOHA_ENCRYPTION_KEY=%s\n' "${koha_encryption_key:?}"
      printf 'KOHA_API_SECRET=%s\n' "${koha_api_secret:?}"
      printf 'KOHA_BCRYPT_SETTINGS=%s\n' "${koha_bcrypt_settings:?}"
      printf 'KOHA_HOST=%s\n' "$KOHA_HOST"
      printf 'KOHA_PORT=%s\n' "$KOHA_PORT"
      printf '# Optional non-secret settings can be appended as KEY=value lines,\n'
      printf '# for example KOHA_MEMCACHED_SERVERS=127.0.0.1:11211 or\n'
      printf '# KOHA_ELASTICSEARCH_SERVERS=localhost:9200.\n'
    } >"$KOHA_ENV_FILE"
  )
  chmod 600 "$KOHA_ENV_FILE"
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the swap,
# config refresh, restart or probe.
koha_rollback_and_probe() {
  if tap_pkg_rollback koha; then
    ln -sf /opt/koha/current/bin/koha /usr/local/bin/koha
    systemctl restart koha || true
    if koha_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /opac/opac-main.pl probe; check journalctl -u koha"
    fi
  else
    msg_error "Rollback failed; check journalctl -u koha"
  fi
}

msg_info "Installing Dependencies"
$STD apt install -y \
  apache2-utils \
  ca-certificates \
  curl \
  fonts-dejavu-core \
  idzebra-2.0 \
  jq \
  openssl \
  pwgen \
  unzip \
  xmlstarlet \
  yaz \
  zstd
msg_ok "Installed base dependencies"

msg_info "Installing Koha Perl module dependencies (koha-perldeps)"
$STD apt install -y "${KOHA_PERL_DEPS[@]}"
msg_ok "Installed Koha Perl dependencies"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (koha-latest / koha-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE. Until the koha standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/koha-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Koha from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"26.11.00":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json; a newer tap build is picked up when
# this script's pin is bumped.
if ! tap_pkg_install koha "$KOHA_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of koha failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=koha); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/koha/current/bin/koha ]]; then
  msg_error "Tap package activated but /opt/koha/current/bin/koha is missing or not executable."
  exit 1
fi
ln -sf /opt/koha/current/bin/koha /usr/local/bin/koha
msg_ok "Installed Koha from the tap ($(koha --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Perl runtime path. In the standalone package
# that is relocated to "perl" from PATH; an absolute path that does not
# exist means the package was not relocated for standalone hosts.
koha_launcher_perl="$(sed -n 's/^KOHA_PERL="\(.*\)"$/\1/p' "$(readlink -f /opt/koha/current/bin/koha)" | head -n 1)"
case "$koha_launcher_perl" in
/*)
  if [[ ! -x "$koha_launcher_perl" ]]; then
    msg_error "Koha launcher points at nonexistent Perl runtime ${koha_launcher_perl}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
perl | "")
  if [[ -z "$koha_launcher_perl" ]]; then
    msg_error "Koha launcher is missing KOHA_PERL; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v perl >/dev/null 2>&1; then
    msg_error "Koha launcher Perl runtime 'perl' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$koha_launcher_perl" >/dev/null 2>&1; then
    msg_error "Koha launcher Perl runtime '${koha_launcher_perl}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset koha_launcher_perl
if ! command -v starman >/dev/null 2>&1; then
  msg_error "starman is not on PATH after installing dependencies; refusing to enable a dead service."
  exit 1
fi

msg_info "Seeding Koha service environment and MariaDB database"
if [[ -s "$KOHA_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the matching MariaDB role, a new encryption key
  # cannot decrypt stored values, and the existing database is
  # preserved. Reuse the existing env file as-is.
  msg_info "Existing ${KOHA_ENV_FILE} preserved; secrets not regenerated"
else
  koha_db_password="$(openssl rand -hex 32)"
  koha_zebra_password="$(openssl rand -hex 16)"
  koha_encryption_key="$(openssl rand -hex 32)"
  koha_api_secret="$(openssl rand -hex 32)"
  # bcrypt settings string for Koha's pseudonymized transactions, the
  # same construction upstream koha-create uses (cost 10, $2a prefix).
  koha_bcrypt_settings="$(htpasswd -bnBC 10 "" kohabootstrap | tr -d ':\n' | sed 's/^\$2y/\$2a/')"
  if [[ -z "$koha_bcrypt_settings" || "$koha_bcrypt_settings" != \$2a\$10\$* ]]; then
    msg_error "Failed to generate bcrypt settings with htpasswd"
    exit 1
  fi
  koha_admin_password="$(openssl rand -hex 16)"
  # Pre-create both credential files mode 0600 so the helper append and
  # operator copy never land in a world-readable file, then enforce the
  # mode again after writing.
  (
    umask 077
    : >"$KOHA_DB_CREDS_FILE"
    : >"$KOHA_CREDS_FILE"
  )
  chmod 600 "$KOHA_DB_CREDS_FILE" "$KOHA_CREDS_FILE"
  MARIADB_DB_NAME="koha" MARIADB_DB_USER="koha" MARIADB_DB_PASS="$koha_db_password" MARIADB_DB_CREDS_FILE="$KOHA_DB_CREDS_FILE" setup_mariadb_db
  chmod 600 "$KOHA_DB_CREDS_FILE"
  koha_seed_env_file
  (
    umask 077
    {
      printf '# Koha operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can log in as the\n'
      printf '# first superlibrarian. Change this password after first login.\n'
      printf 'KOHA_ADMIN_USER=%s\n' "$KOHA_ADMIN_USER"
      printf 'KOHA_ADMIN_PASSWORD=%s\n' "$koha_admin_password"
      printf '# Database credentials are in %s (mode 0600).\n' "$KOHA_DB_CREDS_FILE"
      printf '# Service secrets are in %s (mode 0600).\n' "$KOHA_ENV_FILE"
    } >>"$KOHA_CREDS_FILE"
  )
  chmod 600 "$KOHA_CREDS_FILE"
  unset koha_db_password koha_zebra_password koha_encryption_key koha_api_secret koha_bcrypt_settings koha_admin_password
  msg_ok "Generated Koha secrets into ${KOHA_ENV_FILE} and ${KOHA_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$KOHA_ENV_FILE"

msg_info "Rendering Koha runtime configuration"
if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /opt/koha/current/bin/koha setup; then
  msg_error "Koha config setup failed (launcher/templates missing or env invalid); the service was not enabled."
  exit 1
fi
msg_ok "Rendered Koha configuration under ${KOHA_VAR_DIR}/etc"

msg_info "Initializing Koha database schema (mandatory English/marc21 data)"
if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /opt/koha/current/bin/koha init-db; then
  msg_error "Koha init-db failed; check MariaDB and the installed Perl module closure, then rerun the installer. Service not enabled."
  exit 1
fi
msg_ok "Initialized Koha database schema"

msg_info "Creating first Koha superlibrarian account"
koha_admin_password="$(sed -n 's/^KOHA_ADMIN_PASSWORD=//p' "$KOHA_CREDS_FILE" 2>/dev/null | head -n 1)"
if [[ -z "$koha_admin_password" ]]; then
  msg_error "No generated admin password found in ${KOHA_CREDS_FILE}; cannot create the first superlibrarian. Reinstall or create one manually with koha create-admin."
  exit 1
fi
if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" KOHA_ADMIN_PASSWORD="$koha_admin_password" /opt/koha/current/bin/koha create-admin "$KOHA_ADMIN_USER" MAIN S; then
  unset koha_admin_password
  msg_error "Koha create-admin failed; see journal/logs and retry. Service not enabled."
  exit 1
fi
unset koha_admin_password
msg_ok "Created first Koha superlibrarian (${KOHA_ADMIN_USER}; password only in ${KOHA_CREDS_FILE})"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/koha.service
[Unit]
Description=Koha integrated library system (Plack/starman loopback HTTP)
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=KOHA_VAR=${KOHA_VAR_DIR}
Environment=KOHA_ENV_FILE=${KOHA_ENV_FILE}
ExecStart=/opt/koha/current/bin/koha serve
WorkingDirectory=/opt/koha
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q koha
systemctl restart koha
msg_ok "Created Service"

msg_info "Waiting for Koha OPAC health probe"
if ! koha_wait_for_health; then
  msg_error "Koha did not pass the /opac/opac-main.pl probe within 180 seconds on $(koha_env_host):$(koha_env_port). Check: journalctl -u koha"
  exit 1
fi
msg_ok "Koha health probe passed"

case "$(koha_env_host)" in
127.* | localhost)
  msg_info "Note: Koha binds loopback ($(koha_env_host):$(koha_env_port)) in plain HTTP through starman (the packaged plack.psgi has no TLS listener). For LAN or public use set KOHA_HOST/KOHA_PORT in ${KOHA_ENV_FILE}, put your own TLS reverse proxy in front, and restart: systemctl restart koha."
  ;;
*)
  msg_info "Warning: Koha binds $(koha_env_host):$(koha_env_port) in plain HTTP (no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: Koha's staff interface is /intranet/mainpage.pl and OPAC is /opac/opac-main.pl under the same loopback port; the first staff login is ${KOHA_ADMIN_USER} with the one-time generated password in ${KOHA_CREDS_FILE} (mode 0600, root only) -- change it immediately and delete or protect that copy."
msg_info "Note: the service env and generated secrets persist in ${KOHA_ENV_FILE} (mode 0600) and the rendered koha-conf.xml under ${KOHA_VAR_DIR}/etc (mode 0600); both are preserved across tap updates and restarts. The MariaDB database and user are 'koha' (credentials in ${KOHA_DB_CREDS_FILE}), and init-db/create-admin are idempotent."
msg_info "Note: this installer provisions the Debian Perl module closure (koha-perldeps), starman, MariaDB and idzebra-2.0, but does not supervise the Zebra search daemon, SIP service, RabbitMQ workers or upstream cronjobs. Koha pages serve from MariaDB; catalogue search needs a running Zebra (zebrasrv against ${KOHA_CONF_FILE}) or Elasticsearch configured in that file."

motd_ssh
customize
cleanup_lxc
