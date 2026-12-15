#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theengs/gateway

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  bluez \
  build-essential \
  ca-certificates \
  curl \
  dbus \
  jq
msg_ok "Installed Dependencies"

# Pinned upstream release from PyPI (theengs/gateway v1.8.0). The package
# is installed into an isolated venv with uv; upstream's own install path
# is `pip install TheengsGateway` (README). theengsdecoder ships source
# only on PyPI, so its C++ extension is compiled during install - hence
# build-essential above. BlueZ/D-Bus provide the Linux BLE backend that
# bleak talks to.
THEENGSGW_VERSION="1.8.0"
THEENGSGW_MQTT_HOST="${var_mqtt_host:-127.0.0.1}"
THEENGSGW_MQTT_PORT="${var_mqtt_port:-1883}"
THEENGSGW_MQTT_USER="${var_mqtt_user:-}"
THEENGSGW_MQTT_PASS="${var_mqtt_pass:-}"

# Managed Python must live outside /root: the service unit sets
# ProtectHome=yes, so an interpreter under ~/.local would be
# inaccessible to ExecStart.
UV_PYTHON_INSTALL_DIR="/opt/theengs-gateway/uv-python" PYTHON_VERSION="3.13" setup_uv

msg_info "Installing Theengs Gateway v${THEENGSGW_VERSION}"
mkdir -p /opt/theengs-gateway
UV_PYTHON_INSTALL_DIR="/opt/theengs-gateway/uv-python" $STD uv venv --clear /opt/theengs-gateway/venv
$STD uv pip install -p /opt/theengs-gateway/venv/bin/python "TheengsGateway==${THEENGSGW_VERSION}"
if ! /opt/theengs-gateway/venv/bin/python -m TheengsGateway -h >/dev/null 2>&1; then
  msg_error "Installed Theengs Gateway does not run"
  exit 1
fi
printf 'v%s\n' "${THEENGSGW_VERSION}" >"$HOME/.theengs-gateway"
msg_ok "Installed Theengs Gateway v${THEENGSGW_VERSION}"

msg_info "Creating Configuration"
# Upstream merges this file over its built-in defaults and rewrites the
# full merged configuration back on start, so seeding the MQTT endpoint
# is enough. Mode 0600: the file may contain the broker password.
if ! jq -n \
  --arg host "${THEENGSGW_MQTT_HOST}" \
  --argjson port "${THEENGSGW_MQTT_PORT}" \
  --arg user "${THEENGSGW_MQTT_USER}" \
  --arg pass "${THEENGSGW_MQTT_PASS}" \
  '{host: $host, port: $port, user: $user, pass: $pass}' \
  >/opt/theengs-gateway/theengsgw.conf; then
  msg_error "Invalid MQTT settings (check var_mqtt_host/var_mqtt_port)"
  exit 1
fi
chmod 600 /opt/theengs-gateway/theengsgw.conf
msg_ok "Created Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/theengs-gateway.service
[Unit]
Description=Theengs Gateway BLE to MQTT
Documentation=https://github.com/theengs/gateway
After=network-online.target bluetooth.service dbus.service
Wants=network-online.target bluetooth.service dbus.service

[Service]
Type=simple
WorkingDirectory=/opt/theengs-gateway
ExecStart=/opt/theengs-gateway/venv/bin/python -m TheengsGateway -c /opt/theengs-gateway/theengsgw.conf
Restart=on-failure
RestartSec=5
SyslogIdentifier=theengs-gateway
NoNewPrivileges=yes
# PrivateDevices must stay off so the BLE devices BlueZ exposes stay
# visible to the gateway. (USB Bluetooth passthrough to an LXC cannot
# work - the container's own network namespace rejects Bluetooth
# sockets - so a host rfkill bind does not help either; use a VM.)
PrivateDevices=no
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/opt/theengs-gateway
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK AF_BLUETOOTH
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q bluetooth
$STD systemctl enable -q theengs-gateway
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
