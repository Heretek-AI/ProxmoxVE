#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/spotDL/spotify-downloader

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
  ffmpeg \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating spotDL User"
id spotdl &>/dev/null || useradd -r -M -d /opt/spotdl -s /usr/sbin/nologin spotdl
# Root owns the install tree. The spotdl service account must never be
# able to replace the binary or VERSION that the root-run updater
# executes/trusts, so only the data subdirectories are service-writable.
mkdir -p /opt/spotdl
chown root:root /opt/spotdl
chmod 0755 /opt/spotdl
mkdir -p \
  /opt/spotdl/downloads \
  /opt/spotdl/.config/spotdl \
  /opt/spotdl/tls \
  /opt/spotdl/.cache \
  /opt/spotdl/.deno
chown spotdl:spotdl \
  /opt/spotdl/downloads \
  /opt/spotdl/.config/spotdl \
  /opt/spotdl/.cache \
  /opt/spotdl/.deno
msg_ok "Created spotDL User"

# Pinned upstream release binary (spotDL publishes a self-contained Linux
# build). The SHA-256 is the digest of the spotdl-4.6.0-linux release asset;
# updates resolve the newest release in ct/spotdl.sh and verify its digest
# before replacing the binary.
SPOTDL_VERSION="4.6.0"
SPOTDL_SHA256="99eb14032e252af30f1c6bdc7461057c324754978afe30c6583ed6b3ec3257bf"
SPOTDL_URL="https://github.com/spotDL/spotify-downloader/releases/download/v${SPOTDL_VERSION}/spotdl-${SPOTDL_VERSION}-linux"

msg_info "Installing spotDL ${SPOTDL_VERSION}"
SPOTDL_TMP=$(mktemp)
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "$SPOTDL_URL" -o "$SPOTDL_TMP"
echo "${SPOTDL_SHA256}  ${SPOTDL_TMP}" | sha256sum -c --quiet - || {
  msg_error "The spotDL binary does not match its SHA-256"
  exit 1
}
install -m 0755 "$SPOTDL_TMP" /opt/spotdl/spotdl
rm -f "$SPOTDL_TMP"
echo "$SPOTDL_VERSION" >/opt/spotdl/VERSION
chown root:root /opt/spotdl/VERSION
ln -sf /opt/spotdl/spotdl /usr/local/bin/spotdl
/opt/spotdl/spotdl --version
msg_ok "Installed spotDL ${SPOTDL_VERSION}"

# Deno is strongly recommended by spotDL (some YouTube downloads need it);
# let spotDL fetch its own build for the service user. Optional: spotDL
# still works without it, so a failed fetch only warns.
msg_info "Downloading Deno for spotDL"
# Upstream prompts via input() when Deno is already installed ("download it
# anyway? (y/N)"); answer no so the install never blocks on stdin. A missing
# Deno is downloaded without prompting.
printf 'n\n' | runuser -u spotdl -- env HOME=/opt/spotdl /opt/spotdl/spotdl --download-deno ||
  msg_warn "Deno download failed; spotDL will run without it. Retry with: runuser -u spotdl -- spotdl --download-deno"
msg_ok "Checked Deno"

msg_info "Generating Default Config"
# Upstream 4.6.0 has no non-interactive --generate-config: its entry point
# first auto-creates the default config on any run, then --generate-config
# prompts "Config file already exists. Overwrite? (y/N)" via input(), which
# blocks (or consumes the installer's stdin). Verified live against the
# pinned 4.6.0 binary: a fresh HOME prompts, </dev/null raises EOFError,
# and --version alone creates ~/.config/spotdl/config.json with the same
# defaults. Pre-seed via --version as the spotdl user instead, stdin closed.
runuser -u spotdl -- env HOME=/opt/spotdl /opt/spotdl/spotdl --version </dev/null >/dev/null ||
  msg_warn "Default config pre-seed failed; spotDL will run with built-in defaults."
if [[ -f /opt/spotdl/.config/spotdl/config.json ]]; then
  msg_ok "Generated Default Config"
else
  msg_warn "Default config was not created; spotDL will run with built-in defaults."
fi

# The web UI has no authentication, so it serves HTTPS with a self-signed
# certificate for this container's IP. Browsers will warn on first visit;
# the certificate and key live in /opt/spotdl/tls (key restricted to the
# spotdl user) and survive binary updates.
msg_info "Generating TLS Certificate"
mkdir -p /opt/spotdl/tls
CONTAINER_IP=$(hostname -I | awk '{print $1}')
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout /opt/spotdl/tls/key.pem -out /opt/spotdl/tls/cert.pem \
  -days 3650 -subj "/CN=spotdl" \
  -addext "subjectAltName=IP:${CONTAINER_IP},DNS:localhost" </dev/null
# Only the key is service-owned (0600 below); the tls directory and
# certificate stay root-owned/readable so the service cannot swap them.
chown spotdl:spotdl /opt/spotdl/tls/key.pem
chmod 0600 /opt/spotdl/tls/key.pem
msg_ok "Generated TLS Certificate"

msg_info "Creating Service"
cat <<'EOF2' >/etc/systemd/system/spotdl.service
[Unit]
Description=spotDL web interface
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=spotdl
Group=spotdl
Environment=HOME=/opt/spotdl
WorkingDirectory=/opt/spotdl/downloads
ExecStart=/opt/spotdl/spotdl web --host 0.0.0.0 --port 8800 --keep-alive --web-use-output-dir --enable-tls --cert-file /opt/spotdl/tls/cert.pem --key-file /opt/spotdl/tls/key.pem --output "/opt/spotdl/downloads/{artists} - {title}.{output-ext}"
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/opt/spotdl/downloads /opt/spotdl/.config/spotdl /opt/spotdl/.cache /opt/spotdl/.deno

[Install]
WantedBy=multi-user.target
EOF2
$STD systemctl enable --now spotdl
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
