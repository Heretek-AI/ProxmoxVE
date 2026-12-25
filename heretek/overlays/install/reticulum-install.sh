#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/markqvist/Reticulum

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

# Pinned upstream release from PyPI (markqvist/Reticulum 1.6.2). The
# package name on PyPI is "rns" (upstream install path: `pip install
# rns`); it is installed into an isolated venv at /opt/reticulum/venv
# with uv. rnsd is the system daemon in that package.
RETICULUM_VERSION="1.6.2"
RETICULUM_PORT="${var_reticulum_port:-4242}"
[[ "${RETICULUM_PORT}" =~ ^[0-9]+$ ]] && ((RETICULUM_PORT >= 1 && RETICULUM_PORT <= 65535)) || {
  msg_error "Invalid Reticulum TCP listen port: ${RETICULUM_PORT} (set var_reticulum_port to 1-65535)"
  exit 1
}

msg_info "Creating Reticulum User"
mkdir -p /opt/reticulum /etc/reticulum
if ! id reticulum >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /opt/reticulum --shell /usr/sbin/nologin reticulum
fi
chown reticulum:reticulum /opt/reticulum
msg_ok "Created Reticulum User"

# Managed Python must live outside /root: the service unit sets
# ProtectHome=yes, so an interpreter under ~/.local would be
# inaccessible to ExecStart.
UV_PYTHON_INSTALL_DIR="/opt/reticulum/uv-python" PYTHON_VERSION="3.13" setup_uv

msg_info "Installing Reticulum v${RETICULUM_VERSION}"
UV_PYTHON_INSTALL_DIR="/opt/reticulum/uv-python" $STD uv venv --clear /opt/reticulum/venv
$STD uv pip install -p /opt/reticulum/venv/bin/python "rns==${RETICULUM_VERSION}"
if ! /opt/reticulum/venv/bin/rnsd --version >/dev/null 2>&1; then
  msg_error "Installed Reticulum does not run"
  exit 1
fi
# Version marker read by check_for_gh_release. The "reticulum-version"
# name (not "reticulum") keeps $HOME/.reticulum free as Reticulum's
# own default config directory; upstream tags are bare versions.
printf '%s\n' "${RETICULUM_VERSION}" >"$HOME/.reticulum-version"
msg_ok "Installed Reticulum v${RETICULUM_VERSION}"

msg_info "Creating Configuration"
# /etc/reticulum is the first directory Reticulum searches for a
# configuration (ahead of ~/.config/reticulum and ~/.reticulum), so
# the daemon and the rn* utilities all find this config regardless
# of the invoking user. Only seed it when missing: a re-run must
# never clobber interfaces the operator added by hand.
if [[ ! -f /etc/reticulum/config ]]; then
  cat >/etc/reticulum/config <<EOF
# Reticulum configuration - transport node
# Manual: https://reticulum.network/manual/using.html
# Run "rnsd --exampleconfig" for every available option.

[reticulum]
# Transport enabled: this node routes traffic for other peers,
# passes announces and serves path requests.
enable_transport = Yes
share_instance = Yes

[logging]
loglevel = 4

[interfaces]
  # TCP listener for peers over IP networks (mode gateway lets
  # clients through this interface resolve paths via this node).
  # Connect to it with a TCPClientInterface using target_port
  # ${RETICULUM_PORT} on this node's address.
  [[TCP Server Interface]]
    type = TCPServerInterface
    enabled = yes
    mode = gateway
    listen_ip = 0.0.0.0
    listen_port = ${RETICULUM_PORT}

  # Link-local discovery of other Reticulum nodes on the same
  # LAN segment over UDP multicast (ports 29716 and 42671).
  [[Default Interface]]
    type = AutoInterface
    enabled = yes
EOF
  msg_ok "Created Configuration"
else
  msg_ok "Keeping existing /etc/reticulum/config"
fi
# Storage (transport identity, known destinations) and the logfile
# are created by rnsd inside this directory, so the service user
# must own it. Mode 0640 on the config: it may later hold an
# interface passphrase or RPC key.
chown -R reticulum:reticulum /etc/reticulum
chmod 0750 /etc/reticulum
chmod 0640 /etc/reticulum/config

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/reticulum.service
[Unit]
Description=Reticulum Network Stack Daemon (transport node)
Documentation=https://reticulum.network/manual/using.html
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=reticulum
Group=reticulum
WorkingDirectory=/opt/reticulum
Environment=MALLOC_ARENA_MAX=2
ExecStart=/opt/reticulum/venv/bin/rnsd --config /etc/reticulum --service
Restart=always
RestartSec=3
SyslogIdentifier=reticulum
NoNewPrivileges=yes
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/etc/reticulum
LockPersonality=yes
RemoveIPC=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now reticulum
msg_ok "Created Service"

msg_info "Verifying Reticulum Service"
attempt=0
while ((attempt < 10)); do
  if systemctl is-active --quiet reticulum; then
    break
  fi
  attempt=$((attempt + 1))
  sleep 1
done
if ! systemctl is-active --quiet reticulum; then
  msg_error "Reticulum service failed to start - see /etc/reticulum/logfile"
  exit 1
fi
msg_ok "Reticulum Service Running"

motd_ssh
customize
cleanup_lxc
