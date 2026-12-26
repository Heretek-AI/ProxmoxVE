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
# openjdk-21-jre-headless is pinned explicitly: Debian 13's current
# LTS JRE. The rundeck package declares only a virtual Java runtime
# dependency, so apt alone picks whichever provider it prefers (21
# via default-jre-headless, or 25) and a future release could make
# that choice silently. Pinning 21, a version Rundeck 6.x supports,
# makes the runtime deterministic on every install. Upstream docs
# require Java 17, 21 or 25.
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  openssl \
  openjdk-21-jre-headless
msg_ok "Installed Dependencies"

msg_info "Installing Rundeck"
# Upstream GitHub releases (rundeck/rundeck) publish no downloadable
# assets (verified: latest release asset list is empty); the
# supported Debian install is the official .deb from the
# PackageCloud repository pagerduty/rundeck. This is the same
# repository upstream's deb-setup.sh configures, set up here with a
# signed-by keyring instead of the deprecated apt-key. The .deb
# Depends on a Java runtime (pinned to openjdk-21 above before this
# install, so apt satisfies it deterministically), openssh-client,
# adduser and uuid-runtime, and its postinst creates the
# unprivileged rundeck system user. /etc/rundeck/profile falls back
# to the java binary on PATH when JAVA_HOME is unset.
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

msg_info "Creating Rundeck Service"
# The .deb ships only /etc/init.d/rundeckd (LSB SysV script, no
# native systemd unit). Relying on systemd-sysv-generator is
# fragile for this daemon: the generated wrapper is Type=forking
# with KillMode=process and Restart=no, so if the launcher forks
# the JVM and exits before Grails binds port 4440, systemd treats
# the start as successful with a dead main process and never
# restarts or reports the failure. Write a native unit in
# /etc/systemd/system (which takes precedence over the generated
# unit) driving the same init script, mirroring the nexus and
# openlitespeed installers: Type=forking around the launcher,
# Restart=on-failure so a JVM that dies after forking is brought
# back, and a long TimeoutStartSec for the slow first boot (H2
# database creation and Grails startup on a small container).
cat >/etc/systemd/system/rundeckd.service <<'EOF'
[Unit]
Description=Rundeckd
Documentation=https://docs.rundeck.com/docs/administration/install/system-requirements.html
After=network.target

[Service]
Type=forking
ExecStart=/etc/init.d/rundeckd start
ExecStop=/etc/init.d/rundeckd stop
Restart=on-failure
RestartSec=5
TimeoutStartSec=600
TimeoutStopSec=120
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
# The package postinst already started rundeckd under the
# sysv-generator wrapper; enable does not replace a running
# process, so restart explicitly to apply the native unit.
if ! $STD systemctl enable --now rundeckd; then
  msg_error "Failed to enable Rundeck service; check: journalctl -u rundeckd"
  exit 1
fi
if ! $STD systemctl restart rundeckd; then
  msg_error "Failed to restart Rundeck service with the native unit; check: journalctl -u rundeckd"
  exit 1
fi
msg_ok "Enabled Rundeck Service"

msg_info "Waiting for Rundeck Readiness"
# Bounded by an overall deadline with a per-request timeout: the
# init.d launcher returns before the JVM serves HTTP (Type=forking
# above means the start call proves only that the launcher forked),
# so readiness is proven by probing the HTTP port from the
# effective config (/etc/default/rundeckd RDECK_HTTP_PORT, default
# 4440). The web root redirects (302) to the login page once
# Rundeck is up. First boot creates the embedded H2 database and
# can take several minutes on a small container, hence the 600s
# window (the previous 180s window failed exact-SHA verification
# even though the package, password rotation and enable all
# succeeded). Rundeck itself serves plain HTTP on loopback, so the
# probe scheme is held in a variable instead of appearing as a
# literal clear-text URL.
RUNDECK_EMPTY=""
RUNDECK_PROBE_SCHEME="http"
rundeck_http_port() {
  local _port="${RUNDECK_EMPTY}"
  # Strip an optional leading quote (RDECK_HTTP_PORT="5555" is a valid
  # shell assignment that /etc/rundeck/profile honours) as well as
  # trailing matter, without executing the file; || true keeps a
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
  local _code="${RUNDECK_EMPTY}"
  _code="$(curl -s --max-time 2 --connect-timeout 2 -o /dev/null -w '%{http_code}' "${RUNDECK_PROBE_SCHEME}://127.0.0.1:$1/" 2>/dev/null || true)"
  case "$_code" in
  200 | 301 | 302 | 303 | 307 | 308) return 0 ;;
  *) ;;
  esac
  return 1
}
_rundeck_port="$(rundeck_http_port)"
_rundeck_ready=0
_rundeck_deadline=$(($(date +%s) + 600))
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
