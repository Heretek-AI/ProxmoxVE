#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/filegator/filegator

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
  jq
msg_ok "Installed Dependencies"

msg_info "Creating FileGator User"
if ! id filegator &>/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin filegator
fi
msg_ok "Created FileGator User"

msg_info "Installing FileGator"
mkdir -p /opt/filegator

asset_arch=""
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) asset_arch="amd64" ;;
arm64 | aarch64) asset_arch="arm64" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

# FileGator v8 ships per-platform release archives
# (filegator_<version>_linux_<arch>.tar.gz) containing a single static
# binary (no PHP, no Apache). The asset pattern is version-agnostic so
# check_for_gh_release / fetch_and_deploy_gh_release keep tracking the
# latest upstream release on update.
fetch_and_deploy_gh_release "filegator" "filegator/filegator" "prebuild" "latest" "/opt/filegator" "filegator_*_linux_${asset_arch}.tar.gz"

if ! /opt/filegator/filegator -h >/dev/null 2>&1; then
  msg_error "Downloaded FileGator binary does not run on this system"
  exit 1
fi
chown root:filegator /opt/filegator/filegator
chmod 755 /opt/filegator/filegator
ln -sf /opt/filegator/filegator /usr/local/bin/filegator
msg_ok "Installed FileGator"

msg_info "Setting Permissions"
mkdir -p /opt/filegator/private /opt/filegator/repository
chown -R filegator:filegator /opt/filegator/private /opt/filegator/repository
chmod 700 /opt/filegator/private
chmod 600 /opt/filegator/private/* 2>/dev/null || true
msg_ok "Set Permissions"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/filegator.service
[Unit]
Description=FileGator (self-hosted web file manager)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=filegator
Group=filegator
EnvironmentFile=-/opt/filegator/admin-password.env
WorkingDirectory=/opt/filegator
ExecStart=/opt/filegator/filegator -init -addr 0.0.0.0:8080
Restart=on-failure
RestartSec=5
TimeoutStopSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/opt/filegator

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Service"

# Generate a unique admin password and seed it via
# FILEGATOR_ADMIN_PASSWORD on the first start only (FileGator ignores
# the variable once the admin password has been changed, so it is
# safe to pass). This replaces the published default admin123
# without ever printing the password to the install log: the
# variable is written only to the mode-600 EnvironmentFile, and
# systemd-analyze verify below runs offline without expanding it.
ADMIN_PASSWORD="$(head -c 18 /dev/urandom | base64 | tr -d '\n' | tr '+/' '-_')"
if [[ -z "${ADMIN_PASSWORD}" ]]; then
  msg_error "Failed to generate admin password"
  exit 1
fi
install -m 600 -o filegator -g filegator /dev/null /opt/filegator/admin-password.env
printf 'FILEGATOR_ADMIN_PASSWORD=%s\n' "${ADMIN_PASSWORD}" >/opt/filegator/admin-password.env

$STD systemd-analyze verify filegator.service

msg_info "Enabling FileGator Service"
$STD systemctl enable -q --now filegator
if ! systemctl is-active --quiet filegator; then
  msg_error "FileGator failed to start; check: journalctl -u filegator"
  exit 1
fi
msg_ok "Started FileGator"

msg_info "Verifying FileGator is responding"
verify_ok=0
for _ in $(seq 1 15); do
  if curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:8080/"; then
    verify_ok=1
    break
  fi
  sleep 2
done
if [[ "${verify_ok}" != "1" ]]; then
  msg_error "FileGator did not respond on port 8080 after start; check: journalctl -u filegator"
  exit 1
fi
msg_ok "FileGator is responding on port 8080"

# The EnvironmentFile has served its one-time purpose: the generated
# password is now the bcrypt hash in private/users.json. Remove the
# plaintext copy so no credential lingers on disk beyond the
# credentials.txt record below.
rm -f /opt/filegator/admin-password.env

install -m 600 -o filegator -g filegator /dev/null /opt/filegator/credentials.txt
cat <<EOF >/opt/filegator/credentials.txt
FileGator
=========
URL:      http://$(hostname -I | awk '{print $1}'):8080
Username: admin
Password: ${ADMIN_PASSWORD}

Change the admin password immediately after first login.
Private data (config.json, users.json): /opt/filegator/private (mode 700)
Managed files:                          /opt/filegator/repository
EOF
chmod 600 /opt/filegator/credentials.txt
msg_ok "Stored Credentials in /opt/filegator/credentials.txt"

motd_ssh
customize
cleanup_lxc
