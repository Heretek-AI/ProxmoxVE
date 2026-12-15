#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cry-inc/dmarc-report-viewer

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  curl \
  unzip \
  ca-certificates
msg_ok "Installed Dependencies"

msg_info "Installing DMARC Report Viewer"
fetch_and_deploy_gh_release "dmarc-report-viewer" "cry-inc/dmarc-report-viewer" "prebuild" "latest" "/opt/dmarc-report-viewer" "linux-$(arch_resolve "x86_64" "aarch64").zip"

if [[ ! -x /opt/dmarc-report-viewer/dmarc-report-viewer ]]; then
  BIN_PATH="$(find /opt/dmarc-report-viewer -name dmarc-report-viewer -type f | head -n 1)"
  if [[ -n "$BIN_PATH" && "$BIN_PATH" != "/opt/dmarc-report-viewer/dmarc-report-viewer" ]]; then
    mv "$BIN_PATH" /opt/dmarc-report-viewer/dmarc-report-viewer
  fi
fi
chmod +x /opt/dmarc-report-viewer/dmarc-report-viewer
msg_ok "Installed DMARC Report Viewer"

msg_info "Creating Configuration"
WEBUI_PASSWORD="$(random_password 16)"
cat <<EOF >/opt/dmarc-report-viewer/dmarc-report-viewer.env
IMAP_HOST=
IMAP_USER=
IMAP_PASSWORD=
IMAP_PORT=993
HTTP_SERVER_PORT=8080
HTTP_SERVER_USER=dmarc
HTTP_SERVER_PASSWORD=${WEBUI_PASSWORD}
EOF
chmod 600 /opt/dmarc-report-viewer/dmarc-report-viewer.env
cat <<EOF >~/dmarc-report-viewer.creds
DMARC Report Viewer Credentials
Web UI Address: http://<container-ip>:8080
Username: dmarc
Password: ${WEBUI_PASSWORD}

Set IMAP_HOST, IMAP_USER and IMAP_PASSWORD in
/opt/dmarc-report-viewer/dmarc-report-viewer.env, then run:
systemctl restart dmarc-report-viewer
EOF
chmod 600 ~/dmarc-report-viewer.creds
msg_ok "Created Configuration"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/dmarc-report-viewer.service
[Unit]
Description=DMARC Report Viewer
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/dmarc-report-viewer
EnvironmentFile=/opt/dmarc-report-viewer/dmarc-report-viewer.env
ExecStart=/opt/dmarc-report-viewer/dmarc-report-viewer
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now dmarc-report-viewer
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
