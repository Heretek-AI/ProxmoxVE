#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://questdb.com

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
  curl
msg_ok "Installed Dependencies"

if [[ "$(uname -m)" != "x86_64" ]]; then
  msg_error "QuestDB binary releases are only published for x86_64 (questdb-<version>-rt-linux-x86-64.tar.gz); this host is $(uname -m)."
  exit 1
fi

msg_info "Installing QuestDB"
fetch_and_deploy_gh_release "questdb" "questdb/questdb" "prebuild" "latest" "/opt/questdb" "questdb-*-rt-linux-x86-64.tar.gz"
chmod +x /opt/questdb/bin/questdb.sh /opt/questdb/bin/java /opt/questdb/bin/keytool /opt/questdb/bin/print-hello.sh
msg_ok "Installed QuestDB"

msg_info "Creating Data Directory"
mkdir -p /var/lib/questdb/conf
msg_ok "Created Data Directory"

# QuestDB's built-in PostgreSQL wire defaults (pg.user=admin, pg.password=quest
# on 0.0.0.0:8812) are published upstream, so a fresh install must never start
# with them reachable. Generate a unique per-install password and pin it in
# server.conf before the first start; the file is mode 600, so the password is
# only readable by root/the service account. Appended keys override the
# commented upstream defaults earlier in the same file.
msg_info "Configuring PostgreSQL Wire Authentication"
QUESTDB_PG_PASSWORD="$(openssl rand -hex 24)"
if [[ -z "${QUESTDB_PG_PASSWORD}" ]]; then
  msg_error "Failed to generate a PostgreSQL wire password; refusing to start QuestDB with the published upstream default."
  exit 1
fi
{
  printf '\n# PostgreSQL wire authentication (generated at install; change and restart questdb to rotate)\n'
  printf 'pg.user=admin\n'
  printf 'pg.password=%s\n' "${QUESTDB_PG_PASSWORD}"
} >>/var/lib/questdb/conf/server.conf
chmod 600 /var/lib/questdb/conf/server.conf
msg_ok "Configured PostgreSQL Wire Authentication"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/questdb.service
[Unit]
Description=QuestDB time-series database
After=network.target
Wants=network.target

[Service]
Type=simple
WorkingDirectory=/opt/questdb
ExecStart=/opt/questdb/bin/questdb.sh start -n -d /var/lib/questdb
ExecStop=/opt/questdb/bin/questdb.sh stop -d /var/lib/questdb
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now questdb
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
