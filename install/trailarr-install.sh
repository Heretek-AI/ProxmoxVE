#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/trailarr/trailarr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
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
  unzip \
  xz-utils
msg_ok "Installed Dependencies"

msg_info "Creating trailarr user"
if ! id trailarr >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin --home-dir /nonexistent trailarr
fi
msg_ok "Created trailarr user"

msg_info "Installing Trailarr"
RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 60 "https://api.github.com/repos/trailarr/trailarr/releases/latest" | jq -r '.tag_name // empty')"
if [[ -z "${RELEASE}" ]]; then
  msg_error "Could not determine the latest Trailarr release"
  exit 1
fi
case "$(uname -m)" in
x86_64 | amd64) ASSET="trailarr-${RELEASE}-linux-x64.tar.gz" ;;
aarch64 | arm64) ASSET="trailarr-${RELEASE}-linux-arm64.tar.gz" ;;
*)
  msg_error "Unsupported architecture for Trailarr: $(uname -m) (upstream ships linux-x64, linux-arm64, linux-arm and linux-x86 only)"
  exit 1
  ;;
esac
BASE_URL="https://github.com/trailarr/trailarr/releases/download/${RELEASE}"
INSTALL_DIR="/opt/trailarr"
WORKDIR="$(mktemp -d)"
STAGE="$(mktemp -d "${WORKDIR}/stage.XXXXXX")"
# No EXIT trap here: catch_errors already installed the core on_exit handler,
# and a bare `trap 'rm -rf ...' EXIT` would replace it (losing completion
# reporting) while `trap - EXIT` would suppress it entirely. Instead every
# fallible step below cleans up WORKDIR in its own failure branch, so the
# core handler runs untouched on every path.

# Healing: a previous aborted run may have left partial junk. /opt/trailarr is
# the install dir (binary only); state lives in /var/lib/trailarr. Refuse to
# follow a symlink escape-target.
if [[ -L "${INSTALL_DIR}" ]]; then
  msg_error "${INSTALL_DIR} is a symlink - refusing to install"
  rm -rf "${WORKDIR}"
  exit 1
fi
if [[ -e "${INSTALL_DIR}/trailarr" && ! -x "${INSTALL_DIR}/trailarr" ]] ||
  [[ -e "${INSTALL_DIR}" && ! -d "${INSTALL_DIR}" ]]; then
  msg_warn "${INSTALL_DIR} looks like leftover partial state - removing it before install"
  rm -rf "${INSTALL_DIR}"
fi

if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 900 --speed-limit 8192 --speed-time 60 -o "${WORKDIR}/${ASSET}" "${BASE_URL}/${ASSET}"; then
  msg_error "Download of ${ASSET} failed - refusing to install"
  rm -rf "${WORKDIR}"
  exit 1
fi

# Upstream publishes no checksum file; the GitHub API asset digest is the
# only integrity signal, and it is fetched over the same TLS connection as
# the download. Authenticated TLS is what authenticates the archive.
msg_info "Verifying SHA256 digest"
EXPECTED="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 60 "https://api.github.com/repos/trailarr/trailarr/releases/tags/${RELEASE}" |
  jq -r --arg asset "${ASSET}" '.assets[] | select(.name == $asset) | .digest // empty' | sed 's/^sha256://')"
ACTUAL="$(sha256sum "${WORKDIR}/${ASSET}" | awk '{print $1}')"
if [[ -z "${EXPECTED}" || "${EXPECTED}" != "${ACTUAL}" ]]; then
  msg_error "SHA256 mismatch for ${ASSET} - refusing to install"
  rm -rf "${WORKDIR}"
  exit 1
fi
msg_ok "Verified SHA256 digest"

msg_info "Unpacking Trailarr"
if ! tar -xzf "${WORKDIR}/${ASSET}" -C "${STAGE}"; then
  msg_error "Failed to unpack ${ASSET} - refusing to install"
  rm -rf "${WORKDIR}"
  exit 1
fi
STAGED_BIN="$(find "${STAGE}" -maxdepth 2 -type f -name trailarr | head -n 1)"
if [[ -z "${STAGED_BIN}" || ! -x "${STAGED_BIN}" ]]; then
  msg_error "Staged binary missing or not executable - refusing to install"
  rm -rf "${WORKDIR}"
  exit 1
fi

mkdir -p "${INSTALL_DIR}"
if ! install -T -m 0755 "${STAGED_BIN}" "${INSTALL_DIR}/trailarr" ||
  ! chown root:root "${INSTALL_DIR}/trailarr"; then
  msg_error "Failed to install Trailarr binary - refusing to continue"
  rm -rf "${WORKDIR}"
  exit 1
fi
printf '%s\n' "${RELEASE#v}" >"$HOME/.trailarr"
rm -rf "${WORKDIR}"
msg_ok "Installed Trailarr ${RELEASE}"

# State directory (Trailarr hardcodes /var/lib/trailarr: config/config.yml,
# trailarr.db BoltDB, logs/, MediaCover/, cookies.txt, bin/ffmpeg, bin/yt-dlp).
# The daemon user owns it; the app creates config.yml with its own defaults
# (loopback-only trustedProxies) on first start.
STATE_DIR="/var/lib/trailarr"
if [[ -L "${STATE_DIR}" ]]; then
  msg_error "${STATE_DIR} is a symlink - refusing to create state directory"
  exit 1
fi
mkdir -p "${STATE_DIR}/config" "${STATE_DIR}/logs" "${STATE_DIR}/MediaCover" "${STATE_DIR}/bin" "${STATE_DIR}/lib"
$STD chown -R trailarr:trailarr "${STATE_DIR}"
chmod 0750 "${STATE_DIR}" "${STATE_DIR}/config" "${STATE_DIR}/logs" "${STATE_DIR}/MediaCover"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/trailarr.service
[Unit]
Description=Trailarr Service - Trailers & Extras for Radarr/Sonarr
Documentation=https://github.com/trailarr/trailarr
After=network.target
Wants=network.target

[Service]
Type=simple
User=trailarr
Group=trailarr
WorkingDirectory=/opt/trailarr
ExecStart=/opt/trailarr/trailarr
Environment="GIN_MODE=release"
Restart=on-failure
RestartSec=5
SyslogIdentifier=trailarr
NoNewPrivileges=yes
PrivateDevices=yes
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/trailarr
LockPersonality=yes
RemoveIPC=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now trailarr

# Type=simple reports started before the binary initializes, so poll
# the HTTP port before claiming success; on failure show status and
# journal instead of a URL that does not respond.
msg_info "Waiting for Trailarr"
TRAILARR_READY=""
HTTP_CODE=""
for _ in $(seq 1 30); do
  HTTP_CODE="$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ 2>/dev/null || true)"
  if [[ -n "${HTTP_CODE}" && "${HTTP_CODE}" != "000" ]]; then
    TRAILARR_READY="yes"
    break
  fi
  sleep 2
done
if [[ -z "${TRAILARR_READY}" ]]; then
  systemctl status trailarr --no-pager 2>&1 | head -n 30 || true
  journalctl -u trailarr -n 50 --no-pager 2>&1 || true
  msg_error "Trailarr did not become ready; see status and journal above (journalctl -u trailarr -f)."
  exit 1
fi
msg_ok "Trailarr is ready"
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
