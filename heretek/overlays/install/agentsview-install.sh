#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://agentsview.io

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
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Determining the latest AgentsView release"
AGENTS_RELEASE=$(curl -fsSL --proto '=https' --tlsv1.2 https://api.github.com/repos/kenn-io/agentsview/releases/latest | jq -r .tag_name)
if [[ -z "$AGENTS_RELEASE" || "$AGENTS_RELEASE" == "null" ]]; then
  msg_error "Could not determine the latest AgentsView release"
  exit 1
fi
AGENTS_ARCH="$(arch_resolve "amd64" "arm64")"
AGENTS_ARCHIVE="agentsview_${AGENTS_RELEASE#v}_linux_${AGENTS_ARCH}.tar.gz"
msg_ok "Latest release is ${AGENTS_RELEASE}"

msg_info "Installing AgentsView ${AGENTS_RELEASE}"
AGENTS_TARBALL=$(mktemp)
AGENTS_SUMS=$(mktemp)
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "https://github.com/kenn-io/agentsview/releases/download/${AGENTS_RELEASE}/${AGENTS_ARCHIVE}" -o "$AGENTS_TARBALL"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "https://github.com/kenn-io/agentsview/releases/download/${AGENTS_RELEASE}/SHA256SUMS" -o "$AGENTS_SUMS"
EXPECTED_SHA256=$(grep "  ${AGENTS_ARCHIVE}$" "$AGENTS_SUMS" | cut -d' ' -f1)
if [[ -z "$EXPECTED_SHA256" ]]; then
  rm -f "$AGENTS_TARBALL" "$AGENTS_SUMS"
  msg_error "No SHA-256 entry for ${AGENTS_ARCHIVE} in the release SHA256SUMS"
  exit 1
fi
echo "${EXPECTED_SHA256}  ${AGENTS_TARBALL}" | sha256sum -c --quiet - || {
  rm -f "$AGENTS_TARBALL" "$AGENTS_SUMS"
  msg_error "The AgentsView tarball does not match its SHA-256"
  exit 1
}
mkdir -p /opt/agentsview/data
tar -xzf "$AGENTS_TARBALL" -C /opt/agentsview
rm -f "$AGENTS_TARBALL" "$AGENTS_SUMS"
chmod +x /opt/agentsview/agentsview
echo "$AGENTS_RELEASE" >/opt/agentsview/.version
msg_ok "Installed AgentsView"

# The service user needs a home of its own: AgentsView reads coding-agent
# session dirs relative to $HOME (e.g. ~/.claude/projects, ~/.codex/sessions,
# ~/.local/share/opencode). Mount or copy the host's agent dirs under
# /opt/agentsview/home and they are picked up; see the frontend notes.
msg_info "Creating the agentsview service user"
if ! id -u agentsview >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir /opt/agentsview/home \
    --shell /usr/sbin/nologin agentsview
fi
mkdir -p /opt/agentsview/home
chown -R agentsview:agentsview /opt/agentsview
msg_ok "Created Service User"

msg_info "Configuring AgentsView"
cat <<'EOF2' >/opt/agentsview/data/config.toml
host = "127.0.0.1"
require_auth = true
EOF2
chown agentsview:agentsview /opt/agentsview/data/config.toml
chmod 600 /opt/agentsview/data/config.toml
msg_ok "Configured AgentsView"

msg_info "Creating Service"
cat <<'EOF2' >/etc/systemd/system/agentsview.service
[Unit]
Description=AgentsView session analytics server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=agentsview
Environment=HOME=/opt/agentsview/home
Environment=AGENTSVIEW_DATA_DIR=/opt/agentsview/data
ExecStart=/opt/agentsview/agentsview serve --no-browser --host 127.0.0.1 --port 8080 --require-auth
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=/opt/agentsview

[Install]
WantedBy=multi-user.target
EOF2
$STD systemctl daemon-reload
$STD systemctl enable -q agentsview
$STD systemctl start agentsview
# require_auth makes /api/ping answer 401 until the token is sent, so accept
# any HTTP response here; only a refused/unanswered connection keeps waiting.
attempts=0
until curl -s -o /dev/null http://127.0.0.1:8080/api/ping; do
  attempts=$((attempts + 1))
  if [[ "$attempts" -ge 30 ]]; then
    msg_error "AgentsView did not become ready; see: journalctl -u agentsview -n 50"
    exit 1
  fi
  sleep 2
done
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
