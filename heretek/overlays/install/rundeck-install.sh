#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rundeck/rundeck | Docs: https://docs.rundeck.com/docs/administration/install/system-requirements.html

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
  gnupg \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Rundeck"
# Upstream GitHub releases (rundeck/rundeck) publish no downloadable
# assets (verified: latest release asset list is empty); the
# supported Debian install is the official .deb from the
# PackageCloud repository pagerduty/rundeck. This is the same
# repository upstream's deb-setup.sh configures, set up here with a
# signed-by keyring instead of the deprecated apt-key. The .deb
# Depends on a Java 17/21/25 runtime (apt pulls Debian's OpenJDK
# JRE headless automatically; /etc/rundeck/profile falls back to
# `java` on PATH), openssh-client, adduser and uuid-runtime, and
# its postinst creates the unprivileged rundeck system user.
setup_deb822_repo \
  "rundeck" \
  "https://packages.rundeck.com/pagerduty/rundeck/gpgkey" \
  "https://packages.rundeck.com/pagerduty/rundeck/any/" \
  "any" \
  "main"
$STD apt-get install -y rundeck
msg_ok "Installed Rundeck"

msg_info "Setting Rundeck Admin Password"
# The package ships the public default logins admin:admin (full
# administrator) and user:user in /etc/rundeck/realm.properties
# (format: <user>:<password>,<roles>). Replace the admin password with
# a unique random secret and remove the default user account BEFORE
# the service first starts, so no reachable host can sign in with the
# published credentials; fail closed if either default survives (e.g.
# the packaged file layout changed). The secret is shown once here and
# saved to ~/rundeck.creds (mode 0600) for retrieval.
rundeck_admin_pass="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | cut -c1-20)"
if [[ -z "${rundeck_admin_pass}" ]] ||
  ! grep -q '^admin:' /etc/rundeck/realm.properties 2>/dev/null; then
  msg_error "Cannot provision a unique Rundeck admin password (/etc/rundeck/realm.properties missing or openssl produced no secret); refusing to start with the public default passwords"
  exit 1
fi
sed -i -E "s/^admin:admin,/admin:${rundeck_admin_pass},/" /etc/rundeck/realm.properties
sed -i -E "/^user:user(,|$)/d" /etc/rundeck/realm.properties
if ! grep -q "^admin:${rundeck_admin_pass}," /etc/rundeck/realm.properties ||
  grep -Eq '^(admin:admin|user:user)(,|$)' /etc/rundeck/realm.properties; then
  msg_error "Failed to replace the default Rundeck accounts in /etc/rundeck/realm.properties; refusing to start with the public default passwords"
  exit 1
fi
(
  umask 077
  {
    printf 'Rundeck Admin Credentials\n'
    printf 'Username: admin\n'
    printf 'Password: %s\n' "${rundeck_admin_pass}"
  } >~/rundeck.creds
)
echo "Rundeck admin password (also saved to ~/rundeck.creds inside the container): ${rundeck_admin_pass}"
unset rundeck_admin_pass
msg_ok "Set Rundeck Admin Password"

msg_info "Enabling Rundeck Service"
# The .deb ships /etc/init.d/rundeckd (LSB SysV script, no native
# systemd unit); systemd's sysv-generator exposes it as
# rundeckd.service. daemon-reload re-runs the generator so the
# unit is picked up immediately.
$STD systemctl daemon-reload
$STD systemctl enable --now rundeckd
msg_ok "Enabled Rundeck Service"

msg_info "Waiting for Rundeck Readiness"
# Bounded by an overall deadline with a per-request timeout: the
# init.d launcher returns before the JVM serves HTTP, so readiness
# is proven by probing the HTTP port from the effective config
# (/etc/default/rundeckd RDECK_HTTP_PORT, default 4440). The web
# root redirects (302) to the login page once Rundeck is up.
rundeck_http_port() {
  local _port=""
  # Strip an optional leading quote (RDECK_HTTP_PORT="5555" is a valid
  # shell assignment that /etc/rundeck/profile honours) as well as
  # trailing matter, without executing the file; `|| true` keeps a
  # missing file from tripping the ERR trap so the 4440 fallback runs.
  _port="$(awk '
    /^[[:space:]]*RDECK_HTTP_PORT[[:space:]]*=/ {
      line=$0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      sub(/^[^0-9]*/, "", line)
      sub(/[^0-9].*/, "", line)
      print line
      exit
    }' /etc/default/rundeckd 2>/dev/null || true)"
  if [[ "$_port" =~ ^[0-9]+$ ]] && ((_port >= 1 && _port <= 65535)); then
    printf '%s' "$_port"
  else
    printf '4440'
  fi
}
rundeck_ready() {
  local _code=""
  _code="$(curl -s --max-time 2 --connect-timeout 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/" 2>/dev/null || true)"
  case "$_code" in
  200 | 301 | 302 | 303 | 307 | 308) return 0 ;;
  *) return 1 ;;
  esac
}
_rundeck_port="$(rundeck_http_port)"
_rundeck_ready=0
_rundeck_deadline=$(($(date +%s) + 180))
while (($(date +%s) < _rundeck_deadline)); do
  if rundeck_ready "$_rundeck_port"; then
    _rundeck_ready=1
    break
  fi
  sleep 3
done
if ! ((_rundeck_ready)); then
  msg_error "Rundeck did not become ready on port ${_rundeck_port}; check: journalctl -u rundeckd"
  exit 1
fi
msg_ok "Rundeck is Ready"

motd_ssh
customize
cleanup_lxc
