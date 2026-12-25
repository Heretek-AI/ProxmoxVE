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
# Create the log with mode 600 before gvm-setup output (which includes the
# generated admin password) is written to it, and redirect only to this
# private log: $STD/`tee` would forward the password to the framework
# installation log, which host-side error handling later copies into a
# combined file under /tmp without a private mode.
install -m 600 /dev/null "${SETUP_LOG}"
if ! bash -o pipefail -c "gvm-setup >>\"${SETUP_LOG}\" 2>&1"; then
	msg_warn "gvm-setup reported an error; see ${SETUP_LOG} and run gvm-check-setup"
fi
msg_ok "Configured Greenbone Community Edition"

# gvm-setup creates the admin user with a generated password and prints
# "User created with password '<password>'." near the end of its output,
# prefixed with ANSI color codes. Extract that quoted value; reject any
# unrecognized output instead of storing a mangled line as the password.
ADMIN_PASSWORD="$(sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "${SETUP_LOG}" 2>/dev/null | grep -i 'User created with password' | tail -n 1 | sed -n "s/.*password[[:space:]][[:space:]]*'\([^']*\)'.*/\1/p" | tr -d '\r' || true)"
if [[ -z "${ADMIN_PASSWORD}" || "${ADMIN_PASSWORD}" == *[[:space:]]* ]]; then
	msg_error "Could not parse the generated admin password from ${SETUP_LOG}; refusing to store unrecognized credentials. Inspect the log and set a password with gvm-setup/gvmd."
	exit 1
fi
install -m 600 /dev/null /opt/openvas/credentials.txt
cat <<EOF >/opt/openvas/credentials.txt
OpenVAS / Greenbone Security Assistant (GSA)
=============================================
URL:      https://$(hostname -I | awk '{print $1}'):9392
Username: admin
Password: ${ADMIN_PASSWORD}

Change the admin password immediately after first login.
Full gvm-setup output: ${SETUP_LOG}
Re-run checks any time with: gvm-check-setup
EOF
chmod 600 /opt/openvas/credentials.txt
msg_ok "Stored Credentials in /opt/openvas/credentials.txt"

# Remote access per the Greenbone Kali guide: gsad listens on 127.0.0.1 by
# default; change it to listen on all interfaces so GSA is reachable from
# the LAN at https://<IP>:9392. Use a systemd drop-in instead of editing
# the package-owned unit, so the override survives package upgrades (the
# update path runs apt-get upgrade and restarts gsad).
msg_info "Enabling Remote Access to GSA (port 9392)"
GSAD_UNIT=""
for candidate in /usr/lib/systemd/system/gsad.service /lib/systemd/system/gsad.service; do
	if [[ -f "${candidate}" ]]; then
		GSAD_UNIT="${candidate}"
		break
	fi
done
if [[ -n "${GSAD_UNIT}" ]]; then
	GSAD_EXECSTART="$(grep -m 1 '^ExecStart=' "${GSAD_UNIT}" | sed 's/^ExecStart=//')"
	GSAD_LISTEN_EXECSTART="${GSAD_EXECSTART/--listen=127.0.0.1/--listen=0.0.0.0}"
	if [[ -n "${GSAD_EXECSTART}" && "${GSAD_LISTEN_EXECSTART}" != "${GSAD_EXECSTART}" ]]; then
		mkdir -p /etc/systemd/system/gsad.service.d
		printf '[Service]\nExecStart=\nExecStart=%s\n' "${GSAD_LISTEN_EXECSTART}" >/etc/systemd/system/gsad.service.d/listen.conf
		systemctl daemon-reload
		systemctl restart gsad 2>/dev/null || true
		msg_ok "Enabled Remote Access to GSA"
	else
		msg_warn "gsad ExecStart in ${GSAD_UNIT} has no --listen=127.0.0.1 to override; leaving the packaged listener unchanged"
	fi
else
	msg_warn "gsad systemd unit not found; leaving the packaged listener unchanged"
fi

msg_info "Verifying Installation (gvm-check-setup)"
$STD gvm-check-setup || msg_warn "gvm-check-setup reported problems; see the install log"
msg_ok "Verification Finished"

cat <<EOF >/opt/openvas/NOTES.txt
OpenVAS (Greenbone Vulnerability Manager) notes
===============================================
- Web interface (GSA): https://<container-ip>:9392
- Credentials: /opt/openvas/credentials.txt (mode 600). Change the admin
  password after first login.
- Remote GSA access is enabled by the systemd drop-in
  /etc/systemd/system/gsad.service.d/listen.conf (--listen=0.0.0.0), which
  survives package upgrades; the packaged gsad unit is left unmodified.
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
