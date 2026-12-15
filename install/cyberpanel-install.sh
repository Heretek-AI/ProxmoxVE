#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://cyberpanel.net | Github: https://github.com/usmannasir/cyberpanel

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
  wget \
  openssl \
  ca-certificates
msg_ok "Installed Dependencies"

msg_info "Installing CyberPanel"
# Upstream installs unattended when arguments are given: `-v ols` selects
# OpenLiteSpeed and silent mode, and the defaults are the full stack
# (Postfix, PowerDNS, Pure-FTPd, local MariaDB). The admin password is not
# passed on the command line: CP_ADMIN_PASSWORD_FILE names a root-only file
# whose first line is the password (upstream requires owner root, mode 600,
# at least 8 characters) and the installer stores it itself at
# /etc/cyberpanel/adminPass. The password is generated here so that no
# well-known default password is ever used.
CP_PASS_FILE="/root/.cyberpanel-admin-password"
(
  umask 077
  openssl rand -hex 16 >"$CP_PASS_FILE"
)
chmod 600 "$CP_PASS_FILE"
tmpdir="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://raw.githubusercontent.com/usmannasir/cyberpanel/stable/install.sh" -o "${tmpdir}/install.sh"
(cd "${tmpdir}" && CP_ADMIN_PASSWORD_FILE="$CP_PASS_FILE" bash ./install.sh -v ols)
rm -rf "${tmpdir}"
msg_ok "Installed CyberPanel"

if [[ ! -d /usr/local/CyberCP ]]; then
  msg_error "CyberPanel installation did not produce /usr/local/CyberCP"
  exit 1
fi

CP_ADMIN_PASSWORD="$(cat "$CP_PASS_FILE")"
LOCAL_IP="$(hostname -I | awk '{print $1}')"
URL_HOST="${LOCAL_IP}"
if [[ "${LOCAL_IP}" == *:* ]]; then
  URL_HOST="[${LOCAL_IP}]"
fi

cat <<EOF >/root/cyberpanel.credentials
CyberPanel Administration Interface
URL: https://${URL_HOST}:8090
Username: admin
Password: ${CP_ADMIN_PASSWORD}
EOF
chmod 600 /root/cyberpanel.credentials
rm -f "$CP_PASS_FILE"

motd_ssh
customize
cleanup_lxc
