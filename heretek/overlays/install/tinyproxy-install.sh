#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tinyproxy/tinyproxy

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Install the Debian package rather than building from a release tarball:
# Debian 13 (trixie) ships tinyproxy 1.11.2-1 (upstream 1.11.3 is the latest
# release at the time of writing), including the systemd unit, the
# dedicated tinyproxy system user, logrotate rules and security updates
# through the normal apt channel. A source build would re-implement all
# of that for no functional gain.
msg_info "Installing Tinyproxy"
$STD apt-get install -y tinyproxy
msg_ok "Installed Tinyproxy"

if [[ ! -x /usr/bin/tinyproxy ]]; then
  msg_error "Tinyproxy binary is missing at /usr/bin/tinyproxy after install"
  exit 1
fi

# The packaged systemd unit runs `tinyproxy -d $FLAGS` with FLAGS taken
# from /etc/default/tinyproxy, where both the CONFIG and FLAGS lines ship
# commented out. Point FLAGS at the packaged config explicitly (literal
# path, no reliance on variable expansion inside the env file) so the
# service always reads the file this script configures below.
msg_info "Configuring Tinyproxy"
TINYPROXY_CONF="/etc/tinyproxy/tinyproxy.conf"
if [[ ! -f "$TINYPROXY_CONF" ]]; then
  msg_error "${APP:-Tinyproxy} config is missing at ${TINYPROXY_CONF}"
  exit 1
fi

if [[ -f /etc/default/tinyproxy ]]; then
  # Delete-then-append (not an in-place replace): the packaged file has
  # two commented FLAGS lines, so replacing would leave duplicates.
  sed -i '/^#\?FLAGS=/d' /etc/default/tinyproxy
  echo 'FLAGS="-c /etc/tinyproxy/tinyproxy.conf"' >>/etc/default/tinyproxy
fi

# Port 8888 is the packaged default; set it explicitly so it survives
# config edits and so the listening port is obvious when reading the file.
if grep -qE '^#?[[:space:]]*Port[[:space:]]+' "$TINYPROXY_CONF"; then
  sed -i -E 's|^#?[[:space:]]*Port[[:space:]]+.*|Port 8888|' "$TINYPROXY_CONF"
else
  echo "Port 8888" >>"$TINYPROXY_CONF"
fi

# The packaged config only allows loopback clients (Allow 127.0.0.1 and
# Allow ::1 are active; the private ranges are commented out), which
# would make this container useless as a LAN proxy. Allow the RFC1918
# private ranges in addition to loopback. Nothing else is allowed: an
# unauthenticated proxy must never be reachable from the internet, so do
# not widen these rules or port-forward port 8888 beyond your LAN. To
# require credentials instead, add a line such as:
#   BasicAuth youruser yourpassword
# and restart the service (see the man page tinyproxy.conf(5)).
for cidr in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
  if ! grep -qxF "Allow ${cidr}" "$TINYPROXY_CONF"; then
    echo "Allow ${cidr}" >>"$TINYPROXY_CONF"
  fi
done
msg_ok "Configured Tinyproxy"

msg_info "Enabling Tinyproxy Service"
$STD systemctl enable -q tinyproxy
# The package install may already have started the unit with the packaged
# loopback-only config; `enable --now` does not restart an active unit, so
# restart explicitly to load the Allow rules written above.
$STD systemctl restart tinyproxy
if ! systemctl is-active --quiet tinyproxy; then
  msg_error "Tinyproxy failed to start; check: journalctl -u tinyproxy"
  exit 1
fi
msg_ok "Started Tinyproxy"

motd_ssh
customize
cleanup_lxc
