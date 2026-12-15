#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ytti/oxidized | Web: https://github.com/ytti/oxidized-web

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
# Upstream Debian build dependencies for the oxidized and
# oxidized-web gems (README "Debian and Ubuntu"), plus git for the
# git output backend's repository handling and ca-certificates for
# the HTTPS fetches below. The config directory stays in the
# oxidized user's home (~/.config/oxidized) per upstream guidance.
$STD apt-get install -y \
  ruby \
  ruby-dev \
  libsqlite3-dev \
  libssl-dev \
  pkg-config \
  cmake \
  libssh2-1-dev \
  libicu-dev \
  zlib1g-dev \
  g++ \
  libyaml-dev \
  libzstd-dev \
  libgpg-error-dev \
  git \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Creating Oxidized User"
id oxidized >/dev/null 2>&1 || useradd -m -s /bin/bash oxidized
msg_ok "Created Oxidized User"

msg_info "Installing Oxidized"
# Pin the live-verified latest rubygems versions (oxidized 0.38.1,
# oxidized-web 0.19.0 at install time). update_script() moves the
# container to the latest released gems. The gems are fetched over
# HTTPS with protocol pinning instead of a bare `gem install` so a
# redirect cannot downgrade the transfer to plaintext.
OXIDIZED_VERSION="0.38.1"
OXIDIZED_WEB_VERSION="0.19.0"
OXIDIZED_TMP="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OXIDIZED_TMP}/oxidized-${OXIDIZED_VERSION}.gem" "https://rubygems.org/gems/oxidized-${OXIDIZED_VERSION}.gem"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OXIDIZED_TMP}/oxidized-web-${OXIDIZED_WEB_VERSION}.gem" "https://rubygems.org/gems/oxidized-web-${OXIDIZED_WEB_VERSION}.gem"
[[ -s "${OXIDIZED_TMP}/oxidized-${OXIDIZED_VERSION}.gem" && -s "${OXIDIZED_TMP}/oxidized-web-${OXIDIZED_WEB_VERSION}.gem" ]] || {
  rm -rf "${OXIDIZED_TMP}"
  msg_error "Downloaded Oxidized artifacts are missing or empty; aborting install"
  exit 1
}
$STD gem install --local "${OXIDIZED_TMP}/oxidized-${OXIDIZED_VERSION}.gem" "${OXIDIZED_TMP}/oxidized-web-${OXIDIZED_WEB_VERSION}.gem"
rm -rf "${OXIDIZED_TMP}"
# Upstream's unit expects the binary in /usr/local/bin (a path
# systemd's PATH search picks up); gem's bindir is usually that,
# but link it explicitly so the unit below never misses it.
[[ -x /usr/local/bin/oxidized ]] || ln -sf "$(command -v oxidized)" /usr/local/bin/oxidized
msg_ok "Installed Oxidized"

msg_info "Creating Oxidized Configuration"
install -d -m 0755 /etc/oxidized
install -d -m 0700 /home/oxidized/.config/oxidized
# Seed a working CSV/git configuration so the daemon starts instead
# of exiting with "no source csv config" on first run. Delimiter is
# a string ":" (Oxidized also accepts the !ruby/regexp form; the
# plain string avoids YAML !!ruby/object tags in a shipped file).
# The git repo path is created by Oxidized itself on first backup.
cat >/home/oxidized/.config/oxidized/config <<'EOF'
---
username: oxidized
password: password
interval: 3600
threads: 30
timeout: 20
timelimit: 300
retries: 3
prompt: !ruby/regexp /^([\w.@-]+[#>]\s?)$/
extensions:
  oxidized-web:
    load: true
    listen: 0.0.0.0
    port: 8888
    hide_node_vars:
      - enable
      - password
pid: /home/oxidized/.config/oxidized/oxidized.pid
output:
  default: git
  git:
    user: Oxidized
    email: oxidized@example.com
    repo: "/home/oxidized/.config/oxidized/oxidized.git"
source:
  default: csv
  csv:
    file: "/home/oxidized/.config/oxidized/router.db"
    delimiter: ":"
    map:
      name: 0
      model: 1
      username: 2
      password: 3
    vars_map:
      enable: 4
EOF
touch /home/oxidized/.config/oxidized/router.db
chown oxidized:oxidized /home/oxidized/.config
chown -R oxidized:oxidized /home/oxidized/.config/oxidized
chmod 0600 /home/oxidized/.config/oxidized/config
chmod 0644 /home/oxidized/.config/oxidized/router.db
# The shipped config still carries the upstream placeholder device
# credential (username/password). It must not stay world-readable:
# tighten before any operator adds real device passwords, and say so
# in the frontend notes.
msg_ok "Created Oxidized Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/oxidized.service
[Unit]
Description=Oxidized - Network Device Configuration Backup Tool
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=oxidized
Group=oxidized
WorkingDirectory=/home/oxidized
Environment="OXIDIZED_HOME=/home/oxidized/.config/oxidized"
ExecStart=/usr/local/bin/oxidized
Restart=on-failure
RestartSec=30
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Service"

msg_info "Starting Service"
$STD systemctl enable -q --now oxidized
# Type=simple reports active before initialization finishes, so
# verify the web/API endpoint actually answers (bounded deadline,
# per-request timeout) instead of trusting is-active alone.
OXIDIZED_READY=0
for _ in $(seq 1 15); do
  if curl -fsS --max-time 2 --connect-timeout 2 http://127.0.0.1:8888/ >/dev/null 2>&1; then
    OXIDIZED_READY=1
    break
  fi
  sleep 2
done
if [[ "$OXIDIZED_READY" != "1" ]]; then
  msg_error "Oxidized did not become ready on port 8888 within 30 seconds; check: journalctl -u oxidized"
  exit 1
fi
msg_ok "Started Oxidized"

motd_ssh
customize
cleanup_lxc
