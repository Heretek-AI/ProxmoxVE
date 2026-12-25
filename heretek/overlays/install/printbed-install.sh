#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/prosthetichead/printBed

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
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
  ca-certificates \
  curl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; PrintBed needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

# PrintBed's only documented install method is its Docker image
# (upstream README: "Currently printBed is only available via Docker"):
# prosthetichead/printbed:latest, published 4040:8080, with the SQLite
# database and uploaded images under /appdata and the user's model
# files under /print-files. There is no native package or release
# binary to install instead, and the app catalogues model files on
# disk — it does not talk to a printer over serial or USB, so no
# hardware passthrough is needed.
msg_info "Creating PrintBed Directories"
mkdir -p /opt/printbed/appdata /opt/printbed/print-files
msg_ok "Created PrintBed Directories"

msg_info "Creating PrintBed Compose File"
cat <<'EOF' >/opt/printbed/docker-compose.yml
services:
  printbed:
    container_name: printbed
    image: prosthetichead/printbed:latest
    restart: unless-stopped
    ports:
      - "4040:8080"
    volumes:
      - /opt/printbed/appdata:/appdata
      - /opt/printbed/print-files:/print-files
EOF
msg_ok "Created PrintBed Compose File"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/printbed.service
[Unit]
Description=PrintBed - 3D printer model asset management (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/printbed
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Service"

msg_info "Pulling PrintBed Image (prosthetichead/printbed:latest)"
(cd /opt/printbed && $STD docker compose pull) || {
  msg_error "Pulling prosthetichead/printbed:latest failed"
  exit 1
}
msg_ok "Pulled PrintBed Image"

msg_info "Starting PrintBed Service"
if ! systemctl enable -q --now printbed; then
  msg_error "Failed to start PrintBed; check journalctl -u printbed"
  exit 1
fi
msg_ok "Started PrintBed Service"

# Type=simple: the start above returns as soon as the compose process
# forks, before the app itself answers. Probe loopback with a bounded
# retry and fail the install if PrintBed never becomes reachable,
# instead of reporting success for a service that is not up.
msg_info "Waiting for PrintBed to become reachable"
printbed_ready=""
for attempt in $(seq 1 30); do
  if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:4040/" >/dev/null 2>&1; then
    printbed_ready=1
    break
  fi
  if [[ "$attempt" -lt 30 ]]; then
    sleep 1
  fi
done
if [[ -z "${printbed_ready}" ]]; then
  msg_error "PrintBed did not become reachable on port 4040; check journalctl -u printbed"
  exit 1
fi
msg_ok "PrintBed is reachable"

motd_ssh
customize
cleanup_lxc
