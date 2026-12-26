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
# The archive wraps everything in a top-level openlitespeed/ directory, so
# strip it into a private mktemp directory. The tarball's install.sh takes
# no positional arguments (it blanks its password variable, generates one
# when no htpasswd exists, and writes it to /usr/local/lsws/adminpasswd).
tmpdir="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://github.com/litespeedtech/openlitespeed/releases/download/v${OLS_RELEASE}/openlitespeed-${OLS_RELEASE}-${OLS_ARCH}-linux.tgz" -o "${tmpdir}/openlitespeed.tgz"
tar -xzf "${tmpdir}/openlitespeed.tgz" -C "${tmpdir}" --strip-components=1
$STD bash "${tmpdir}/install.sh"
rm -rf "${tmpdir}"
echo "${OLS_RELEASE}" >/usr/local/lsws/VERSION_INSTALLED
# check_for_gh_release reads $HOME/.openlitespeed on updates.
printf '%s\n' "${OLS_RELEASE}" >"${HOME:-/root}/.openlitespeed"
msg_ok "Installed OpenLiteSpeed"

# The password OpenLiteSpeed actually accepts is the one install.sh
# generated into adminpasswd ("WebAdmin user/password is admin/<pw>").
OLS_ADMIN_PASSWORD="$(sed -n 's|^WebAdmin user/password is admin/||p' /usr/local/lsws/adminpasswd | head -n 1)"
if [[ -z "${OLS_ADMIN_PASSWORD}" ]]; then
  msg_error "Could not read the generated admin password from /usr/local/lsws/adminpasswd"
  exit 1
fi
LOCAL_IP="$(hostname -I | awk '{print $1}')"
URL_HOST="${LOCAL_IP}"
if [[ "${LOCAL_IP}" == *:* ]]; then
  URL_HOST="[${LOCAL_IP}]"
fi

cat <<EOF >/root/openlitespeed.credentials
OpenLiteSpeed Administration Interface
URL: ${URL_HOST}:7080
Username: admin
Password: ${OLS_ADMIN_PASSWORD}
EOF
chmod 600 /root/openlitespeed.credentials

msg_info "Enabling OpenLiteSpeed Service"
# The upstream installer does not always create a systemd unit (on the
# Debian template used for verification it leaves no lshttpd.service
# behind), so editing a hard-coded unit path fails. Keep a usable
# upstream unit when one exists, and otherwise create the unit in
# /etc/systemd/system, which takes precedence over /lib/systemd/system.
OLS_SERVICE_FILE="/etc/systemd/system/lshttpd.service"
if [[ -s /lib/systemd/system/lshttpd.service && ! -s "${OLS_SERVICE_FILE}" ]]; then
  install -m 0644 /lib/systemd/system/lshttpd.service "${OLS_SERVICE_FILE}"
fi
if [[ ! -s "${OLS_SERVICE_FILE}" ]]; then
  cat >"${OLS_SERVICE_FILE}" <<'EOF'
[Unit]
Description=OpenLiteSpeed HTTP Server
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=/tmp/lshttpd/lshttpd.pid
ExecStart=/usr/local/lsws/bin/lswsctrl start
ExecReload=/usr/local/lsws/bin/lswsctrl restart
ExecStop=/usr/local/lsws/bin/lswsctrl stop
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "${OLS_SERVICE_FILE}"
fi
sed -i 's|^ExecStart=.*|ExecStart=/usr/local/lsws/bin/lswsctrl start|' "${OLS_SERVICE_FILE}"
sed -i 's|^ExecReload=.*|ExecReload=/usr/local/lsws/bin/lswsctrl restart|' "${OLS_SERVICE_FILE}"
sed -i 's|^ExecStop=.*|ExecStop=/usr/local/lsws/bin/lswsctrl stop|' "${OLS_SERVICE_FILE}"
sed -i 's|^PIDFile=.*|PIDFile=/tmp/lshttpd/lshttpd.pid|' "${OLS_SERVICE_FILE}"
$STD systemctl daemon-reload
$STD systemctl enable --now lshttpd
msg_ok "Started OpenLiteSpeed"

motd_ssh
customize
cleanup_lxc
