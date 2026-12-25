#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mollyim/mollysocket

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
  ca-certificates \
  jq
msg_ok "Installed Dependencies"

msg_info "Creating MollySocket User"
if ! id mollysocket &>/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin mollysocket
fi
msg_ok "Created MollySocket User"

msg_info "Installing MollySocket"
mkdir -p /opt/mollysocket

asset_arch=""
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) asset_arch="amd64" ;;
arm64 | aarch64) asset_arch="arm64" ;;
armhf | armv7l) asset_arch="arm_v7" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

# Upstream publishes bare binaries (mollysocket-linux_<arch>) without
# checksums, so the download relies on HTTPS from GitHub Releases.
fetch_and_deploy_gh_release "mollysocket" "mollyim/mollysocket" "singlefile" "latest" "/opt/mollysocket" "mollysocket-linux_${asset_arch}"

if ! /opt/mollysocket/mollysocket --version >/dev/null 2>&1; then
  msg_error "Downloaded MollySocket binary does not run on this system"
  exit 1
fi
chown root:mollysocket /opt/mollysocket/mollysocket
chmod 755 /opt/mollysocket/mollysocket
ln -sf /opt/mollysocket/mollysocket /usr/local/bin/mollysocket
msg_ok "Installed MollySocket"

msg_info "Creating Configuration"
if [[ ! -f /opt/mollysocket/conf.toml ]]; then
  cat <<'EOF' >/opt/mollysocket/conf.toml
# MollySocket configuration
# See https://github.com/mollyim/mollysocket#configuration
db = '/opt/mollysocket/mollysocket.db'
host = '0.0.0.0'
port = 8020
webserver = true
vapid_key_file = '/opt/mollysocket/vapid.key'

# WARNING: allowed_uuids = ['*'] lets any Signal account register with this
# server. After registering your own Molly account, restrict this to your
# account UUID (shown in Molly under Settings > Notifications >
# UnifiedPush), e.g. allowed_uuids = ['baab32b9-d60b-4c39-9e14-15d8f6e1527e']
allowed_uuids = ['*']

# If you self-host your UnifiedPush server (e.g. ntfy), add its endpoint
# here if you restrict this list, e.g.
# allowed_endpoints = ['https://push.mydomain.tld']
allowed_endpoints = ['*']
EOF
fi

if [[ ! -f /opt/mollysocket/vapid.key ]]; then
  vapid_tmp="$(mktemp)"
  if /opt/mollysocket/mollysocket vapid generate >"$vapid_tmp" && [[ -s "$vapid_tmp" ]]; then
    install -m 600 -o mollysocket -g mollysocket "$vapid_tmp" /opt/mollysocket/vapid.key
  else
    rm -f "$vapid_tmp"
    msg_error "Failed to generate VAPID key"
    exit 1
  fi
  rm -f "$vapid_tmp"
fi
msg_ok "Created Configuration"

msg_info "Setting Permissions"
chown -R mollysocket:mollysocket /opt/mollysocket
chown root:mollysocket /opt/mollysocket/mollysocket
chmod 750 /opt/mollysocket
chmod 640 /opt/mollysocket/conf.toml
chmod 600 /opt/mollysocket/vapid.key
msg_ok "Set Permissions"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/mollysocket.service
[Unit]
Description=MollySocket (UnifiedPush bridge for Molly)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=mollysocket
Group=mollysocket
Environment="RUST_LOG=info"
Environment="MOLLY_CONF=/opt/mollysocket/conf.toml"
WorkingDirectory=/opt/mollysocket
ExecStart=/opt/mollysocket/mollysocket server
Restart=on-failure
RestartSec=5
TimeoutStopSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/opt/mollysocket

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now mollysocket
if ! systemctl is-active --quiet mollysocket; then
  msg_error "MollySocket failed to start; check: journalctl -u mollysocket"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
