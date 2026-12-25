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
# caddy (Debian 13 main) is the authenticating reverse proxy in front
# of ttyd; ttyd itself has no trixie package (verified absent from the
# amd64 + arm64 indexes), so it is installed below from the pinned
# upstream release instead of apt.
$STD apt-get install -y \
  ca-certificates \
  caddy \
  curl \
  openssl \
  tmux \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing ttyd"
# ttyd has no Debian 13 package; install the pinned upstream 1.7.7
# static binary, checksum-verified against the release SHA256SUMS.
# ttyd also logs its -c credential at notice level, which is exactly
# why authentication moves to Caddy below (see Creating Service).
TTYD_VERSION="1.7.7"
case "$(dpkg --print-architecture)" in
amd64)
  TTYD_ASSET="ttyd.x86_64"
  TTYD_SHA256="8a217c968aba172e0dbf3f34447218dc015bc4d5e59bf51db2f2cd12b7be4f55"
  ;;
arm64)
  TTYD_ASSET="ttyd.aarch64"
  TTYD_SHA256="b38acadd89d1d396a0f5649aa52c539edbad07f4bc7348b27b4f4b7219dd4165"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture)"
  exit 1
  ;;
esac
$STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  -o "/tmp/${TTYD_ASSET}" \
  "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/${TTYD_ASSET}"
echo "${TTYD_SHA256}  /tmp/${TTYD_ASSET}" | sha256sum -c - >/dev/null || {
  msg_error "ttyd checksum mismatch for ${TTYD_ASSET}; refusing to install."
  exit 1
}
$STD install -m 0755 "/tmp/${TTYD_ASSET}" /usr/local/bin/ttyd
rm -f "/tmp/${TTYD_ASSET}"
msg_ok "Installed ttyd ${TTYD_VERSION}"

msg_info "Creating auto-mcs User"
if ! id -u automcs >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir /var/lib/auto-mcs --shell /bin/bash automcs
fi
mkdir -p /var/lib/auto-mcs/.auto-mcs
chown -R automcs:automcs /var/lib/auto-mcs
msg_ok "Created auto-mcs User"

msg_info "Installing auto-mcs"
# Full explicit asset patterns per architecture: upstream ships
# auto-mcs-linux-<ver>.zip (amd64) and auto-mcs-linux-arm64-<ver>.zip,
# and arch_resolve "" "-arm64" yields "amd64" on amd64 (empty first
# argument falls back to the amd64 default), producing
# auto-mcs-linuxamd64-*.zip, which matches nothing. The amd64
# pattern anchors on a digit so it cannot also match the arm64
# archive (auto-mcs-linux-*.zip would match both).
case "$(dpkg --print-architecture)" in
amd64) AUTO_MCS_ASSET_PATTERN="auto-mcs-linux-[0-9]*.zip" ;;
arm64) AUTO_MCS_ASSET_PATTERN="auto-mcs-linux-arm64-*.zip" ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture)"
  exit 1
  ;;
esac
fetch_and_deploy_gh_release "auto-mcs" "macarooni-man/auto-mcs" "prebuild" "latest" "/opt/auto-mcs" "${AUTO_MCS_ASSET_PATTERN}"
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
URL: https://<container-ip>:8080 (self-signed certificate generated at install; expect a browser warning)
Username: ${WEB_USERNAME}
Password: ${WEB_PASSWORD}
EOF
chmod 600 /root/auto-mcs.creds
msg_ok "Generated Web UI Credentials"

msg_info "Creating Caddy Configuration"
# Authentication and TLS live here, not in ttyd: ttyd's -c flag would put
# the reversible password in the process command line (readable by every
# local user via /proc/<pid>/cmdline) and in its notice-level logs, and
# plain HTTP would expose the Basic credentials (and the writable
# terminal) to any network-path observer. Caddy terminates TLS with a
# self-signed certificate generated below, verifies the bcrypt hash,
# and injects X-Automcs-User, which ttyd trusts in -H mode; ttyd listens
# only on a unix socket in /run/auto-mcs (tmpfs, 0750 automcs:caddy), so
# no other local user can connect to it directly. The plaintext password
# exists only in the mode-600 files and never reaches a process argument,
# log line, systemd unit, or Caddyfile.
WEB_PASSWORD_HASH="$(printf '%s\n' "${WEB_PASSWORD}" | caddy hash-password)"
if [[ -z "${WEB_PASSWORD_HASH}" ]]; then
  msg_error "Failed to hash the generated Web UI password with caddy hash-password; refusing to continue."
  exit 1
fi
$STD openssl req -x509 -nodes -newkey rsa:2048 \
  -keyout /etc/caddy/auto-mcs.key -out /etc/caddy/auto-mcs.crt \
  -days 3650 -subj "/CN=auto-mcs" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
chgrp caddy /etc/caddy/auto-mcs.key
chmod 0640 /etc/caddy/auto-mcs.key
chmod 0644 /etc/caddy/auto-mcs.crt
$STD install -d -o automcs -g caddy -m 0750 /run/auto-mcs
cat <<EOF >/etc/caddy/Caddyfile
:${WEB_PORT} {
	tls /etc/caddy/auto-mcs.crt /etc/caddy/auto-mcs.key
	basicauth {
		${WEB_USERNAME} ${WEB_PASSWORD_HASH}
	}
	reverse_proxy unix//run/auto-mcs/ttyd.sock {
		header_up X-Automcs-User {http.auth.user.id}
	}
}
EOF
chmod 0640 /etc/caddy/Caddyfile
chgrp caddy /etc/caddy/Caddyfile
$STD caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
msg_ok "Created Caddy Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/auto-mcs.service
[Unit]
Description=auto-mcs Minecraft Server Manager
After=caddy.service
Requires=caddy.service

[Service]
Type=simple
User=automcs
EnvironmentFile=/etc/auto-mcs.env
Environment=HOME=/var/lib/auto-mcs
WorkingDirectory=/opt/auto-mcs
RuntimeDirectory=auto-mcs
RuntimeDirectoryMode=0750
ExecStartPre=-/usr/bin/tmux kill-session -t auto-mcs
ExecStartPre=/usr/bin/install -d -o automcs -g caddy -m 0750 /run/auto-mcs
ExecStart=/usr/local/bin/ttyd -i /run/auto-mcs/ttyd.sock -U automcs:caddy -H X-Automcs-User -W -t disableLeaveAlert=true -t titleFixed=auto-mcs -t fontSize=20 -t theme={"background":"#1A1A1A"} tmux -u -2 new -A -s auto-mcs -- /opt/auto-mcs/auto-mcs -s
ExecStopPost=-/usr/bin/tmux kill-session -t auto-mcs
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl restart caddy
$STD systemctl enable -q --now auto-mcs
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
