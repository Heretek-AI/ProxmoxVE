#!/usr/bin/env bash
set -euo pipefail

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.iredmail.org

# Wraps the official iRedMail installer (iredmail/iRedMail, pinned release
# below) for unattended LXC installs. Upstream's documented silent-install
# flow (docs.iredmail.org/unattended.iredmail.installation.html) is a
# prepared `config` file in the unpacked tree plus AUTO_* env answers; the
# installer sources that file and skips every dialog. The `iRedMail.tips`
# file is an *output* of a run (credentials summary, mode 0400), not an
# input, so nothing writes it here.
#
# Inputs (env):
#   IREDMAIL_VERSION   pinned upstream tag (default 1.8.11)
#   IREDMAIL_DOMAIN    first mail domain (default example.com)
#   IREDMAIL_HOSTNAME  FQDN server hostname (default mail.<domain>)
#   IREDMAIL_BACKEND   MariaDB only (default MARIADB; the wrapper's scope)
# Passwords are generated per install. The human-readable pair (domain
# admin + MariaDB root) is recorded in /root/iredmail-credentials.txt
# (mode 600); both also remain in the retained upstream `config` file
# (mode 0400) in the unpacked tree, alongside the internal service
# passwords — treat that file as credential-bearing too.

IREDMAIL_VERSION="${IREDMAIL_VERSION:-1.8.11}"
IREDMAIL_DOMAIN="${IREDMAIL_DOMAIN:-example.com}"
IREDMAIL_HOSTNAME="${IREDMAIL_HOSTNAME:-}"
IREDMAIL_BACKEND="${IREDMAIL_BACKEND:-MARIADB}"
IREDMAIL_DOWNLOAD_URL="${IREDMAIL_DOWNLOAD_URL:-https://github.com/iredmail/iRedMail/archive/refs/tags/${IREDMAIL_VERSION}.tar.gz}"
IREDMAIL_SHA256="${IREDMAIL_SHA256:-}"
IREDMAIL_CREDENTIALS_FILE="${IREDMAIL_CREDENTIALS_FILE:-/root/iredmail-credentials.txt}"
IREDMAIL_WORK_DIR="${IREDMAIL_WORK_DIR:-/root/iRedMail-${IREDMAIL_VERSION}}"
# Pinned SHA-256 for the 1.8.11 tag tarball, verified against a live
# download on 2026-12-15. GitHub-generated tag archives are byte-stable
# for a given tag, so any other version needs its own pin here (or an
# explicit IREDMAIL_SHA256 override).
declare -A IREDMAIL_PINNED_SHA256=(
  ["1.8.11"]="2e98a8597205c9cbf7c7176f23acb871990b20373d832f7dbd7b5cbb1d6b11db"
)

iredmail_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

iredmail_validate_domain() {
  local value="$1" name="$2"
  if [[ ! "$value" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
    printf 'ERROR: invalid %s (%s); expected a lowercase FQDN with at least one dot\n' "$name" "$value" >&2
    return 1
  fi
  if [[ ${#value} -gt 253 ]]; then
    printf 'ERROR: invalid %s (%s); exceeds 253 characters\n' "$name" "$value" >&2
    return 1
  fi
}

iredmail_validate_inputs() {
  if [[ ! "$IREDMAIL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf 'ERROR: invalid IREDMAIL_VERSION (%s); expected upstream x.y.z tag\n' "$IREDMAIL_VERSION" >&2
    return 1
  fi
  IREDMAIL_DOMAIN="$(iredmail_lower "$IREDMAIL_DOMAIN")"
  iredmail_validate_domain "$IREDMAIL_DOMAIN" IREDMAIL_DOMAIN || return 1
  if [[ -z "$IREDMAIL_HOSTNAME" ]]; then
    IREDMAIL_HOSTNAME="mail.${IREDMAIL_DOMAIN}"
  fi
  IREDMAIL_HOSTNAME="$(iredmail_lower "$IREDMAIL_HOSTNAME")"
  iredmail_validate_domain "$IREDMAIL_HOSTNAME" IREDMAIL_HOSTNAME || return 1
  if [[ "$IREDMAIL_HOSTNAME" == "$IREDMAIL_DOMAIN" ]]; then
    printf 'ERROR: IREDMAIL_HOSTNAME (%s) must differ from IREDMAIL_DOMAIN (%s)\n' "$IREDMAIL_HOSTNAME" "$IREDMAIL_DOMAIN" >&2
    return 1
  fi
  case "$IREDMAIL_BACKEND" in
  MARIADB) ;;
  *)
    printf 'ERROR: unsupported IREDMAIL_BACKEND (%s); this wrapper supports MARIADB only\n' "$IREDMAIL_BACKEND" >&2
    return 1
    ;;
  esac
  if [[ -n "$IREDMAIL_SHA256" && ! "$IREDMAIL_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    printf 'ERROR: invalid IREDMAIL_SHA256 (%s); expected 64 lowercase hex characters\n' "$IREDMAIL_SHA256" >&2
    return 1
  fi
  case "$IREDMAIL_DOWNLOAD_URL" in
  https://*) ;;
  *)
    printf 'ERROR: IREDMAIL_DOWNLOAD_URL must be an https URL\n' >&2
    return 1
    ;;
  esac
}

# Generated passwords must survive being single-quoted into the upstream
# `config` file (which the installer sources) and being used as MySQL
# passwords, so restrict them to an unambiguous alphanumeric alphabet.
iredmail_gen_password() {
  local length="${1:-32}"
  # openssl avoids a `tr | head` pipeline, whose SIGPIPE exit would trip
  # pipefail. rand -hex N yields 2N chars; trim to the requested length.
  local value
  value="$(openssl rand -hex 32)"
  printf '%s' "${value:0:$length}"
}

# Values written into the upstream config are single-quoted by the
# installer itself ('export X='${X}''); refuse anything that could break
# out of that quoting instead of trying to escape it.
iredmail_assert_safe_value() {
  local value="$1" name="$2"
  case "$value" in
  *"'"* | *'$'* | *'`'* | *[[:space:]]* | *'\'*)
    printf 'ERROR: %s contains a character that is unsafe in the iRedMail config file\n' "$name" >&2
    return 1
    ;;
  esac
}

iredmail_write_config() {
  local config_file="$1"
  local mysql_root_passwd="$2" vmail_admin_passwd="$3" vmail_bind_passwd="$4"
  local amavisd_passwd="$5" iredadmin_passwd="$6" rcm_passwd="$7"
  local iredapd_passwd="$8" fail2ban_passwd="$9" mlmmj_token="${10}" netdata_passwd="${11}"
  # Field order mirrors dialog/config_via_dialog.sh in the pinned tree:
  # storage, web server, backend + backend-generated passwords, virtual
  # domain, optional components. Components upstream defaults on
  # (Roundcube, iRedAdmin, Fail2ban) are enabled; SOGo/netdata stay off.
  cat >"$config_file" <<EOF
export STORAGE_BASE_DIR='/var/vmail'
export WEB_SERVER='NGINX'
export BACKEND_ORIG='MARIADB'
export BACKEND='MYSQL'
export VMAIL_DB_BIND_PASSWD='${vmail_bind_passwd}'
export VMAIL_DB_ADMIN_PASSWD='${vmail_admin_passwd}'
export MLMMJADMIN_API_AUTH_TOKEN='${mlmmj_token}'
export NETDATA_DB_PASSWD='${netdata_passwd}'
export MYSQL_ROOT_PASSWD='${mysql_root_passwd}'
export FIRST_DOMAIN='${IREDMAIL_DOMAIN}'
export DOMAIN_ADMIN_PASSWD_PLAIN='${IREDMAIL_DOMAIN_ADMIN_PASSWD}'
export USE_IREDADMIN='YES'
export USE_ROUNDCUBE='YES'
export USE_FAIL2BAN='YES'
export AMAVISD_DB_PASSWD='${amavisd_passwd}'
export IREDADMIN_DB_PASSWD='${iredadmin_passwd}'
export RCM_DB_PASSWD='${rcm_passwd}'
export IREDAPD_DB_PASSWD='${iredapd_passwd}'
export FAIL2BAN_DB_PASSWD='${fail2ban_passwd}'
#EOF
EOF
}

iredmail_write_credentials() {
  local file="$1"
  # The only passwords a human needs after install. Internal service
  # passwords also live in the mode-0400 upstream `config` file in the
  # unpacked tree; they are not duplicated here.
  {
    printf 'iRedMail %s -- generated credentials (keep private)\n' "$IREDMAIL_VERSION"
    printf 'First mail domain: %s\n' "$IREDMAIL_DOMAIN"
    printf 'Server hostname: %s\n' "$IREDMAIL_HOSTNAME"
    printf 'Mail domain admin (webmail + iRedAdmin login): postmaster@%s\n' "$IREDMAIL_DOMAIN"
    printf 'Mail domain admin password: %s\n' "$IREDMAIL_DOMAIN_ADMIN_PASSWD"
    printf 'MySQL/MariaDB root password: %s\n' "$IREDMAIL_MYSQL_ROOT_PASSWD"
    printf 'Backend: %s\n' "$IREDMAIL_BACKEND"
    printf 'Webmail: https://%s/mail/\n' "$IREDMAIL_HOSTNAME"
    printf 'Admin panel: https://%s/iredadmin/\n' "$IREDMAIL_HOSTNAME"
  } >"$file"
  chmod 0600 "$file"
}

iredmail_download() {
  local tarball="$1"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "$IREDMAIL_DOWNLOAD_URL" -o "$tarball"
  local expected="${IREDMAIL_SHA256:-${IREDMAIL_PINNED_SHA256[$IREDMAIL_VERSION]:-}}"
  if [[ -z "$expected" ]]; then
    printf 'ERROR: no pinned SHA-256 for iRedMail %s; set IREDMAIL_SHA256 explicitly\n' "$IREDMAIL_VERSION" >&2
    return 1
  fi
  local actual
  actual="$(sha256sum "$tarball" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    printf 'ERROR: checksum mismatch for %s (expected %s, got %s)\n' "$tarball" "$expected" "$actual" >&2
    return 1
  fi
}

iredmail_verify_services() {
  # The upstream installer *enables* services and tells the operator to
  # reboot to start them all, so units such as iredadmin/iredapd are
  # commonly enabled-but-stopped right after install. Start anything not
  # yet active (this is a fresh container; running now is the desired
  # end state), then judge by is-active. MariaDB's unit name depends on
  # the package upstream chose (mariadb-server on Debian 13); accept
  # either alias.
  local failed=""
  local unit
  for unit in postfix dovecot nginx iredadmin iredapd amavis clamav-daemon fail2ban; do
    if ! systemctl is-active --quiet "$unit" 2>/dev/null; then
      systemctl start "$unit" 2>/dev/null || true
    fi
    if ! systemctl is-active --quiet "$unit" 2>/dev/null; then
      failed="${failed} ${unit}"
    fi
  done
  if ! systemctl is-active --quiet mariadb 2>/dev/null && ! systemctl is-active --quiet mysql 2>/dev/null; then
    systemctl start mariadb 2>/dev/null || systemctl start mysql 2>/dev/null || true
  fi
  if ! systemctl is-active --quiet mariadb 2>/dev/null && ! systemctl is-active --quiet mysql 2>/dev/null; then
    failed="${failed} mariadb/mysql"
  fi
  if [[ -n "$failed" ]]; then
    printf 'ERROR: expected iRedMail services not active:%s; check journalctl -u <unit> and %s/iRedMail-%s.log\n' "$failed" "$IREDMAIL_WORK_DIR" "$IREDMAIL_VERSION" >&2
    return 1
  fi
  for port in 25 587 993; do
    if ! ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":${port}$"; then
      printf 'ERROR: expected mail port %s is not listening (postfix/dovecot); check journalctl -u postfix -u dovecot\n' "$port" >&2
      return 1
    fi
  done
}

iredmail_install() {
  iredmail_validate_inputs || return 1

  IREDMAIL_DOMAIN_ADMIN_PASSWD="$(iredmail_gen_password 24)"
  IREDMAIL_MYSQL_ROOT_PASSWD="$(iredmail_gen_password 32)"
  local vmail_admin_passwd vmail_bind_passwd amavisd_passwd iredadmin_passwd
  local rcm_passwd iredapd_passwd fail2ban_passwd mlmmj_token netdata_passwd
  vmail_admin_passwd="$(iredmail_gen_password 32)"
  vmail_bind_passwd="$(iredmail_gen_password 32)"
  mlmmj_token="$(iredmail_gen_password 32)"
  netdata_passwd="$(iredmail_gen_password 32)"
  amavisd_passwd="$(iredmail_gen_password 32)"
  iredadmin_passwd="$(iredmail_gen_password 32)"
  rcm_passwd="$(iredmail_gen_password 32)"
  iredapd_passwd="$(iredmail_gen_password 32)"
  fail2ban_passwd="$(iredmail_gen_password 32)"
  local generated
  for generated in "$IREDMAIL_DOMAIN_ADMIN_PASSWD" "$IREDMAIL_MYSQL_ROOT_PASSWD" \
    "$vmail_admin_passwd" "$vmail_bind_passwd" "$mlmmj_token" "$netdata_passwd" \
    "$amavisd_passwd" "$iredadmin_passwd" "$rcm_passwd" "$iredapd_passwd" "$fail2ban_passwd"; do
    iredmail_assert_safe_value "$generated" "generated password" || return 1
  done

  # Upstream refuses to start without an FQDN hostname it can resolve via
  # `hostname -f` (check_hostname). Point the container hostname at the
  # mail hostname and pin that exact value through IREDMAIL_HOSTNAME,
  # which conf/global prefers over `hostname -f`.
  hostname "$IREDMAIL_HOSTNAME" 2>/dev/null || true
  if ! grep -qw "$IREDMAIL_HOSTNAME" /etc/hosts 2>/dev/null; then
    printf '127.0.1.1 %s %s\n' "$IREDMAIL_HOSTNAME" "${IREDMAIL_HOSTNAME%%.*}" >>/etc/hosts
  fi

  local tarball="/root/iRedMail-${IREDMAIL_VERSION}.tar.gz"
  msg_info "Downloading iRedMail ${IREDMAIL_VERSION} (checksum-verified)"
  iredmail_download "$tarball" || return 1
  rm -rf "$IREDMAIL_WORK_DIR"
  tar -xzf "$tarball" -C /root
  rm -f "$tarball"
  msg_ok "Downloaded iRedMail ${IREDMAIL_VERSION}"

  iredmail_write_config "${IREDMAIL_WORK_DIR}/config" \
    "$IREDMAIL_MYSQL_ROOT_PASSWD" "$vmail_admin_passwd" "$vmail_bind_passwd" \
    "$amavisd_passwd" "$iredadmin_passwd" "$rcm_passwd" \
    "$iredapd_passwd" "$fail2ban_passwd" "$mlmmj_token" "$netdata_passwd" || return 1
  chmod 0400 "${IREDMAIL_WORK_DIR}/config"
  iredmail_write_credentials "$IREDMAIL_CREDENTIALS_FILE" || return 1

  msg_info "Running the official iRedMail installer (unattended; this installs Postfix, Dovecot, MariaDB, Nginx, Roundcube and iRedAdmin)"
  # AUTO_INSTALL_WITHOUT_CONFIRM is consumed by the dialog path only; with
  # an existing config the installer goes straight to installation. The
  # cleanup answers keep firewall rules untouched (nftables needs host
  # privileges an unprivileged LXC cannot grant) and skip the RHEL-only
  # MySQL config replacement. See PR notes on the nftables decision.
  (
    cd "$IREDMAIL_WORK_DIR"
    AUTO_USE_EXISTING_CONFIG_FILE=y \
      AUTO_INSTALL_WITHOUT_CONFIRM=y \
      AUTO_CLEANUP_REMOVE_SENDMAIL=y \
      AUTO_CLEANUP_REPLACE_FIREWALL_RULES=n \
      AUTO_CLEANUP_RESTART_FIREWALL=n \
      AUTO_CLEANUP_REPLACE_MYSQL_CONFIG=n \
      bash iRedMail.sh
  ) || {
    printf 'ERROR: official iRedMail installer failed; see %s/iRedMail-%s.log\n' "$IREDMAIL_WORK_DIR" "$IREDMAIL_VERSION" >&2
    return 1
  }
  msg_ok "Installed iRedMail"

  msg_info "Verifying iRedMail services and mail ports"
  iredmail_verify_services || return 1
  msg_ok "Verified iRedMail services (postfix/dovecot listening on 25/587/993)"
}

if [[ -z "${IREDMAIL_TEST_STUB_FUNCTIONS:-}" ]]; then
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
    gnupg2 \
    openssl \
    perl \
    tar
  msg_ok "Installed Dependencies"

  iredmail_install

  motd_ssh
  customize
  cleanup_lxc
fi
