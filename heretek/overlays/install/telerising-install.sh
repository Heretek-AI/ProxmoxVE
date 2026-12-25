#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sunsettrack4/telerising-api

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
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating telerising user"
if ! id telerising >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin --home-dir /opt/telerising telerising
fi
msg_ok "Created telerising user"

# Upstream (sunsettrack4/telerising-api) publishes no checksum file, so
# known-good SHA256 hashes for the pinned release are embedded below and
# verified before the zip is unpacked. TELERISING_VERSION pins another
# release; it is refused unless TELERISING_SHA256 supplies its hash
# (verify that hash against a trusted copy of the zip yourself first).
TELERISING_VERSION="${TELERISING_VERSION:-0.14.9}"
[[ "${TELERISING_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Invalid TELERISING_VERSION value: ${TELERISING_VERSION}"
  exit 1
}
TELERISING_TAG="v${TELERISING_VERSION}"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) TELERISING_ASSET="telerising-v${TELERISING_VERSION}_x86-64_linux.zip" ;;
arm64 | aarch64) TELERISING_ASSET="telerising-v${TELERISING_VERSION}_arm64_raspbian.zip" ;;
*)
  msg_error "Unsupported architecture for Telerising API: $(uname -m)"
  exit 1
  ;;
esac

TELERISING_EXPECTED=""
case "${TELERISING_VERSION}:${TELERISING_ASSET}" in
"0.14.9:telerising-v0.14.9_x86-64_linux.zip") TELERISING_EXPECTED="4c11ca3392ff6182f413322628c4b01209dc92e84cdb444488e268cfdc2681ea" ;;
"0.14.9:telerising-v0.14.9_arm64_raspbian.zip") TELERISING_EXPECTED="3a716403694b75e80953dedcd4770ef5859e3f173e1dff4e01ee752302d429d1" ;;
*)
  # Unpinned version/asset combination (Sonar shell:S131): leave
  # TELERISING_EXPECTED empty so the guard below either takes the
  # operator-supplied TELERISING_SHA256 or refuses the install.
  ;;
esac
if [[ -z "${TELERISING_EXPECTED}" ]]; then
  if [[ -n "${TELERISING_SHA256:-}" ]]; then
    TELERISING_EXPECTED="${TELERISING_SHA256}"
  else
    msg_error "No pinned SHA256 for Telerising API ${TELERISING_TAG} (${TELERISING_ASSET}) - refusing to install unverified. Set TELERISING_SHA256 to the release zip hash after verifying it yourself."
    exit 1
  fi
fi
[[ "${TELERISING_EXPECTED}" =~ ^[0-9a-f]{64}$ ]] || {
  msg_error "Invalid SHA256 value for ${TELERISING_ASSET}"
  exit 1
}

msg_info "Installing Telerising API ${TELERISING_TAG}"
TELERISING_BASE_URL="https://github.com/sunsettrack4/telerising-api/releases/download/${TELERISING_TAG}"
TELERISING_WORKDIR="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit handler,
# and a bare trap 'rm -rf ...' EXIT would replace it (losing completion
# reporting) while trap - EXIT would suppress it entirely. Instead every
# fallible step below cleans up TELERISING_WORKDIR in its own failure branch,
# so the core handler runs untouched on every path.

if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 \
  -o "${TELERISING_WORKDIR}/${TELERISING_ASSET}" "${TELERISING_BASE_URL}/${TELERISING_ASSET}"; then
  msg_error "Download of ${TELERISING_ASSET} failed - refusing to install"
  rm -rf "${TELERISING_WORKDIR:-}"
  exit 1
fi

msg_info "Verifying SHA256 checksum"
TELERISING_ACTUAL="$(sha256sum "${TELERISING_WORKDIR}/${TELERISING_ASSET}" | awk '{print $1}')"
if [[ -z "${TELERISING_ACTUAL}" || "${TELERISING_EXPECTED}" != "${TELERISING_ACTUAL}" ]]; then
  msg_error "SHA256 mismatch for ${TELERISING_ASSET} - refusing to install"
  rm -rf "${TELERISING_WORKDIR:-}"
  exit 1
fi
msg_ok "Verified SHA256 checksum"

if ! $STD unzip -q -o "${TELERISING_WORKDIR}/${TELERISING_ASSET}" -d /opt/.telerising-install.$$ ||
  ! mv /opt/.telerising-install.$$/telerising /opt/telerising ||
  ! chmod +x /opt/telerising/api ||
  ! $STD chown -R telerising:telerising /opt/telerising; then
  msg_error "Failed to install ${TELERISING_ASSET} - refusing to continue"
  rm -rf "${TELERISING_WORKDIR:-}" "/opt/.telerising-install.$$"
  exit 1
fi
rmdir "/opt/.telerising-install.$$" 2>/dev/null || true
printf '%s\n' "${TELERISING_VERSION}" >"$HOME/.telerising"
rm -rf "${TELERISING_WORKDIR}"
msg_ok "Installed Telerising API ${TELERISING_TAG}"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/telerising.service
[Unit]
Description=Telerising API Service
Documentation=https://github.com/sunsettrack4/telerising-api
After=network.target
Wants=network.target

[Service]
Type=simple
User=telerising
Group=telerising
WorkingDirectory=/opt/telerising
ExecStart=/opt/telerising/api
Restart=on-failure
RestartSec=5
SyslogIdentifier=telerising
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
ReadWritePaths=/opt/telerising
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
$STD systemctl enable -q --now telerising
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
