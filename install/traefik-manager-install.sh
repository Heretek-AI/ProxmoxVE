#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chr0nzz/traefik-manager

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Traefik Manager ships an official native Linux install (Python 3.11+ venv +
# gunicorn under systemd) at https://traefik-manager.xyzlab.dev/linux.html;
# this installer follows it rather than wrapping the app in Docker, which
# would need Docker-in-LXC nesting and a socket/volume dance for zero gain.

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

RELEASE=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 https://api.github.com/repos/chr0nzz/traefik-manager/releases/latest | jq -r '.tag_name')
[[ "$RELEASE" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not read the latest Traefik Manager release"
  exit 1
}

msg_info "Creating Service User"
id traefik-manager >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin traefik-manager
msg_ok "Created Service User"

msg_info "Installing Traefik Manager ${RELEASE}"
if [[ -d /opt/traefik-manager/.git ]]; then
  runuser -u traefik-manager -- git -C /opt/traefik-manager fetch --tags --quiet origin
  runuser -u traefik-manager -- git -C /opt/traefik-manager checkout --quiet "$RELEASE"
else
  # /opt is root-owned on a fresh container; the service user cannot create
  # the checkout directory itself, so create it writable before cloning.
  install -d -o traefik-manager -g traefik-manager /opt/traefik-manager
  runuser -u traefik-manager -- git clone --quiet --branch "$RELEASE" --depth 1 https://github.com/chr0nzz/traefik-manager.git /opt/traefik-manager
fi
runuser -u traefik-manager -- python3 -m venv /opt/traefik-manager/venv
runuser -u traefik-manager -- /opt/traefik-manager/venv/bin/pip install --quiet --upgrade -r /opt/traefik-manager/requirements.txt gunicorn
runuser -u traefik-manager -- bash /opt/traefik-manager/scripts/setup-assets.sh >/dev/null 2>&1
printf '%s\n' "${RELEASE#v}" >"${HOME:-/root}/.traefik-manager"
msg_ok "Installed Traefik Manager ${RELEASE}"

msg_info "Configuring Traefik Manager"
mkdir -p /etc/traefik /var/lib/traefik-manager/backups /var/lib/traefik-manager/signals
[[ -f /etc/traefik/dynamic.yml ]] || cat <<'EOF' >/etc/traefik/dynamic.yml
# Traefik Manager writes routes, middlewares and services here.
# Point Traefik's file provider at this file (or set CONFIG_PATH below).
http: {}
EOF
chown traefik-manager:traefik-manager /etc/traefik /etc/traefik/dynamic.yml
chown traefik-manager:traefik-manager /var/lib/traefik-manager /var/lib/traefik-manager/backups /var/lib/traefik-manager/signals

cat <<'EOF' >/etc/systemd/system/traefik-manager.service
[Unit]
Description=Traefik Manager
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=traefik-manager
WorkingDirectory=/opt/traefik-manager
Environment=HOME=/opt/traefik-manager
ExecStart=/opt/traefik-manager/venv/bin/gunicorn --config /opt/traefik-manager/gunicorn.conf.py --bind 0.0.0.0:5000 app:app
Environment=CONFIG_PATH=/etc/traefik/dynamic.yml
Environment=BACKUP_DIR=/var/lib/traefik-manager/backups
Environment=SETTINGS_PATH=/var/lib/traefik-manager/manager.yml
Environment=COOKIE_SECURE=false
Environment=TRAEFIK_API_URL=http://127.0.0.1:8080
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=/etc/traefik /var/lib/traefik-manager /opt/traefik-manager

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now traefik-manager
msg_ok "Configured Traefik Manager"

motd_ssh
customize
cleanup_lxc
