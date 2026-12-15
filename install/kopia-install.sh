#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://kopia.io/ | Github: https://github.com/kopia/kopia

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
  curl \
  ca-certificates
msg_ok "Installed Dependencies"

msg_info "Installing Kopia"
fetch_and_deploy_gh_release "kopia" "kopia/kopia" "prebuild" "latest" "/opt/kopia" "kopia-*-linux-$(arch_resolve x64 arm64).tar.gz"
chmod +x /opt/kopia/kopia
ln -sf /opt/kopia/kopia /usr/local/bin/kopia
msg_ok "Installed Kopia"

msg_info "Creating Kopia User"
if ! id kopia >/dev/null 2>&1; then
  $STD useradd -m -s /bin/bash kopia
fi
mkdir -p /home/kopia/.config/kopia /home/kopia/.cache/kopia /srv/kopia
chown -R kopia:kopia /home/kopia /srv/kopia
chmod 750 /home/kopia /srv/kopia
msg_ok "Created Kopia User"

msg_info "Creating Kopia Server Environment"
mkdir -p /etc/kopia
if [[ ! -f /etc/kopia/kopia.env ]]; then
  cat <<'EOF' >/etc/kopia/kopia.env
# Kopia server credentials. Fill in KOPIA_SERVER_PASSWORD before
# enabling kopia.service. systemd reads this file as root, so it
# stays root-owned with mode 600.
# KOPIA_PASSWORD is only needed if Kopia did not persist the
# repository password when the repository was created/connected.
KOPIA_SERVER_USERNAME=kopia
#KOPIA_SERVER_PASSWORD=
#KOPIA_PASSWORD=
EOF
fi
chmod 600 /etc/kopia/kopia.env
msg_ok "Created Kopia Server Environment"

msg_info "Creating Kopia Server Service"
cat <<EOF >/etc/systemd/system/kopia.service
[Unit]
Description=Kopia Server (web UI and repository server)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=kopia
Group=kopia
EnvironmentFile=/etc/kopia/kopia.env
ExecStart=/opt/kopia/kopia server start --insecure --address=0.0.0.0:51515 --no-check-for-updates
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
# kopia.service is intentionally not enabled here: 'kopia server start'
# refuses to run until a repository is created/connected ('kopia
# repository create ...' as the kopia user) and KOPIA_SERVER_PASSWORD
# is set in /etc/kopia/kopia.env. See the notes in
# frontend/public/json/kopia.json for the first-run steps.
msg_ok "Created Kopia Server Service (disabled until a repository is configured)"

motd_ssh
customize
cleanup_lxc
