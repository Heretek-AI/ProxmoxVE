#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/shellhub-io/shellhub

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

SHELLHUB_VERSION="v0.33.0"
SHELLHUB_DIR="/opt/shellhub"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  gnupg \
  jq \
  lsb-release \
  make \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --proto '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  tee /etc/apt/sources.list.d/docker.list >/dev/null
$STD apt-get update
$STD apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
msg_ok "Installed Docker"

msg_info "Cloning Shellhub ${SHELLHUB_VERSION}"
mkdir -p "$SHELLHUB_DIR"
workdir=$(mktemp -d) || {
  msg_error "Failed to create temporary directory"
  exit 1
}
# shellcheck disable=SC2154  # core catch_errors installs this trap before we replace it
trap 'rm -rf "$workdir"; on_exit' EXIT
git clone --depth 1 --branch "$SHELLHUB_VERSION" https://github.com/shellhub-io/shellhub.git "$workdir/shellhub" || {
  msg_error "Failed to clone Shellhub ${SHELLHUB_VERSION}"
  exit 1
}
cp -a "$workdir/shellhub/." "$SHELLHUB_DIR/" || {
  msg_error "Failed to install Shellhub checkout"
  exit 1
}
rm -rf "$workdir"
trap - EXIT
trap 'on_exit' EXIT
msg_ok "Cloned Shellhub ${SHELLHUB_VERSION}"

msg_info "Generating Shellhub Keys and Secrets"
cd "$SHELLHUB_DIR" || exit 1
umask 077
make keygen || {
  msg_error "Failed to generate Shellhub keys"
  exit 1
}
postgres_password=$(openssl rand -hex 32) || {
  msg_error "Failed to generate Postgres password"
  exit 1
}
if [[ ! "$postgres_password" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Generated Postgres password has an unexpected shape"
  exit 1
fi
umask 022

LOCAL_IP=$(hostname -I | awk '{print $1}')
cat >"$SHELLHUB_DIR/.env.override" <<EOF
# Shellhub overrides — upstream docs say never edit .env; edit this file.
SHELLHUB_DOMAIN=${LOCAL_IP}
SHELLHUB_AUTO_SSL=false
SHELLHUB_POSTGRES_PASSWORD=${postgres_password}
SHELLHUB_ONBOARDING_URL=
EOF
chmod 600 "$SHELLHUB_DIR/.env.override" "$SHELLHUB_DIR/api_private_key" "$SHELLHUB_DIR/api_public_key" "$SHELLHUB_DIR/ssh_private_key" "$SHELLHUB_DIR/ssh_ed25519_key"
msg_ok "Generated Shellhub Keys and Secrets"

msg_info "Creating Shellhub Update Script"
cat <<'UPDATEEOF' >"$SHELLHUB_DIR/shellhub-update"
#!/usr/bin/env bash
# Shellhub updater: resolve the latest upstream release, clone it next
# to the live checkout, preserve local keys/secrets, swap the checkout,
# and restart via the systemd unit. Failures before the swap leave the
# running checkout intact; a failed restart rolls the checkout back.
set -o pipefail

SHELLHUB_DIR="${SHELLHUB_DIR:-/opt/shellhub}"
candidate="$SHELLHUB_DIR.candidate"
previous_backup="$SHELLHUB_DIR.previous"
swapped=0

cleanup() {
  rm -rf "$candidate"
  return 0
}
trap cleanup EXIT

rollback() {
  echo "Rolling back Shellhub checkout" >&2
  systemctl stop shellhub || true
  rm -rf "$SHELLHUB_DIR"
  mv "$previous_backup" "$SHELLHUB_DIR" || exit 1
  swapped=0
  systemctl start shellhub || exit 1
  exit 1
}

if [[ ! -d "$SHELLHUB_DIR" ]]; then
  echo "No Shellhub installation found at $SHELLHUB_DIR" >&2
  exit 1
fi

latest_tag=$(curl -fsSL --proto '=https' --tlsv1.2 -o /dev/null -w '%{url_effective}' https://github.com/shellhub-io/shellhub/releases/latest | sed 's|.*/tag/||') || exit 1
if ! printf '%s' "$latest_tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "Unexpected Shellhub release tag: $latest_tag" >&2
  exit 1
fi

rm -rf "$candidate"
git clone --depth 1 --branch "$latest_tag" https://github.com/shellhub-io/shellhub.git "$candidate" || exit 1

for key in api_private_key api_public_key ssh_private_key ssh_ed25519_key; do
  if [[ ! -f "$SHELLHUB_DIR/$key" ]]; then
    echo "Missing preserved key: $SHELLHUB_DIR/$key" >&2
    exit 1
  fi
  cp "$SHELLHUB_DIR/$key" "$candidate/$key" || exit 1
done
if [[ -f "$SHELLHUB_DIR/.env.override" ]]; then
  cp "$SHELLHUB_DIR/.env.override" "$candidate/.env.override" || exit 1
fi
cp "$0" "$candidate/shellhub-update" || exit 1
chmod 0755 "$candidate/shellhub-update"

systemctl stop shellhub || exit 1
rm -rf "$previous_backup"
mv "$SHELLHUB_DIR" "$previous_backup" || rollback
mv "$candidate" "$SHELLHUB_DIR" || rollback
swapped=1

if ! systemctl start shellhub; then
  rollback
fi

# Wait briefly for the gateway to answer; roll back if it never does.
# Loopback poll only: curl implies http when no scheme is given, so no
# clear-text endpoint is contacted off-host.
attempt=0
until curl -fsS --max-time 5 --connect-timeout 3 127.0.0.1/ >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [[ $attempt -ge 12 ]]; then
    echo "Shellhub did not answer at 127.0.0.1 after update" >&2
    rollback
  fi
  sleep 5
done

rm -rf "$previous_backup"
echo "Shellhub updated to $latest_tag"
UPDATEEOF
chmod 0755 "$SHELLHUB_DIR/shellhub-update"
msg_ok "Created Shellhub Update Script"

msg_info "Creating Systemd Service"
cat <<EOF >/etc/systemd/system/shellhub.service
[Unit]
Description=Shellhub - Centralized SSH Gateway
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=${SHELLHUB_DIR}
ExecStart=/opt/shellhub/bin/docker-compose up
ExecStop=/opt/shellhub/bin/docker-compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
$STD systemctl enable shellhub
msg_ok "Created Systemd Service"

msg_info "Starting Shellhub Service"
systemctl start shellhub || {
  msg_error "Failed to start Shellhub; inspect: journalctl -u shellhub -n 100 --no-pager"
  exit 1
}
attempt=0
until curl -fsS --max-time 5 --connect-timeout 3 127.0.0.1/ >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [[ $attempt -ge 12 ]]; then
    msg_warn "Shellhub did not answer locally yet; check: journalctl -u shellhub -f"
    break
  fi
  sleep 5
done
msg_ok "Started Shellhub Service"

motd_ssh
customize
cleanup_lxc

echo ""
echo "=========================================="
echo " Shellhub Installation Complete!"
echo "=========================================="
echo ""
echo "Access the web interface at: ${LOCAL_IP} (HTTP port 80)"
echo "Create the first account in the browser to finish setup."
echo "Then install the agent on your devices (see https://docs.shellhub.io/get-started/install)."
echo ""
echo "For HTTPS, set SHELLHUB_DOMAIN and SHELLHUB_AUTO_SSL=true in ${SHELLHUB_DIR}/.env.override"
echo "and restart with: systemctl restart shellhub"
echo "=========================================="
