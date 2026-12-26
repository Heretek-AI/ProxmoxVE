#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/JustArchiNET/ArchiSteamFarm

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
  libicu76 \
  openssl \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating archisteamfarm user"
if ! id archisteamfarm >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin --home-dir /opt/archisteamfarm archisteamfarm
fi
msg_ok "Created archisteamfarm user"

msg_info "Installing ArchiSteamFarm"
RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' "https://api.github.com/repos/JustArchiNET/ArchiSteamFarm/releases/latest" | jq -r '.tag_name // empty')"
if [[ -z "${RELEASE}" ]]; then
  msg_error "Could not determine the latest ArchiSteamFarm release"
  exit 1
fi
ASSET="ASF-linux-$(arch_resolve "x64" "arm64").zip"
BASE_URL="https://github.com/JustArchiNET/ArchiSteamFarm/releases/download/${RELEASE}"
WORKDIR="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit handler,
# and a bare `trap 'rm -rf ...' EXIT` would replace it (losing completion
# reporting) while `trap - EXIT` would suppress it entirely. Instead every
# fallible step below cleans up WORKDIR in its own failure branch, so the
# core handler runs untouched on every path.

if ! curl -fsSL --proto '=https' --proto-redir '=https' -o "${WORKDIR}/${ASSET}" "${BASE_URL}/${ASSET}" ||
  ! curl -fsSL --proto '=https' --proto-redir '=https' -o "${WORKDIR}/SHA512SUMS" "${BASE_URL}/SHA512SUMS"; then
  msg_error "Download of ${ASSET} failed - refusing to install"
  rm -rf "${WORKDIR:-}"
  exit 1
fi

msg_info "Verifying SHA512 checksum"
EXPECTED="$(awk -v file="${ASSET}" '$2 == file {print $1}' "${WORKDIR}/SHA512SUMS")"
ACTUAL="$(sha512sum "${WORKDIR}/${ASSET}" | awk '{print $1}')"
if [[ -z "${EXPECTED}" || "${EXPECTED}" != "${ACTUAL}" ]]; then
  msg_error "SHA512 mismatch for ${ASSET} - refusing to install"
  rm -rf "${WORKDIR:-}"
  exit 1
fi
msg_ok "Verified SHA512 checksum"

mkdir -p /opt/archisteamfarm
if ! $STD unzip -q -o "${WORKDIR}/${ASSET}" -d /opt/archisteamfarm ||
  ! chmod +x /opt/archisteamfarm/ArchiSteamFarm ||
  ! $STD chown -R archisteamfarm:archisteamfarm /opt/archisteamfarm; then
  msg_error "Failed to install ${ASSET} - refusing to continue"
  rm -rf "${WORKDIR:-}"
  exit 1
fi

# Seed the global config before the first start. "IPC": true matches
# upstream's DefaultIPC and keeps ASF listening on loopback:1242 (no
# IPC.config file means the Kestrel endpoint is localhost only), which
# is the catalog interface_port and the health probe target. Seeding
# IPC:false instead left nothing listening on 1242, so the service
# reported healthy at install yet failed the port probe. Loopback-only
# IPC is not network-exposed: reaching it from outside the container
# still needs SSH forwarding, or an IPCPassword plus an IPC.config
# Kestrel endpoint the operator adds deliberately. "UpdatePeriod": 0
# only disables ASF's own auto-apply (it still logs that a new version
# exists); updates then happen solely through the SHA512-checked
# /usr/bin/update flow. Seeded only when missing, so deliberate
# operator edits survive.
if [[ ! -e /opt/archisteamfarm/config/ASF.json ]]; then
  mkdir -p /opt/archisteamfarm/config
  cat >/opt/archisteamfarm/config/ASF.json <<'EOF'
{
  "IPC": true,
  "UpdatePeriod": 0
}
EOF
  chown archisteamfarm:archisteamfarm /opt/archisteamfarm/config/ASF.json
  # ASF.json later holds IPCPassword (and bot configs alongside it hold Steam
  # credentials), so keep it owner-only. The service runs as the
  # archisteamfarm user that owns both paths, so 600/750 still let it read
  # and write its config; a root operator can still edit them.
  chown archisteamfarm:archisteamfarm /opt/archisteamfarm/config
  chmod 750 /opt/archisteamfarm/config
  chmod 600 /opt/archisteamfarm/config/ASF.json
fi
printf '%s\n' "${RELEASE#v}" >"$HOME/.archisteamfarm"
rm -rf "${WORKDIR}"
msg_ok "Installed ArchiSteamFarm ${RELEASE}"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/archisteamfarm.service
[Unit]
Description=ArchiSteamFarm Service
Documentation=https://github.com/JustArchiNET/ArchiSteamFarm/wiki
After=network.target
Wants=network.target

[Service]
Type=simple
User=archisteamfarm
Group=archisteamfarm
WorkingDirectory=/opt/archisteamfarm
ExecStart=/opt/archisteamfarm/ArchiSteamFarm --no-restart --service --system-required
Restart=on-success
RestartSec=5
RuntimeDirectory=archisteamfarm
SyslogIdentifier=archisteamfarm
Environment="DOTNET_CLI_TELEMETRY_OPTOUT=true"
Environment="DOTNET_EnableDiagnostics=0"
Environment="DOTNET_NOLOGO=true"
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
ReadWritePaths=/opt/archisteamfarm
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
$STD systemctl enable -q --now archisteamfarm
msg_ok "Created Service"
# Restart semantics: --no-restart (as in upstream's own
# ArchiSteamFarm@.service) stops ASF from spawning a sibling process itself;
# systemd owns supervision. The seeded "UpdatePeriod": 0 above means ASF
# never self-updates, so no clean self-update exit occurs in practice; but
# an operator who re-enables updates relies on this: ASF exits 0 after
# applying a Stable self-update, so Restart=on-success (not on-failure,
# which never fires on a clean exit) is what would bring the new binary up.

motd_ssh
customize
cleanup_lxc
