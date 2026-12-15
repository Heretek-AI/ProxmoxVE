#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rishikanthc/Scriberr

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  ffmpeg \
  git \
  unzip
msg_ok "Installed Dependencies"

case "$(uname -m)" in
x86_64)
  SCRIBERR_ARCH="x86_64"
  UV_ARCH="x86_64-unknown-linux-gnu"
  YTDLP_ASSET="yt-dlp_linux"
  DENO_ARCH="x86_64-unknown-linux-gnu"
  DENO_SHA256="96da89ab0779d69b8448930e5ec04b0313577a0efc6a7ed401e3fb01c5e8cf15"
  ;;
aarch64 | arm64)
  SCRIBERR_ARCH="arm64"
  UV_ARCH="aarch64-unknown-linux-gnu"
  YTDLP_ASSET="yt-dlp_linux_aarch64"
  DENO_ARCH="aarch64-unknown-linux-gnu"
  DENO_SHA256="30dea419548c4eb5c361b4fe4476332f65a8213518af757a316d1e902b413f44"
  ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

HTTPS_PROTO='=https'
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

latest_tag() {
  local release_url="$1"
  basename "$(curl -fsSLI --proto "$HTTPS_PROTO" --proto-redir "$HTTPS_PROTO" -o /dev/null -w '%{url_effective}' "$release_url")"
}

verify_sha256() {
  local expected="$1" file="$2" label="$3"
  if [[ -z "$expected" ]] || ! echo "${expected}  ${file}" | sha256sum -c --quiet -; then
    msg_error "Checksum verification failed for ${label}"
    exit 1
  fi
}

msg_info "Installing Scriberr"
SCRIBERR_TAG="${SCRIBERR_VERSION:-}"
if [[ -z "$SCRIBERR_TAG" ]]; then
  SCRIBERR_TAG=$(latest_tag "https://github.com/rishikanthc/Scriberr/releases/latest")
fi
SCRIBERR_ASSET="Scriberr_Linux_${SCRIBERR_ARCH}.tar.gz"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$SCRIBERR_ASSET" \
  "https://github.com/rishikanthc/Scriberr/releases/download/${SCRIBERR_TAG}/${SCRIBERR_ASSET}"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/checksums.txt" \
  "https://github.com/rishikanthc/Scriberr/releases/download/${SCRIBERR_TAG}/checksums.txt"
SCRIBERR_SHA256=$(awk -v asset="$SCRIBERR_ASSET" '$2 == asset {print $1}' "$WORK_DIR/checksums.txt")
verify_sha256 "$SCRIBERR_SHA256" "$WORK_DIR/$SCRIBERR_ASSET" "$SCRIBERR_ASSET"
mkdir -p /opt/scriberr "$WORK_DIR/scriberr"
tar -xzf "$WORK_DIR/$SCRIBERR_ASSET" -C "$WORK_DIR/scriberr"
install -m 0755 "$WORK_DIR/scriberr/scriberr" /opt/scriberr/scriberr
printf '%s\n' "$SCRIBERR_TAG" >/opt/scriberr/.version
msg_ok "Installed Scriberr ${SCRIBERR_TAG}"

# Scriberr builds its WhisperX/PyAnnote/Parakeet Python environments with uv
# at startup (mirrors upstream's Docker runtime dependencies).
msg_info "Installing uv"
UV_TAG=$(latest_tag "https://github.com/astral-sh/uv/releases/latest")
UV_ASSET="uv-${UV_ARCH}.tar.gz"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$UV_ASSET" \
  "https://github.com/astral-sh/uv/releases/download/${UV_TAG}/${UV_ASSET}"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/${UV_ASSET}.sha256" \
  "https://github.com/astral-sh/uv/releases/download/${UV_TAG}/${UV_ASSET}.sha256"
if ! (cd "$WORK_DIR" && sha256sum -c --quiet "${UV_ASSET}.sha256"); then
  msg_error "Checksum verification failed for ${UV_ASSET}"
  exit 1
fi
mkdir -p "$WORK_DIR/uv"
tar -xzf "$WORK_DIR/$UV_ASSET" -C "$WORK_DIR/uv"
install -m 0755 "$WORK_DIR/uv/uv-${UV_ARCH}/uv" /usr/local/bin/uv
install -m 0755 "$WORK_DIR/uv/uv-${UV_ARCH}/uvx" /usr/local/bin/uvx
msg_ok "Installed uv ${UV_TAG}"

msg_info "Installing yt-dlp"
YTDLP_TAG=$(latest_tag "https://github.com/yt-dlp/yt-dlp/releases/latest")
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$YTDLP_ASSET" \
  "https://github.com/yt-dlp/yt-dlp/releases/download/${YTDLP_TAG}/${YTDLP_ASSET}"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/SHA2-256SUMS" \
  "https://github.com/yt-dlp/yt-dlp/releases/download/${YTDLP_TAG}/SHA2-256SUMS"
YTDLP_SHA256=$(awk -v asset="$YTDLP_ASSET" '$2 == asset {print $1}' "$WORK_DIR/SHA2-256SUMS")
verify_sha256 "$YTDLP_SHA256" "$WORK_DIR/$YTDLP_ASSET" "$YTDLP_ASSET"
install -m 0755 "$WORK_DIR/$YTDLP_ASSET" /usr/local/bin/yt-dlp
msg_ok "Installed yt-dlp ${YTDLP_TAG}"

msg_info "Installing Deno"
DENO_VERSION="v2.9.9"
DENO_ASSET="deno-${DENO_ARCH}.zip"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$DENO_ASSET" \
  "https://dl.deno.land/release/${DENO_VERSION}/${DENO_ASSET}"
verify_sha256 "$DENO_SHA256" "$WORK_DIR/$DENO_ASSET" "$DENO_ASSET"
mkdir -p "$WORK_DIR/deno"
unzip -q -o "$WORK_DIR/$DENO_ASSET" -d "$WORK_DIR/deno"
install -m 0755 "$WORK_DIR/deno/deno" /usr/local/bin/deno
msg_ok "Installed Deno ${DENO_VERSION}"

msg_info "Setting Up Scriberr User and Data"
if ! id -u scriberr >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/scriberr --shell /usr/sbin/nologin scriberr
fi
mkdir -p \
  /opt/scriberr/data/uploads \
  /opt/scriberr/data/transcripts \
  /opt/scriberr/data/temp \
  /opt/scriberr/whisperx-env \
  /var/lib/scriberr
chown -R scriberr:scriberr /opt/scriberr/data /opt/scriberr/whisperx-env /var/lib/scriberr
chmod 0750 /opt/scriberr/data /opt/scriberr/data/uploads /opt/scriberr/data/transcripts \
  /opt/scriberr/data/temp /opt/scriberr/whisperx-env /var/lib/scriberr
msg_ok "Set Up Scriberr User and Data"

msg_info "Configuring Scriberr"
cat <<'EOF' >/opt/scriberr/scriberr.env
# Scriberr settings. Apply changes with: systemctl restart scriberr
HOST=0.0.0.0
PORT=8080
APP_ENV=production
# Cookies are Secure by default in production, which breaks login over plain
# HTTP on a LAN address. Set true when served over HTTPS.
SECURE_COOKIES=false
DATABASE_PATH=/opt/scriberr/data/scriberr.db
UPLOAD_DIR=/opt/scriberr/data/uploads
TRANSCRIPTS_DIR=/opt/scriberr/data/transcripts
WHISPERX_ENV=/opt/scriberr/whisperx-env
JWT_SECRET_FILE=/opt/scriberr/data/jwt_secret
HOME=/var/lib/scriberr
UV_PYTHON=3.11
UV_PYTHON_DOWNLOADS=auto
EOF
chmod 0644 /opt/scriberr/scriberr.env
msg_ok "Configured Scriberr"

# Pre-install the managed CPython the model environments run on, so the first
# service start does not depend on a system Python version.
msg_info "Pre-installing Python 3.11 for Scriberr"
runuser -u scriberr -- env HOME=/var/lib/scriberr UV_PYTHON_DOWNLOADS=auto \
  /usr/local/bin/uv python install 3.11
msg_ok "Pre-installed Python 3.11"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/scriberr.service
[Unit]
Description=Scriberr - self-hosted audio transcription
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=scriberr
Group=scriberr
WorkingDirectory=/opt/scriberr
EnvironmentFile=/opt/scriberr/scriberr.env
ExecStart=/opt/scriberr/scriberr
Restart=on-failure
RestartSec=10
TimeoutStartSec=infinity
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now scriberr
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
