#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/macarooni-man/auto-mcs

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
  openssl \
  tmux \
  ttyd \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating auto-mcs User"
if ! id -u automcs >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir /var/lib/auto-mcs --shell /bin/bash automcs
fi
mkdir -p /var/lib/auto-mcs/.auto-mcs
chown -R automcs:automcs /var/lib/auto-mcs
msg_ok "Created auto-mcs User"

msg_info "Installing auto-mcs"
fetch_and_deploy_gh_release "auto-mcs" "macarooni-man/auto-mcs" "prebuild" "latest" "/opt/auto-mcs" "auto-mcs-linux$(arch_resolve "" "-arm64")-*.zip"
chmod 755 /opt/auto-mcs/auto-mcs
msg_ok "Installed auto-mcs"

msg_info "Generating Web UI Credentials"
WEB_USERNAME="admin"
WEB_PASSWORD="$(openssl rand -hex 24)"
cat <<EOF >/etc/auto-mcs.env
WEB_PORT=8080
WEB_USERNAME=${WEB_USERNAME}
WEB_PASSWORD=${WEB_PASSWORD}
EOF
chmod 600 /etc/auto-mcs.env
cat <<EOF >/root/auto-mcs.creds
auto-mcs Web UI Credentials
URL: http://<container-ip>:8080
Username: ${WEB_USERNAME}
Password: ${WEB_PASSWORD}
EOF
chmod 600 /root/auto-mcs.creds
msg_ok "Generated Web UI Credentials"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/auto-mcs.service
[Unit]
Description=auto-mcs Minecraft Server Manager
After=network.target

[Service]
Type=simple
User=automcs
EnvironmentFile=/etc/auto-mcs.env
Environment=HOME=/var/lib/auto-mcs
WorkingDirectory=/opt/auto-mcs
ExecStartPre=-/usr/bin/tmux kill-session -t auto-mcs
ExecStart=/usr/bin/ttyd -p ${WEB_PORT} -c ${WEB_USERNAME}:${WEB_PASSWORD} -W -t disableLeaveAlert=true -t titleFixed=auto-mcs -t fontSize=20 -t theme={"background":"#1A1A1A"} tmux -u -2 new -A -s auto-mcs -- /opt/auto-mcs/auto-mcs -s
ExecStopPost=-/usr/bin/tmux kill-session -t auto-mcs
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now auto-mcs
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
