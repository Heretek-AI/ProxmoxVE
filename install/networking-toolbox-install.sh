#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lissy93/networking-toolbox

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream pins Node 22 (.nvmrc: 22.20.0; Dockerfile: node:22-alpine) and
# documents a non-Docker path: `npm run build:node`, then `node build`
# (README "Option 3 - Source: Node"). The release tarball ships a static
# build/, so the node adapter build below replaces it.
NODE_VERSION="22" setup_nodejs

msg_info "Creating Networking Toolbox User"
if ! id networking-toolbox &>/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin networking-toolbox
fi
msg_ok "Created Networking Toolbox User"

fetch_and_deploy_gh_release "networking-toolbox" "lissy93/networking-toolbox" "tarball"

msg_info "Building Networking Toolbox (Patience)"
cd /opt/networking-toolbox
$STD npm ci --no-audit --no-fund
$STD npm run build:node
if [[ ! -f /opt/networking-toolbox/build/handler.js ]]; then
  msg_error "Node build output missing (build/handler.js); refusing to start a static build"
  exit 1
fi
$STD npm prune --omit=dev --no-audit --no-fund
chown -R networking-toolbox:networking-toolbox /opt/networking-toolbox
msg_ok "Built Networking Toolbox"

msg_info "Creating Service"
NODE_BIN="$(command -v node)"
cat <<EOF >/etc/systemd/system/networking-toolbox.service
[Unit]
Description=Networking Toolbox
After=network.target

[Service]
Type=simple
User=networking-toolbox
WorkingDirectory=/opt/networking-toolbox
Environment=NODE_ENV=production
Environment=PORT=3000
Environment=HOST=0.0.0.0
ExecStart=${NODE_BIN} build
Restart=always
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now networking-toolbox
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
