#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Sharkord/sharkord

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
  jq \
  libstdc++6
msg_ok "Installed Dependencies"

msg_info "Creating Sharkord User"
if ! id -u sharkord >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/sharkord \
    --no-create-home --shell /usr/sbin/nologin sharkord
fi
mkdir -p /opt/sharkord /var/lib/sharkord
chown -R sharkord:sharkord /var/lib/sharkord
chmod 750 /var/lib/sharkord
msg_ok "Created Sharkord User"

# sharkord-update downloads a release binary, verifies its sha256 against
# the release.json published with the same release, and swaps it into
# /opt/sharkord/sharkord atomically. The install below and the CT update
# function both run it, so install and update take the same checked path.
cat <<'EOF' >/usr/local/bin/sharkord-update
#!/usr/bin/env bash
# Usage: sharkord-update <tag>  (the leading v is optional)
set -euo pipefail

TAG="${1:?usage: sharkord-update <tag>}"
case "$TAG" in
  v*) ;;
  *) TAG="v${TAG}" ;;
esac

case "$(uname -m)" in
  x86_64 | amd64) ASSET="sharkord-linux-x64" ;;
  aarch64 | arm64) ASSET="sharkord-linux-arm64" ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

BASE_URL="https://github.com/Sharkord/sharkord/releases/download/${TAG}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 \
  --max-time 300 -o "${TMP_DIR}/release.json" "${BASE_URL}/release.json"

EXPECTED="$(jq -r --arg name "${ASSET}" \
  '.artifacts[] | select(.name == $name) | .checksum' "${TMP_DIR}/release.json")"
if [[ ! "${EXPECTED}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "No sha256 checksum for ${ASSET} in ${BASE_URL}/release.json" >&2
  exit 1
fi

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 \
  --max-time 900 -o "${TMP_DIR}/${ASSET}" "${BASE_URL}/${ASSET}"

echo "${EXPECTED}  ${TMP_DIR}/${ASSET}" | sha256sum -c - >/dev/null

install -d -m 0755 /opt/sharkord
install -m 0755 "${TMP_DIR}/${ASSET}" /opt/sharkord/sharkord.new
mv -f /opt/sharkord/sharkord.new /opt/sharkord/sharkord
printf '%s\n' "${TAG}" >"${HOME:-/root}/.sharkord"
echo "Installed Sharkord ${TAG}"
EOF
chmod +x /usr/local/bin/sharkord-update

msg_info "Installing Sharkord"
RELEASE="$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 \
  --max-time 60 https://api.github.com/repos/Sharkord/sharkord/releases/latest |
  jq -r '.tag_name')"
if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
  msg_error "Could not read the latest Sharkord release"
  exit 1
fi
$STD /usr/local/bin/sharkord-update "${RELEASE}"
msg_ok "Installed Sharkord ${RELEASE}"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/sharkord.service
[Unit]
Description=Sharkord community chat server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=sharkord
Group=sharkord
Environment=SHARKORD_DATA_PATH=/var/lib/sharkord
WorkingDirectory=/var/lib/sharkord
ExecStart=/opt/sharkord/sharkord
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/sharkord
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now sharkord
msg_ok "Created Service"

# The first start prints a one-time owner access token to the journal and
# never shows it again. Save it for the operator; the journal keeps a copy.
msg_info "Reading first-launch owner token"
OWNER_TOKEN=""
for _ in {1..60}; do
  OWNER_TOKEN="$(journalctl -u sharkord --no-pager 2>/dev/null |
    grep -m1 -oE '[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}' || true)"
  [[ -n "${OWNER_TOKEN}" ]] && break
  sleep 1
done
if [[ -n "${OWNER_TOKEN}" ]]; then
  # --- sharkord-creds-start ---
  # Create the file with mode 600 first (the shell would otherwise open the
  # redirection below before any umask inside a subshell takes effect, and
  # an inherited umask of 022 would leave the token file at mode 644).
  install -m 0600 /dev/null /root/sharkord.creds
  cat <<EOF >/root/sharkord.creds
Sharkord owner access token (first launch only, printed once by the server):
${OWNER_TOKEN}

Anyone holding this token can take over the server and impersonate any
account. Store it somewhere safe, use it in the web UI to claim the owner
role, then delete this file. It is also in the journal:
journalctl -u sharkord
EOF
  # --- sharkord-creds-end ---
  msg_ok "Saved owner token to /root/sharkord.creds"
else
  msg_warn "Could not read the owner token from the journal. Get it with: journalctl -u sharkord"
fi

motd_ssh
customize
cleanup_lxc
