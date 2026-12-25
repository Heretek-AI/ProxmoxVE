#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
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

KOHA_DOWNLOAD_INDEX="https://download.koha-community.org/"
KOHA_VERSION="${KOHA_VERSION:-latest}"
KOHA_HOST="${KOHA_HOST:-${var_koha_host:-127.0.0.1}}"
KOHA_PORT="${KOHA_PORT:-${var_koha_port:-18118}}"
KOHA_ADMIN_USER="${KOHA_ADMIN_USER:-koha}"
KOHA_ENV_FILE="/opt/koha/koha.env"
KOHA_VAR_DIR="/opt/koha/var/koha"
KOHA_APP_DIR="/opt/koha/app"
KOHA_CONF_FILE="${KOHA_VAR_DIR}/etc/koha-conf.xml"
KOHA_VERSION_FILE="/opt/koha/version"
KOHA_CREDS_FILE="/root/koha-credentials.txt"
KOHA_DB_CREDS_FILE="/root/koha-db-credentials.txt"

KOHA_PERL_DEPS=(
  libalgorithm-checkdigits-perl
  libanyevent-http-perl
  libanyevent-perl
  libapache-logformat-compiler-perl
  libapache-session-perl
  libarchive-extract-perl
  libarchive-zip-perl
  libauthcas-perl
  libauthen-cas-client-perl
  libbiblio-endnotestyle-perl
  libbusiness-isbn-perl
  libbusiness-issn-perl
  libbytes-random-secure-perl
  libcache-fastmmap-perl
  libcache-memcached-fast-perl
  libcache-memcached-fast-safe-perl
  libcarp-always-perl
  libcgi-compile-perl
  libcgi-emulate-psgi-perl
  libcgi-session-driver-memcached-perl
  libcgi-session-perl
  libcgi-session-serialize-yaml-perl
  libclass-accessor-perl
  libclass-factory-util-perl
  libclass-inspector-perl
  libclass-load-perl
  libclone-perl
  libconvert-basen-perl
  libcrypt-eksblowfish-perl
  libcrypt-gcrypt-perl
  libcrypt-jwt-perl
  libcrypt-random-seed-perl
  libcryptx-perl
  libdata-ical-perl
  libdata-printer-perl
  libdate-calc-perl
  libdate-manip-perl
  libdatetime-event-ical-perl
  libdatetime-event-recurrence-perl
  libdatetime-format-dateparse-perl
  libdatetime-format-ical-perl
  libdatetime-format-mysql-perl
  libdatetime-format-rfc3339-perl
  libdatetime-format-strptime-perl
  libdatetime-format-w3cdtf-perl
  libdatetime-perl
  libdatetime-set-perl
  libdbd-mock-perl
  libdbd-mysql-perl
  libdbi-perl
  libdbix-class-perl
  libdbix-class-schema-loader-perl
  libdbix-runsql-perl
  libdevel-cover-perl
  libdigest-md5-file-perl
  libemail-abstract-perl
  libemail-date-format-perl
  libemail-date-perl
  libemail-messageid-perl
  libemail-mime-perl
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

koha_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Fall through to dotted-quad IPv4 validation.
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
  *) ;;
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
if [[ "$KOHA_VERSION" != "latest" && (! "$KOHA_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$KOHA_VERSION" == *".."*) ]]; then
  msg_error "Invalid KOHA_VERSION value: $KOHA_VERSION"
  exit 1
fi
if [[ ! "$KOHA_ADMIN_USER" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,74}$ ]]; then
  msg_error "Invalid KOHA_ADMIN_USER value: $KOHA_ADMIN_USER (expected 1-75 letters, digits, . _ -)"
  exit 1
fi

koha_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOHA_ENV_FILE" 2>/dev/null | tail -n 1
}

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
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KOHA_PORT"
  fi
  printf '%s\n' "$port"
}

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

koha_health_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

koha_wait_for_health() {
  local probe_host port timeout deadline probe_url
  probe_host="$(koha_probe_host "$(koha_env_host)")"
  port="$(koha_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/opac/opac-main.pl"
    ;;
  *)
    probe_url="${probe_host}:${port}/opac/opac-main.pl"
    ;;
  esac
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
    } >"$KOHA_ENV_FILE"
  )
  chmod 600 "$KOHA_ENV_FILE"
}

koha_stage_templates() {
  local src_dir="$1" tmpl_dir="$2"
  mkdir -p "$tmpl_dir"
  cp -a "${src_dir}/debian/templates/koha-conf-site.xml.in" "${tmpl_dir}/koha-conf.xml"
  cp -a "${src_dir}/debian/templates/log4perl-site.conf.in" "${tmpl_dir}/log4perl.conf"
  local f
  for f in \
    zebra-biblios-dom-site.cfg.in \
    zebra-authorities-dom-site.cfg.in \
    zebra.passwd.in \
    marc21-retrieval-info-auth-dom.xml \
    marc21-retrieval-info-bib-dom.xml \
    plack.psgi; do
    cp -a "${src_dir}/debian/templates/${f}" "${tmpl_dir}/${f}"
  done
}

koha_write_runtime_files() {
  local app_dir="$1" var_default="$2" launcher_path="$3" version="$4"
  cat >"${app_dir}/koha-admin.pl" <<'KOHAADMIN'
#!/usr/bin/env perl
use strict;
use warnings;
use C4::Context;
use C4::Installer;
use Koha;
use Koha::Database;
use Koha::Libraries;
use Koha::Library;
use Koha::Patrons;
use Koha::Patron;
use Koha::Patron::Categories;
use Koha::Patron::Category;

my $command = shift @ARGV // 'init-db';

sub koha_fail {
  print STDERR "koha-admin: $_[0]\n";
  exit 1;
}

if ( $command eq 'init-db' ) {
    my $dbh = C4::Context->dbh;
    my $count = $dbh->selectrow_array(
        q{SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()}
    );
    koha_fail("could not determine existing table count for the selected database; refusing to initialize")
        unless defined $count && $count =~ /\A\d+\z/;
    unless ( $count == 0 ) {
        if ( $count >= 70 ) {
            my $version = eval { C4::Context->preference('Version') };
            if ($version) {
                print "koha: database schema already initialized (Version $version)\n";
                exit 0;
            }
            koha_fail("database has $count tables but no Koha Version preference; refusing to overwrite");
        }
        koha_fail("database has $count existing tables; refusing to initialize against a nonempty database");
    }
    my $installer = C4::Installer->new;
    my $error     = $installer->load_db_schema;
    koha_fail("load_db_schema failed: $error") if $error;
    $installer->set_marcflavour_syspref('marc21');
    my $base = C4::Context->config('intranetdir') . '/installer/data/mysql';
    my @files;
    for my $dir ( "$base/en/mandatory", "$base/en/marcflavour/marc21/mandatory" ) {
        opendir( my $dh, $dir ) or koha_fail("cannot open $dir: $!");
        for my $name ( sort readdir $dh ) {
            next if $name =~ /^\./ || $name !~ /\.(?:sql|yml)$/;
            push @files, "$dir/$name";
        }
        closedir $dh;
    }
    my ( $fwk_language, $list ) = $installer->load_sql_in_order( 'en', [], @files );
    for my $level (@$list) {
        for my $entry ( @{ $level->{fwklist} } ) {
            koha_fail("loading $entry->{fwkname} failed: $entry->{error}") if $entry->{error};
        }
    }
    $installer->set_version_syspref;
    $installer->set_languages_syspref('en');
    print "koha: database schema initialized\n";
    exit 0;
}

if ( $command eq 'create-admin' ) {
    my ( $userid, $branchcode, $categorycode ) = @ARGV;
    $userid       //= 'koha';
    $branchcode   //= 'MAIN';
    $categorycode //= 'S';
    my $password = $ENV{KOHA_ADMIN_PASSWORD};
    koha_fail('usage: koha-admin.pl create-admin <userid> [branchcode] [categorycode] (password via KOHA_ADMIN_PASSWORD)')
        unless $userid && $password;
    my $existing = Koha::Patrons->search( { flags => 1 } )->count;
    if ($existing) {
        print "koha: a superlibrarian patron already exists; leaving accounts unchanged\n";
        exit 0;
    }
    my $library = Koha::Libraries->find($branchcode);
    if ( !$library ) {
        $library = Koha::Library->new(
            { branchcode => $branchcode, branchname => 'Main Library' }
        )->store;
    }
    my $category = Koha::Patron::Categories->find($categorycode);
    if ( !$category ) {
        $category = Koha::Patron::Category->new(
            {
                categorycode          => $categorycode,
                description           => 'Staff',
                overduenoticerequired => 0,
                category_type         => 'S',
                default_privacy       => 'default',
                enrolmentperiod       => 99,
            }
        )->store;
    }
    my %patron_data = (
        surname      => 'Koha',
        firstname    => 'Administrator',
        cardnumber   => $userid,
        branchcode   => $branchcode,
        categorycode => $categorycode,
        userid       => $userid,
        privacy      => 'default',
        address      => '',
        city         => '',
        flags        => 1,
    );
    $patron_data{dateexpiry} = $category->get_expiry_date( $patron_data{dateenrolled} );
    my $patron = Koha::Patron->new( \%patron_data )->store;
    $patron->set_password( { password => $password, skip_validation => 1 } );
    print "koha: created superlibrarian patron $userid\n";
    exit 0;
}

koha_fail("unknown command: $command");
KOHAADMIN
  chmod 755 "${app_dir}/koha-admin.pl"

  cat >"$launcher_path" <<'KOHALAUNCHER'
#!/usr/bin/env bash
set -euo pipefail

KOHA_VERSION="__VERSION__"
KOHA_APP="__APP_DIR__"
KOHA_SRC="$KOHA_APP/koha-src"
KOHA_TEMPLATES="$KOHA_APP/templates"
KOHA_HELPER="$KOHA_APP/koha-admin.pl"
KOHA_PERL="perl"
KOHA_STARMAN="starman"
KOHA_VAR_DEFAULT="__VAR__"

KOHA_VAR="${KOHA_VAR:-$KOHA_VAR_DEFAULT}"
KOHA_CONF_DIR="$KOHA_VAR/etc"
KOHA_CONF="$KOHA_CONF_DIR/koha-conf.xml"
KOHA_LOG_DIR="$KOHA_VAR/log"
KOHA_HOST="${KOHA_HOST:-127.0.0.1}"
KOHA_PORT="${KOHA_PORT:-18118}"
KOHA_WORKERS="${KOHA_WORKERS:-2}"

koha_usage() {
  cat <<'USAGE'
Usage: koha [setup|init-db|create-admin|upgrade-db|serve|--version|--help]
USAGE
}

koha_die() {
  printf 'koha: %s\n' "$*" >&2
  exit 1
}

koha_load_env() {
  if [[ -n "${KOHA_ENV_FILE:-}" ]]; then
    [[ -f "$KOHA_ENV_FILE" ]] || koha_die "KOHA_ENV_FILE is not a regular file: $KOHA_ENV_FILE"
    local env_mode=""
    env_mode="$(stat -c '%a' -- "$KOHA_ENV_FILE")" || koha_die "cannot stat KOHA_ENV_FILE: $KOHA_ENV_FILE"
    [[ "${env_mode: -2}" == "00" ]] || koha_die "KOHA_ENV_FILE must be mode 600"
    local env_line env_key env_val
    while IFS= read -r env_line || [[ -n "$env_line" ]]; do
      env_line="${env_line%$'\r'}"
      [[ -z "$env_line" || "$env_line" == \#* ]] && continue
      [[ "$env_line" == *=* ]] || koha_die "invalid line in KOHA_ENV_FILE"
      env_key="${env_line%%=*}"
      env_val="${env_line#*=}"
      [[ "$env_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || koha_die "invalid variable name: $env_key"
      export "$env_key=$env_val"
    done <"$KOHA_ENV_FILE"
  fi
}

koha_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
    0.0.0.0 | localhost) return 0 ;;
    *) ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      ((10#$octet <= 255)) || return 1
    done
    return 0
  fi
  return 1
}

koha_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]+$ ]] || koha_die "invalid ${name}: $port"
  ((port >= 1 && port <= 65535)) || koha_die "${name} out of range: $port"
}

koha_identifier_valid() {
  local name="$1" value="$2"
  [[ "$value" =~ ^[A-Za-z0-9_]{1,48}$ ]] || koha_die "invalid ${name}"
}

koha_value_safe() {
  local name="$1" value="$2"
  if [[ -z "$value" || "$value" == *$'\n'* || "$value" == *'|'* || "$value" == *'&'* || "$value" == *\\* ]]; then
    koha_die "unsafe ${name} value"
  fi
}

koha_validate_runtime() {
  koha_host_valid "$KOHA_HOST" || koha_die "invalid KOHA_HOST: $KOHA_HOST"
  koha_port_valid KOHA_PORT "$KOHA_PORT"
  : "${KOHA_DB_HOST:=127.0.0.1}"
  : "${KOHA_DB_PORT:=3306}"
  : "${KOHA_DB_NAME:=koha}"
  : "${KOHA_DB_USER:=koha}"
  koha_host_valid "$KOHA_DB_HOST" || koha_die "invalid KOHA_DB_HOST"
  koha_port_valid KOHA_DB_PORT "$KOHA_DB_PORT"
  koha_identifier_valid KOHA_DB_NAME "$KOHA_DB_NAME"
  koha_identifier_valid KOHA_DB_USER "$KOHA_DB_USER"
  local var=""
  for var in KOHA_DB_PASS KOHA_ZEBRA_PASS KOHA_ENCRYPTION_KEY KOHA_API_SECRET KOHA_BCRYPT_SETTINGS; do
    [[ -n "${!var:-}" ]] || koha_die "${var} is not set"
    koha_value_safe "$var" "${!var}"
  done
  export KOHA_DB_HOST KOHA_DB_PORT KOHA_DB_NAME KOHA_DB_USER
}

koha_mkdirs() {
  mkdir -p \
    "$KOHA_CONF_DIR" "$KOHA_CONF_DIR/zebradb" "$KOHA_LOG_DIR" \
    "$KOHA_VAR/cache/templates" \
    "$KOHA_VAR/lock/zebradb/biblios" "$KOHA_VAR/lock/zebradb/authorities" "$KOHA_VAR/lock/zebradb/rebuild" \
    "$KOHA_VAR/lib/zebradb/biblios/key" "$KOHA_VAR/lib/zebradb/biblios/register" \
    "$KOHA_VAR/lib/zebradb/biblios/shadow" "$KOHA_VAR/lib/zebradb/biblios/tmp" \
    "$KOHA_VAR/lib/zebradb/authorities/key" "$KOHA_VAR/lib/zebradb/authorities/register" \
    "$KOHA_VAR/lib/zebradb/authorities/shadow" "$KOHA_VAR/lib/zebradb/authorities/tmp" \
    "$KOHA_VAR/plugins" "$KOHA_VAR/run/zebradb" "$KOHA_VAR/spool" "$KOHA_VAR/tmp" "$KOHA_VAR/uploads"
  chmod 700 "$KOHA_CONF_DIR" "$KOHA_VAR" 2>/dev/null || true
  if [[ ! -d "$KOHA_CONF_DIR/zebradb/biblios" && -d "$KOHA_SRC/etc/zebradb" ]]; then
    cp -a "$KOHA_SRC/etc/zebradb/." "$KOHA_CONF_DIR/zebradb/"
    chmod -R u+w "$KOHA_CONF_DIR/zebradb"
  fi
}

koha_xml_sed_escape() {
  local value="$1"
  shopt -u patsub_replacement 2>/dev/null || true
  value="${value//&/&amp;}"
  value="${value//</&lt;}"
  value="${value//>/&gt;}"
  value="${value//&/\\&}"
  printf '%s' "$value"
}

koha_render_koha_conf() {
  local db_pass zebra_pass bcrypt_settings encryption_key api_secret
  db_pass="$(koha_xml_sed_escape "$KOHA_DB_PASS")"
  zebra_pass="$(koha_xml_sed_escape "$KOHA_ZEBRA_PASS")"
  bcrypt_settings="$(koha_xml_sed_escape "$KOHA_BCRYPT_SETTINGS")"
  encryption_key="$(koha_xml_sed_escape "$KOHA_ENCRYPTION_KEY")"
  api_secret="$(koha_xml_sed_escape "$KOHA_API_SECRET")"
  local sed_args=(
    -e "s|__DB_TYPE__|mysql|g"
    -e "s|__ELASTICSEARCH_INDEX_____DB_NAME__|koha_${KOHA_DB_NAME}|g"
    -e "s|__DB_NAME__|${KOHA_DB_NAME}|g"
    -e "s|__DB_HOST__|${KOHA_DB_HOST}|g"
    -e "s|__DB_PORT__|${KOHA_DB_PORT}|g"
    -e "s|__DB_USER__|${KOHA_DB_USER}|g"
    -e "s|__DB_PASS__|${db_pass}|g"
    -e "s|__DB_USE_TLS__|no|g"
    -e "s|__DB_TLS_CA_CERTIFICATE__||g"
    -e "s|__DB_TLS_CLIENT_CERTIFICATE__||g"
    -e "s|__DB_TLS_CLIENT_KEY__||g"
    -e "s|__KOHA_CONF_DIR__|${KOHA_CONF_DIR}|g"
    -e "s|__ZEBRA_CONF_DIR__|${KOHA_CONF_DIR}/zebradb|g"
    -e "s|__ZEBRA_DATA_DIR__|${KOHA_VAR}/lib/zebradb|g"
    -e "s|__ZEBRA_LOCK_DIR__|${KOHA_VAR}/lock/zebradb|g"
    -e "s|__ZEBRA_RUN_DIR__|${KOHA_VAR}/run/zebradb|g"
    -e "s|__LOCK_DIR__|${KOHA_VAR}/lock|g"
    -e "s|__LOG_DIR__|${KOHA_LOG_DIR}|g"
    -e "s|__BACKUP_DIR__|${KOHA_VAR}/spool|g"
    -e "s|__PLUGINS_DIR__|${KOHA_VAR}/plugins|g"
    -e "s|__MISC_DIR__|${KOHA_SRC}/misc|g"
    -e "s|__SCRIPT_NONDEV_DIR__|${KOHA_SRC}/misc|g"
    -e "s|__DOC_DIR__|${KOHA_SRC}/docs|g"
    -e "s|__INTRANET_CGI_DIR__|${KOHA_SRC}|g"
    -e "s|__OPAC_CGI_DIR__|${KOHA_SRC}|g"
    -e "s|__INTRANET_TMPL_DIR__|${KOHA_SRC}/koha-tmpl/intranet-tmpl|g"
    -e "s|__OPAC_TMPL_DIR__|${KOHA_SRC}/koha-tmpl/opac-tmpl|g"
    -e "s|__PERL_MODULE_DIR__|${KOHA_SRC}|g"
    -e "s|__TEMPLATE_CACHE_DIR__|${KOHA_VAR}/cache/templates|g"
    -e "s|__ZEBRA_MARC_FORMAT__|marc21|g"
    -e "s|__ZEBRA_LANGUAGE__|en|g"
    -e "s|__ZEBRA_USER__|kohauser|g"
    -e "s|__ZEBRA_PASS__|${zebra_pass}|g"
    -e "s|__ZEBRA_AUTH_CFG__|zebra-authorities-dom.cfg|g"
    -e "s|__ZEBRA_BIB_CFG__|zebra-biblios-dom.cfg|g"
    -e "s|__AUTH_RETRIEVAL_CFG__|marc21-retrieval-info-auth-dom.xml|g"
    -e "s|__BIB_RETRIEVAL_CFG__|marc21-retrieval-info-bib-dom.xml|g"
    -e "s|__ZEBRA_SRU_BIBLIOS_PORT__|9998|g"
    -e "s|__MEMCACHED_SERVERS__|${KOHA_MEMCACHED_SERVERS:-}|g"
    -e "s|__MEMCACHED_NAMESPACE__|koha_${KOHA_DB_NAME}|g"
    -e "s|__ELASTICSEARCH_SERVERS__|${KOHA_ELASTICSEARCH_SERVERS:-localhost:9200}|g"
    -e "s|__SMTP_HOST__|localhost|g"
    -e "s|__SMTP_PORT__|25|g"
    -e "s|__SMTP_TIMEOUT__|120|g"
    -e "s|__SMTP_SSL_MODE__|disabled|g"
    -e "s|__SMTP_USER_NAME__||g"
    -e "s|__SMTP_PASSWORD__||g"
    -e "s|__SMTP_DEBUG__|0|g"
    -e "s|__FONT_DIR__|/usr/share/fonts/truetype/dejavu|g"
    -e "s|__BCRYPT_SETTINGS__|${bcrypt_settings}|g"
    -e "s|__ENCRYPTION_KEY__|${encryption_key}|g"
    -e "s|__API_SECRET__|${api_secret}|g"
    -e "s|<api_secret_passphrase>CHANGEME</api_secret_passphrase>|<api_secret_passphrase>${api_secret}</api_secret_passphrase>|g"
    -e "s|<upload_path></upload_path>|<upload_path>${KOHA_VAR}/uploads</upload_path>|g"
    -e "s|<tmp_path></tmp_path>|<tmp_path>${KOHA_VAR}/tmp</tmp_path>|g"
    -e "s|/etc/koha/sites/__KOHASITE__|${KOHA_CONF_DIR}|g"
    -e "s|/etc/koha/zebradb|${KOHA_CONF_DIR}/zebradb|g"
    -e "s|/etc/koha/|${KOHA_CONF_DIR}/|g"
    -e "s|/var/lib/koha/__KOHASITE__|${KOHA_VAR}/lib/zebradb|g"
    -e "s|/var/lock/koha/__KOHASITE__|${KOHA_VAR}/lock/zebradb|g"
    -e "s|/var/run/koha/__KOHASITE__|${KOHA_VAR}/run/zebradb|g"
    -e "s|/var/spool/koha/__KOHASITE__|${KOHA_VAR}/spool|g"
    -e "s|/var/log/koha/|${KOHA_LOG_DIR}/|g"
    -e "s|/usr/share/koha/misc/koha-install-log|${KOHA_VAR}/koha-install-log|g"
    -e "s|/usr/share/koha/intranet/htdocs/intranet-tmpl|${KOHA_SRC}/koha-tmpl/intranet-tmpl|g"
    -e "s|/usr/share/koha/opac/htdocs/opac-tmpl|${KOHA_SRC}/koha-tmpl/opac-tmpl|g"
    -e "s|/usr/share/koha/intranet/cgi-bin|${KOHA_SRC}|g"
    -e "s|/usr/share/koha/opac/cgi-bin/opac|${KOHA_SRC}|g"
    -e "s|/usr/share/koha/lib/|${KOHA_SRC}/|g"
    -e "s|/usr/share/koha/misc|${KOHA_SRC}/misc|g"
    -e "s|/usr/share/doc/koha-common|${KOHA_SRC}/docs|g"
    -e "s|__KOHASITE__|koha|g"
    -e "s|__UPLOAD_PATH__|${KOHA_VAR}/uploads|g"
    -e "s|__TMP_PATH__|${KOHA_VAR}/tmp|g"
    -e "s|__ZEBRA_SRU_HOST__|127.0.0.1|g"
    -e "s|__ZEBRA_SRU_AUTHORITIES_PORT__|9999|g"
    -e "s|__SRU_BIBLIOS_PORT__|9998|g"
    -e "s|__ELASTICSEARCH_SERVER__|localhost:9200|g"
    -e "s|__TIMEZONE__|UTC|g"
    -e "s|__KEEP_COOKIE__|0|g"
    -e "s|__START_SRU_PUBLICSERVER__|<!-- -->|g"
    -e "s|__END_SRU_PUBLICSERVER__|<!-- -->|g"
    -e "s|__MESSAGE_BROKER_HOST__|localhost|g"
    -e "s|__MESSAGE_BROKER_PORT__|61613|g"
    -e "s|__MESSAGE_BROKER_USER__|guest|g"
    -e "s|__MESSAGE_BROKER_PASS__|guest|g"
    -e "s|__MESSAGE_BROKER_VHOST__|/|g"
    -e "s|<port>3306</port>|<port>${KOHA_DB_PORT}</port>|"
  )
  sed "${sed_args[@]}" "$KOHA_TEMPLATES/koha-conf.xml"
}

koha_write_private() {
  local dest="$1" tmp
  tmp="${dest}.tmp.$$"
  (umask 077 && cat >"$tmp")
  chmod 600 "$tmp"
  mv -f "$tmp" "$dest"
}

koha_seed_koha_conf() {
  if [[ -f "$KOHA_CONF" ]]; then
    return 0
  fi
  koha_render_koha_conf | koha_write_private "$KOHA_CONF"
}

koha_repair_koha_conf() {
  [[ -f "$KOHA_CONF" ]] || return 0
  if grep -qE '/usr/share/koha/(intranet/cgi-bin|opac/cgi-bin/opac|intranet/htdocs/intranet-tmpl|opac/htdocs/opac-tmpl)|__UPLOAD_PATH__|__TMP_PATH__' "$KOHA_CONF"; then
    sed -i \
      -e "s|/usr/share/koha/intranet/htdocs/intranet-tmpl|${KOHA_SRC}/koha-tmpl/intranet-tmpl|g" \
      -e "s|/usr/share/koha/opac/htdocs/opac-tmpl|${KOHA_SRC}/koha-tmpl/opac-tmpl|g" \
      -e "s|/usr/share/koha/intranet/cgi-bin|${KOHA_SRC}|g" \
      -e "s|/usr/share/koha/opac/cgi-bin/opac|${KOHA_SRC}|g" \
      -e "s|__UPLOAD_PATH__|${KOHA_VAR}/uploads|g" \
      -e "s|__TMP_PATH__|${KOHA_VAR}/tmp|g" \
      "$KOHA_CONF"
    chmod 600 "$KOHA_CONF"
  fi
}

koha_seed_log4perl() {
  local dest="$KOHA_CONF_DIR/log4perl.conf"
  [[ -f "$dest" ]] && return 0
  sed -e "s|__LOG_DIR__|${KOHA_LOG_DIR}|g" "$KOHA_TEMPLATES/log4perl.conf" | koha_write_private "$dest"
}

koha_seed_zebra() {
  local zebra_dir="$KOHA_CONF_DIR/zebradb"
  mkdir -p "$zebra_dir"
  local pair src dst
  for pair in \
    "zebra-biblios-dom-site.cfg.in:zebra-biblios-dom.cfg" \
    "zebra-authorities-dom-site.cfg.in:zebra-authorities-dom.cfg"; do
    src="${pair%%:*}"
    dst="${zebra_dir}/${pair##*:}"
    [[ -f "$dst" ]] && continue
    sed \
      -e "s|__KOHASITE__|koha|g" \
      -e "s|__ZEBRA_MARC_FORMAT__|marc21|g" \
      -e "s|__ZEBRA_LANGUAGE__|en|g" \
      -e "s|/etc/koha/sites/koha|${zebra_dir}|g" \
      -e "s|/etc/koha/zebradb|${zebra_dir}|g" \
      -e "s|/etc/koha|${KOHA_CONF_DIR}|g" \
      -e "s|/var/lib/koha/koha|${KOHA_VAR}/lib/zebradb|g" \
      -e "s|/var/lock/koha/koha|${KOHA_VAR}/lock/zebradb|g" \
      -e "s|/var/run/koha/koha|${KOHA_VAR}/run/zebradb|g" \
      "$KOHA_TEMPLATES/$src" | koha_write_private "$dst"
  done
  local passwd_dest="$zebra_dir/zebra.passwd"
  if [[ ! -f "$passwd_dest" ]]; then
    sed -e "s|__ZEBRA_PASS__|${KOHA_ZEBRA_PASS}|g" "$KOHA_TEMPLATES/zebra.passwd.in" | koha_write_private "$passwd_dest"
  fi
  local xml=""
  for xml in marc21-retrieval-info-auth-dom.xml marc21-retrieval-info-bib-dom.xml; do
    [[ -f "$zebra_dir/$xml" ]] || install -m 0644 "$KOHA_TEMPLATES/$xml" "$zebra_dir/$xml"
  done
}

koha_seed_plack() {
  local dest="$KOHA_VAR/plack.psgi"
  [[ -f "$dest" ]] || install -m 0644 "$KOHA_TEMPLATES/plack.psgi" "$dest"
}

koha_setup() {
  koha_load_env
  koha_validate_runtime
  [[ -d "$KOHA_SRC/C4" && -d "$KOHA_SRC/Koha" ]] || koha_die "Koha source missing under $KOHA_SRC"
  [[ -f "$KOHA_TEMPLATES/koha-conf.xml" ]] || koha_die "Koha templates missing under $KOHA_TEMPLATES"
  koha_mkdirs
  koha_seed_koha_conf
  koha_repair_koha_conf
  koha_seed_log4perl
  koha_seed_zebra
  koha_seed_plack
}

koha_perl_env() {
  export KOHA_CONF
  export KOHA_HOME="$KOHA_SRC"
  export GIT_INSTALL=1
  export MOJO_MODE=production
  export PERL5LIB="$KOHA_SRC:$KOHA_SRC/lib:$KOHA_SRC/installer:$KOHA_SRC/lib/installer${PERL5LIB:+:$PERL5LIB}"
}

koha_require_perl() {
  command -v "$KOHA_PERL" >/dev/null 2>&1 || koha_die "Perl runtime not found: $KOHA_PERL"
  [[ -f "$KOHA_HELPER" ]] || koha_die "admin helper missing: $KOHA_HELPER"
}

case "${1:-serve}" in
serve)
  koha_setup
  koha_require_perl
  command -v "$KOHA_STARMAN" >/dev/null 2>&1 || koha_die "starman not found on PATH"
  koha_perl_env
  cd "$KOHA_VAR"
  exec "$KOHA_STARMAN" --host "$KOHA_HOST" --port "$KOHA_PORT" --workers "$KOHA_WORKERS" "$KOHA_VAR/plack.psgi"
  ;;
setup)
  koha_setup
  printf 'koha: configuration ready under %s\n' "$KOHA_CONF_DIR"
  ;;
init-db)
  koha_setup
  koha_require_perl
  koha_perl_env
  "$KOHA_PERL" "$KOHA_HELPER" init-db
  ;;
upgrade-db)
  koha_setup
  koha_require_perl
  koha_perl_env
  mkdir -p "$KOHA_VAR/backup"
  chmod 700 "$KOHA_VAR/backup"
  db_backup="$KOHA_VAR/backup/koha-db-$(date +%Y%m%d%H%M%S).sql"
  if ! MYSQL_PWD="$KOHA_DB_PASS" mysqldump -h "$KOHA_DB_HOST" -P "$KOHA_DB_PORT" -u "$KOHA_DB_USER" \
    --single-transaction --routines --triggers "$KOHA_DB_NAME" >"$db_backup"; then
    rm -f "$db_backup"
    koha_die "database backup failed; refusing schema upgrade"
  fi
  chmod 600 "$db_backup"
  if ! "$KOHA_PERL" "$KOHA_SRC/installer/data/mysql/needs_update.pl"; then
    printf 'koha: no database schema update required\n'
    exit 0
  fi
  if ! "$KOHA_PERL" "$KOHA_SRC/installer/data/mysql/updatedatabase.pl" --force; then
    printf 'koha: database schema upgrade failed; restoring %s\n' "$db_backup" >&2
    if MYSQL_PWD="$KOHA_DB_PASS" mysql -h "$KOHA_DB_HOST" -P "$KOHA_DB_PORT" -u "$KOHA_DB_USER" "$KOHA_DB_NAME" <"$db_backup"; then
      printf 'koha: database restored from %s\n' "$db_backup" >&2
    else
      printf 'koha: database restore from %s failed; restore manually\n' "$db_backup" >&2
    fi
    exit 1
  fi
  printf 'koha: database schema upgraded\n'
  ;;
create-admin)
  shift
  userid="${1:-koha}"
  branchcode="${2:-MAIN}"
  categorycode="${3:-S}"
  [[ "$userid" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,74}$ ]] || koha_die "invalid userid"
  koha_setup
  koha_require_perl
  [[ -n "${KOHA_ADMIN_PASSWORD:-}" ]] || koha_die "KOHA_ADMIN_PASSWORD is not set"
  koha_value_safe KOHA_ADMIN_PASSWORD "$KOHA_ADMIN_PASSWORD"
  koha_perl_env
  KOHA_ADMIN_PASSWORD="$KOHA_ADMIN_PASSWORD" "$KOHA_PERL" "$KOHA_HELPER" create-admin "$userid" "$branchcode" "$categorycode"
  ;;
--version | version)
  printf 'koha %s (Koha-Community/Koha %s)\n' "$KOHA_VERSION" "$KOHA_VERSION"
  ;;
-h | --help | help)
  koha_usage
  ;;
*)
  printf 'koha: unknown command: %s\n' "$1" >&2
  exit 1
  ;;
esac
KOHALAUNCHER
  sed -i \
    -e "s|__VERSION__|${version}|g" \
    -e "s|__APP_DIR__|${app_dir}|g" \
    -e "s|__VAR__|${KOHA_VAR_DIR}|g" \
    "$launcher_path"
  chmod 755 "$launcher_path"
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
  tar \
  unzip \
  xmlstarlet \
  yaz
msg_ok "Installed base dependencies"

msg_info "Installing Koha Perl module dependencies (koha-perldeps)"
$STD apt install -y "${KOHA_PERL_DEPS[@]}"
msg_ok "Installed Koha Perl dependencies"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

msg_info "Fetching and staging Koha source release"
if [[ "$KOHA_VERSION" == "latest" ]]; then
  index_html="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "$KOHA_DOWNLOAD_INDEX")"
  latest_tar="$(grep -oE 'koha-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz' <<<"$index_html" | sort -V | tail -n 1)"
  latest_tar="${latest_tar#koha-}"
  KOHA_VERSION="${latest_tar%.tar.gz}"
fi
if [[ -z "$KOHA_VERSION" ]]; then
  msg_error "Failed to resolve latest Koha release tarball from ${KOHA_DOWNLOAD_INDEX}."
  exit 1
fi

build_work="$(mktemp -d)"
archive="${build_work}/koha.tar.gz"
tarball_url="${KOHA_DOWNLOAD_INDEX}koha-${KOHA_VERSION}.tar.gz"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
  rm -rf "$build_work"
  msg_error "Failed to download Koha ${KOHA_VERSION} tarball."
  exit 1
fi
rm -rf "$KOHA_APP_DIR"
mkdir -p "${KOHA_APP_DIR}/koha-src"
tar -xzf "$archive" -C "${KOHA_APP_DIR}/koha-src" --strip-components=1
rm -rf "$build_work"
if [[ ! -d "${KOHA_APP_DIR}/koha-src/C4" || ! -f "${KOHA_APP_DIR}/koha-src/debian/templates/koha-conf-site.xml.in" ]]; then
  msg_error "Koha archive missing expected C4/ or debian/templates/ files."
  exit 1
fi
koha_stage_templates "${KOHA_APP_DIR}/koha-src" "${KOHA_APP_DIR}/templates"
koha_write_runtime_files "$KOHA_APP_DIR" "$KOHA_VAR_DIR" /usr/local/bin/koha "$KOHA_VERSION"
chmod -R a+rX "$KOHA_APP_DIR"
printf '%s\n' "$KOHA_VERSION" >"$KOHA_VERSION_FILE"

if ! command -v perl >/dev/null 2>&1 || ! command -v starman >/dev/null 2>&1; then
  msg_error "perl or starman is missing on PATH after installing dependencies; refusing to enable a dead service."
  exit 1
fi
msg_ok "Installed Koha ${KOHA_VERSION} ($(koha --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Koha service environment and MariaDB database"
if [[ -s "$KOHA_ENV_FILE" ]]; then
  msg_info "Existing ${KOHA_ENV_FILE} preserved; secrets not regenerated"
else
  koha_db_password="$(openssl rand -hex 32)"
  koha_zebra_password="$(openssl rand -hex 16)"
  koha_encryption_key="$(openssl rand -hex 32)"
  koha_api_secret="$(openssl rand -hex 32)"
  koha_bcrypt_settings="$(htpasswd -bnBC 10 "" kohabootstrap | tr -d ':\n' | sed 's/^\$2y/\$2a/')"
  if [[ -z "$koha_bcrypt_settings" || "$koha_bcrypt_settings" != \$2a\$10\$* ]]; then
    msg_error "Failed to generate bcrypt settings with htpasswd"
    exit 1
  fi
  koha_admin_password="$(openssl rand -hex 16)"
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
      printf '# Keep this file private: change this password after first login.\n'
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
if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /usr/local/bin/koha setup; then
  msg_error "Koha config setup failed; service was not enabled."
  exit 1
fi
msg_ok "Rendered Koha configuration under ${KOHA_VAR_DIR}/etc"

msg_info "Initializing Koha database schema (mandatory English/marc21 data)"
if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /usr/local/bin/koha init-db; then
  msg_error "Koha init-db failed; check MariaDB and the installed Perl module closure."
  exit 1
fi
msg_ok "Initialized Koha database schema"

msg_info "Creating first Koha superlibrarian account"
koha_admin_password="$(sed -n 's/^KOHA_ADMIN_PASSWORD=//p' "$KOHA_CREDS_FILE" 2>/dev/null | head -n 1)"
if [[ -z "$koha_admin_password" ]]; then
  msg_error "No generated admin password found in ${KOHA_CREDS_FILE}; cannot create the first superlibrarian."
  exit 1
fi
if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" KOHA_ADMIN_PASSWORD="$koha_admin_password" /usr/local/bin/koha create-admin "$KOHA_ADMIN_USER" MAIN S; then
  unset koha_admin_password
  msg_error "Koha create-admin failed; see logs and retry."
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
ExecStart=/usr/local/bin/koha serve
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
  msg_info "Note: Koha binds loopback ($(koha_env_host):$(koha_env_port)) in plain HTTP through starman. For LAN or public use set KOHA_HOST/KOHA_PORT in ${KOHA_ENV_FILE}, put your own TLS reverse proxy in front, and restart: systemctl restart koha."
  ;;
*)
  msg_info "Warning: Koha binds $(koha_env_host):$(koha_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: Koha staff UI is /intranet/mainpage.pl and OPAC is /opac/opac-main.pl; the first staff login is ${KOHA_ADMIN_USER} with the generated password in ${KOHA_CREDS_FILE} (mode 0600, root only). Change it immediately."
msg_info "Note: the service env and generated secrets persist in ${KOHA_ENV_FILE} (mode 0600) and ${KOHA_VAR_DIR}/etc (mode 0600). Catalogue search needs a running Zebra (zebrasrv against ${KOHA_CONF_FILE}) or Elasticsearch configured in that file."

motd_ssh
customize
cleanup_lxc
