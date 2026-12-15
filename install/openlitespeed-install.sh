#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openlitespeed.org | Github: https://github.com/litespeedtech/openlitespeed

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
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing OpenLiteSpeed"
OLS_RELEASE="$(get_latest_github_release "litespeedtech/openlitespeed")"
OLS_RELEASE="${OLS_RELEASE#v}"
OLS_ARCH="x86_64"
[[ "$(arch)" == "aarch64" ]] && OLS_ARCH="aarch64"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://github.com/litespeedtech/openlitespeed/releases/download/v${OLS_RELEASE}/openlitespeed-${OLS_RELEASE}-${OLS_ARCH}-linux.tgz" -o /tmp/openlitespeed.tgz
rm -rf /tmp/openlitespeed
mkdir -p /tmp/openlitespeed
tar -xzf /tmp/openlitespeed.tgz -C /tmp/openlitespeed
rm -f /tmp/openlitespeed.tgz
OLS_ADMIN_PASSWORD="$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 20)"
$STD bash /tmp/openlitespeed/install.sh /usr/local/lsws nobody nobody admin "$OLS_ADMIN_PASSWORD" root@localhost yes 7080 no /tmp yes 8088 no
rm -rf /tmp/openlitespeed
echo "${OLS_RELEASE}" >/usr/local/lsws/VERSION_INSTALLED
msg_ok "Installed OpenLiteSpeed"

cat <<EOF >/root/openlitespeed.credentials
OpenLiteSpeed Administration Interface
URL: <container-ip>:7080
Username: admin
Password: ${OLS_ADMIN_PASSWORD}
EOF
chmod 600 /root/openlitespeed.credentials

msg_info "Enabling OpenLiteSpeed Service"
sed -i 's|^ExecStart=.*|ExecStart=/usr/local/lsws/bin/lswsctrl start|' /lib/systemd/system/lshttpd.service
sed -i 's|^ExecReload=.*|ExecReload=/usr/local/lsws/bin/lswsctrl restart|' /lib/systemd/system/lshttpd.service
sed -i 's|^ExecStop=.*|ExecStop=/usr/local/lsws/bin/lswsctrl stop|' /lib/systemd/system/lshttpd.service
sed -i 's|^PIDFile=.*|PIDFile=/tmp/lshttpd/lshttpd.pid|' /lib/systemd/system/lshttpd.service
$STD systemctl daemon-reload
$STD systemctl enable --now lshttpd
msg_ok "Started OpenLiteSpeed"

motd_ssh
customize
cleanup_lxc
