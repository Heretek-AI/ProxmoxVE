#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://greenbone.github.io/docs/latest/22.4/kali/index.html

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

export DEBIAN_FRONTEND=noninteractive

msg_info "Installing Dependencies"
$STD apt-get install -y \
	curl \
	wget \
	ca-certificates \
	gnupg
msg_ok "Installed Dependencies"

# Full Greenbone Community Edition from the Kali native repository, as
# documented upstream: `apt install gvm` (alias `apt install openvas`)
# pulls in the OpenVAS scanner, gvmd, GSA/gsad, ospd-openvas, PostgreSQL
# and Redis. Greenbone does not package the full stack for Debian stable;
# Debian trixie only carries fragments (greenbone-feed-sync,
# notus-scanner), so Kali is the documented distro-package path.
msg_info "Installing Greenbone Community Edition (gvm)"
$STD apt-get install -y gvm
msg_ok "Installed Greenbone Community Edition"

mkdir -p /opt/openvas

msg_info "Configuring Greenbone Community Edition (gvm-setup)"
msg_info "This synchronizes the vulnerability feeds and can take a long time (minutes to hours)"
SETUP_LOG="/opt/openvas/gvm-setup.log"
if ! $STD bash -c "gvm-setup 2>&1 | tee ${SETUP_LOG}"; then
	msg_warn "gvm-setup reported an error; see ${SETUP_LOG} and run gvm-check-setup"
fi
msg_ok "Configured Greenbone Community Edition"

# gvm-setup creates the admin user with a generated password and prints it
# near the end of its output. Capture it for the operator instead of
# leaving it only in the install log scrollback.
ADMIN_PASSWORD="$(grep -i 'password' "${SETUP_LOG}" 2>/dev/null | tail -n 1 | awk -F':[[:space:]]*' '{print $NF}' | tr -d ' \r')"
cat <<EOF >/opt/openvas/credentials.txt
OpenVAS / Greenbone Security Assistant (GSA)
=============================================
URL:      https://$(hostname -I | awk '{print $1}'):9392
Username: admin
Password: ${ADMIN_PASSWORD:-see gvm-setup.log (password line)}

Change the admin password immediately after first login.
Full gvm-setup output: ${SETUP_LOG}
Re-run checks any time with: gvm-check-setup
EOF
chmod 600 /opt/openvas/credentials.txt
msg_ok "Stored Credentials in /opt/openvas/credentials.txt"

# Remote access per the Greenbone Kali guide: gsad listens on 127.0.0.1 by
# default; change it to listen on all interfaces so GSA is reachable from
# the LAN at https://<IP>:9392.
msg_info "Enabling Remote Access to GSA (port 9392)"
if [[ -f /usr/lib/systemd/system/gsad.service ]]; then
	sed -i 's/--listen=127\.0\.0\.1/--listen=0.0.0.0/' /usr/lib/systemd/system/gsad.service
	systemctl daemon-reload
	systemctl restart gsad 2>/dev/null || true
fi
msg_ok "Enabled Remote Access to GSA"

msg_info "Verifying Installation (gvm-check-setup)"
$STD gvm-check-setup || msg_warn "gvm-check-setup reported problems; see the install log"
msg_ok "Verification Finished"

cat <<EOF >/opt/openvas/NOTES.txt
OpenVAS (Greenbone Vulnerability Manager) notes
===============================================
- Web interface (GSA): https://<container-ip>:9392
- Credentials: /opt/openvas/credentials.txt (mode 600). Change the admin
  password after first login.
- Before the first scan, confirm the feeds finished loading: in GSA go to
  Administration -> Feed Status. The initial synchronization during
  install can take minutes to hours depending on resources.
- Keep feeds current with: greenbone-feed-sync (or run this LXC's update).
- Start/stop everything with: gvm-start / gvm-stop
  (services: gvmd, gsad, ospd-openvas, openvas-scanner, redis, postgresql)
- Config and logs: /etc/gvm, /etc/openvas, /var/log/gvm
- Only scan networks and systems you are authorized to assess.
- The vendor also publishes a containerized stack (Greenbone Community
  Containers) and a source build; this LXC intentionally uses the
  documented Kali native packages instead. See
  https://greenbone.github.io/docs/latest/22.4/kali/index.html
EOF

motd_ssh
customize
cleanup_lxc
