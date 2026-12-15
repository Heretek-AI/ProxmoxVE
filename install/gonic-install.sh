#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sentriz/gonic

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y ffmpeg
msg_ok "Installed Dependencies"

case "$(uname -m)" in
x86_64 | amd64) GONIC_ARCH="amd64" ;;
aarch64 | arm64) GONIC_ARCH="arm64" ;;
i386 | i486 | i586 | i686) GONIC_ARCH="386" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Gonic"
fetch_and_deploy_gh_release "gonic" "sentriz/gonic" "singlefile" "latest" "/usr/local/bin" "gonic-linux-${GONIC_ARCH}-v*"
chmod +x /usr/local/bin/gonic
msg_ok "Installed Gonic"

msg_info "Creating Gonic User"
$STD adduser --system --no-create-home --group gonic
msg_ok "Created Gonic User"

prompt="${var_gonic_music_path:-}"
[[ -n "$prompt" ]] || read -r -p "${TAB3}Music directory (default: /srv/audio/music): " prompt
GONIC_MUSIC_PATH="${prompt:-/srv/audio/music}"
if [[ "$GONIC_MUSIC_PATH" != /* ]]; then
  msg_warn "Music path must be absolute; using /srv/audio/music"
  GONIC_MUSIC_PATH="/srv/audio/music"
fi

msg_info "Creating Directories"
mkdir -p /etc/gonic /var/lib/gonic /var/cache/gonic "$GONIC_MUSIC_PATH" /srv/audio/podcasts /srv/audio/playlists
chown -R gonic:gonic /var/lib/gonic /var/cache/gonic /srv/audio/podcasts /srv/audio/playlists
msg_ok "Created Directories"

msg_info "Creating Configuration"
cat <<EOF >/etc/gonic/config
# Gonic system-wide configuration. See the wiki for all options.
listen-addr 0.0.0.0:4747
db-path /var/lib/gonic/gonic.db
music-path $GONIC_MUSIC_PATH
podcast-path /srv/audio/podcasts
playlists-path /srv/audio/playlists
cache-path /var/cache/gonic
EOF
msg_ok "Created Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/gonic.service
[Unit]
Description=Gonic Music Server
After=network.target

[Service]
Type=simple
User=gonic
Group=gonic
StateDirectory=gonic
CacheDirectory=gonic
ExecStart=/usr/local/bin/gonic -config-path /etc/gonic/config
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now gonic
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
