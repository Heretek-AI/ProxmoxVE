#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jamcalli/Pulsarr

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
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating Pulsarr User"
if ! getent group pulsarr >/dev/null; then
  $STD groupadd pulsarr
fi
if ! id pulsarr >/dev/null 2>&1; then
  $STD useradd -r -s /usr/sbin/nologin -M -g pulsarr pulsarr
fi
msg_ok "Created Pulsarr User"

fetch_and_deploy_gh_release "pulsarr" "jamcalli/Pulsarr" "prebuild" "latest" "/opt/pulsarr" "pulsarr-*-linux-$(arch_resolve x64 arm64).zip"

msg_info "Configuring Pulsarr"
mkdir -p /opt/pulsarr/data/db /opt/pulsarr/data/logs
if [[ ! -f /opt/pulsarr/.env ]]; then
  cp /opt/pulsarr/.env.example /opt/pulsarr/.env
fi
chown root:root /opt/pulsarr
chmod 755 /opt/pulsarr
find /opt/pulsarr -mindepth 1 -maxdepth 1 ! -name data -exec chown -R root:root {} +
chown -R pulsarr:pulsarr /opt/pulsarr/data
chown root:pulsarr /opt/pulsarr/.env
chmod 640 /opt/pulsarr/.env
chmod +x /opt/pulsarr/start.sh
if [[ -f /opt/pulsarr/bun ]]; then
  chmod +x /opt/pulsarr/bun
fi
msg_ok "Configured Pulsarr"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/pulsarr.service
[Unit]
Description=Pulsarr
After=network.target

[Service]
Type=simple
User=pulsarr
Group=pulsarr
WorkingDirectory=/opt/pulsarr
ExecStart=/opt/pulsarr/start.sh
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/opt/pulsarr/data

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now pulsarr
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
