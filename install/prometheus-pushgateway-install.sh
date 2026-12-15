#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://prometheus.io/ | Github: https://github.com/prometheus/pushgateway

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

msg_info "Creating Prometheus User"
id prometheus >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin prometheus
msg_ok "Created Prometheus User"

# Pinned to the live-verified v1.11.4 release assets (linux-amd64/arm64);
# update_script() moves the container to the latest upstream release.
fetch_and_deploy_gh_release "prometheus-pushgateway" "prometheus/pushgateway" "prebuild" "v1.11.4" "/opt/prometheus_pushgateway" "pushgateway-*linux-$(arch_resolve).tar.gz"

msg_info "Creating Data Directory"
mkdir -p /var/lib/prometheus-pushgateway
chown prometheus:prometheus /var/lib/prometheus-pushgateway
chmod 0750 /var/lib/prometheus-pushgateway
msg_ok "Created Data Directory"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/prometheus-pushgateway.service
[Unit]
Description=Prometheus Pushgateway
Wants=network-online.target
After=network-online.target

[Service]
User=prometheus
Group=prometheus
Type=simple
NoNewPrivileges=true
PrivateTmp=true
ExecStart=/opt/prometheus_pushgateway/pushgateway \
    --web.listen-address=0.0.0.0:9091 \
    --persistence.file=/var/lib/prometheus-pushgateway/pushgateway.data
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now prometheus-pushgateway
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
