#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/teamhanko/hanko

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

PG_VERSION="17" setup_postgresql
PG_DB_NAME="hanko" PG_DB_USER="hanko" setup_postgresql_db

fetch_and_deploy_gh_release "hanko" "teamhanko/hanko" "prebuild" "latest" "/opt/hanko" "hanko_*_Linux_$(arch_resolve "x86_64" "arm64").tar.gz" "backend/"

msg_info "Creating Config Directory"
mkdir -p /opt/hanko/config
msg_ok "Created Config Directory"

msg_info "Generating Secrets"
HANKO_SECRET_KEY="$(openssl rand -hex 32)"
msg_ok "Generated Secrets"

msg_info "Configuring Hanko"
# Create the config with mode 0600 before writing the database password and
# HANKO_SECRET_KEY into it: writing first and chmod-ing afterwards would
# leave the secrets world-readable under a permissive umask during install.
install -m 600 /dev/null /opt/hanko/config/config.yaml
cat <<EOF >/opt/hanko/config/config.yaml
database:
  user: "${PG_DB_USER}"
  password: "${PG_DB_PASS}"
  host: localhost
  port: "5432"
  database: "${PG_DB_NAME}"
  dialect: postgres
secrets:
  keys:
    - "${HANKO_SECRET_KEY}"
service:
  name: Hanko Authentication Service
cors:
  allow_origins:
    - "http://127.0.0.1:8000"
server:
  public:
    address: ":8000"
  admin:
    address: "127.0.0.1:8001"
webauthn:
  relying_party:
    id: "127.0.0.1"
    display_name: "Hanko Authentication Service"
    origins:
      - "http://127.0.0.1:8000"
session:
  cookie:
    secure: false
EOF
chmod 600 /opt/hanko/config/config.yaml
msg_ok "Configured Hanko"

msg_info "Applying Database Migrations"
/opt/hanko/hanko migrate up --config /opt/hanko/config/config.yaml
msg_ok "Applied Database Migrations"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/hanko.service
[Unit]
Description=Hanko Authentication Service
After=network-online.target postgresql.service
Wants=network-online.target
Requires=postgresql.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/hanko
ExecStart=/opt/hanko/hanko serve all --config /opt/hanko/config/config.yaml
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now hanko
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
