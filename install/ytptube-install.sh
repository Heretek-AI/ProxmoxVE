#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/arabcoders/ytptube

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream releases. The SHA256 values are the digests published on
# the GitHub release assets; the download is refused on any mismatch.
YTPTUBE_RELEASE="v2.8.5"
YTPTUBE_SHA256_X86_64="f02d52f9bcd8d85531ddff500e401bc77c6c6f1dc330eb2787507a3ffd090ed6"
YTPTUBE_SHA256_AARCH64="e18b61ad90569cd1e7f395f21ec25b1dd9176bf6872dd33051b640461d02c579"
DENO_RELEASE="v2.9.9"
DENO_SHA256_X86_64="96d071a7efe3104f3aab665ea4cfd7be8268a9b0e1ecdb4648b0108da91dd909"
DENO_SHA256_AARCH64="038787cef2029b4c8260abfea17bbfd7b7af2d62e023d4d629d0006848c36df1"

case "$(uname -m)" in
x86_64)
  YTPTUBE_ARCH="amd64"
  YTPTUBE_SHA256="$YTPTUBE_SHA256_X86_64"
  DENO_ARCH="x86_64"
  DENO_SHA256="$DENO_SHA256_X86_64"
  ;;
aarch64)
  YTPTUBE_ARCH="arm64"
  YTPTUBE_SHA256="$YTPTUBE_SHA256_AARCH64"
  DENO_ARCH="aarch64"
  DENO_SHA256="$DENO_SHA256_AARCH64"
  ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  ffmpeg \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing Deno ${DENO_RELEASE}"
DENO_TMP="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 300 \
  "https://github.com/denoland/deno/releases/download/${DENO_RELEASE}/deno-${DENO_ARCH}-unknown-linux-gnu.zip" \
  -o "$DENO_TMP/deno.zip"
printf '%s  %s\n' "$DENO_SHA256" "$DENO_TMP/deno.zip" | sha256sum -c --quiet - || {
  msg_error "Deno checksum mismatch; refusing to install"
  rm -rf "$DENO_TMP"
  exit 1
}
$STD unzip -q -o "$DENO_TMP/deno.zip" -d "$DENO_TMP"
$STD install -m 0755 "$DENO_TMP/deno" /usr/local/bin/deno
rm -rf "$DENO_TMP"
msg_ok "Installed Deno ${DENO_RELEASE}"

msg_info "Installing YTPTube ${YTPTUBE_RELEASE}"
YTPTUBE_ASSET="ytptube-Linux-${YTPTUBE_ARCH}-${YTPTUBE_RELEASE}.zip"
YTPTUBE_TMP="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 \
  "https://github.com/arabcoders/ytptube/releases/download/${YTPTUBE_RELEASE}/${YTPTUBE_ASSET}" \
  -o "$YTPTUBE_TMP/${YTPTUBE_ASSET}"
printf '%s  %s\n' "$YTPTUBE_SHA256" "$YTPTUBE_TMP/${YTPTUBE_ASSET}" | sha256sum -c --quiet - || {
  msg_error "YTPTube checksum mismatch; refusing to install"
  rm -rf "$YTPTUBE_TMP"
  exit 1
}
$STD unzip -q -o "$YTPTUBE_TMP/${YTPTUBE_ASSET}" -d "$YTPTUBE_TMP/extract"
YTPTUBE_STAGED="$YTPTUBE_TMP/extract/dist/YTPTube-${YTPTUBE_RELEASE}"
[[ -x "$YTPTUBE_STAGED/YTPTube" ]] || {
  msg_error "YTPTube binary not found in the release archive"
  rm -rf "$YTPTUBE_TMP"
  exit 1
}
msg_ok "Installed YTPTube ${YTPTUBE_RELEASE}"

msg_info "Creating YTPTube User and Directories"
if ! id -u ytptube >/dev/null 2>&1; then
  $STD useradd --system --home-dir /opt/ytptube/cache --shell /usr/sbin/nologin ytptube
fi
mkdir -p \
  /opt/ytptube/app \
  /opt/ytptube/cache \
  /opt/ytptube/config \
  /opt/ytptube/downloads/files \
  /opt/ytptube/downloads/tmp
rm -rf /opt/ytptube/app
mkdir -p /opt/ytptube/app
cp -a "$YTPTUBE_STAGED/." /opt/ytptube/app/
rm -rf "$YTPTUBE_TMP"
chown -R root:root /opt/ytptube/app
chmod 0755 /opt/ytptube/app/YTPTube
chown -R ytptube:ytptube /opt/ytptube/config /opt/ytptube/downloads /opt/ytptube/cache
# /opt/ytptube itself stays root-owned: the service user must not be able
# to replace root-managed files in it (e.g. .installed-version) with
# symlinks that the root updater would then follow. It owns only the
# storage/cache directories it actually writes to.
chown root:root /opt/ytptube
chmod 0755 /opt/ytptube
rm -f /opt/ytptube/.installed-version
printf '%s\n' "$YTPTUBE_RELEASE" >/opt/ytptube/.installed-version
chown root:root /opt/ytptube/.installed-version
chmod 0644 /opt/ytptube/.installed-version
msg_ok "Created YTPTube User and Directories"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/ytptube.service
[Unit]
Description=YTPTube - yt-dlp web interface
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ytptube
Group=ytptube
WorkingDirectory=/opt/ytptube/app
Environment=HOME=/opt/ytptube/cache
Environment=YTP_HOST=0.0.0.0
Environment=YTP_PORT=8082
Environment=YTP_NO_BROWSER=true
Environment=YTP_DISABLE_AUTH=false
Environment=YTP_CONFIG_PATH=/opt/ytptube/config
Environment=YTP_DOWNLOAD_PATH=/opt/ytptube/downloads/files
Environment=YTP_TEMP_PATH=/opt/ytptube/downloads/tmp
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/bin
ExecStart=/opt/ytptube/app/YTPTube --no-browser
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/opt/ytptube/config /opt/ytptube/downloads /opt/ytptube/cache

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now ytptube
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
