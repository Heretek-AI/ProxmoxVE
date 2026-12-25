#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://dashy.to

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
  curl
msg_ok "Installed Dependencies"

NODE_VERSION="24" NODE_MODULE="yarn" setup_nodejs

msg_info "Installing Dashy"
fetch_and_deploy_gh_release "dashy" "Lissy93/dashy" "prebuild" "latest" "/opt/dashy" "dashy-*.tar.gz"
msg_ok "Installed Dashy"

msg_info "Building Dashy"
cd /opt/dashy || exit 1
$STD yarn install --ignore-engines --network-timeout 300000
msg_ok "Built Dashy"

msg_info "Creating Dashy User"
id dashy >/dev/null 2>&1 || $STD useradd --create-home --home-dir /opt/dashy --shell /usr/sbin/nologin dashy
mkdir -p /opt/dashy/user-data
chown -R dashy:dashy /opt/dashy
msg_ok "Created Dashy User"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/dashy.service
[Unit]
Description=Dashy dashboard
After=network.target

[Service]
Type=simple
User=dashy
WorkingDirectory=/opt/dashy
Environment=NODE_ENV=production
Environment=PORT=4000
ExecStart=/usr/bin/node server.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable --now dashy
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
