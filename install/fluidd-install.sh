#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://fluidd.xyz/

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
  nginx
msg_ok "Installed Dependencies"

msg_info "Installing Fluidd"
CLEAN_INSTALL=1 fetch_and_deploy_gh_release "fluidd" "fluidd-core/fluidd" "prebuild" "latest" "/opt/fluidd" "fluidd.zip"
msg_ok "Installed Fluidd"

msg_info "Configuring Fluidd"
# Adapted from the nginx server block Fluidd ships in its Docker image
# (server/nginx/default.conf.template @ v1.38.2): SPA fallback, no-store on
# index.html so a new release is picked up, and a /healthz probe endpoint.
# The Fluidd web UI talks to Moonraker directly from the browser, so no
# proxy to a local Moonraker is configured here.
cat <<'EOF' >/etc/nginx/sites-available/fluidd
server {
  listen 8080 default_server;
  listen [::]:8080 default_server;

  server_name _;

  gzip on;
  gzip_vary on;
  gzip_proxied any;
  gzip_proxied expired no-cache no-store private auth;
  gzip_comp_level 4;
  gzip_buffers 16 8k;
  gzip_http_version 1.1;
  gzip_types text/plain text/css text/xml text/javascript application/x-javascript application/json application/xml;

  root /opt/fluidd;

  index index.html;

  client_max_body_size 0;

  proxy_request_buffering off;

  location / {
    try_files $uri $uri/ /index.html;
  }

  location = /index.html {
    add_header Cache-Control "no-store, no-cache, must-revalidate";
  }

  location = /healthz {
    access_log off;
    default_type text/plain;
    return 200 "ok\n";
  }
}
EOF
ln -sf /etc/nginx/sites-available/fluidd /etc/nginx/sites-enabled/fluidd
rm -f /etc/nginx/sites-enabled/default
$STD nginx -t
msg_ok "Configured Fluidd"

msg_info "Enabling Nginx Service"
$STD systemctl enable nginx
# enable --now does not reload an already-running nginx (the package may
# have started it before the Fluidd site was written), so restart explicitly.
$STD systemctl restart nginx
msg_ok "Started Nginx"

motd_ssh
customize
cleanup_lxc
