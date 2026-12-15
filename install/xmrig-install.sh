#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/xmrig/xmrig

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/ztnet-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# POLICY (deliberate): XMRig is a crypto miner. This installer defaults to a
# BENCHMARK/IDLE configuration with NO usable pool configured, and the
# systemd service is created but NOT enabled. Nothing here can start mining
# unattended: the operator must explicitly edit /etc/xmrig/config.json
# (pool URL + wallet address) and run `systemctl enable --now xmrig`.
# Benchmarking is on-demand only (`xmrig --bench=1M`, see footer/JSON notes).
#
# Why the placeholder pool is 127.0.0.1:3333 with an empty wallet instead of
# an empty pools list (verified live against 6.27.0):
#   - pools: [] is an invalid config; XMRig rejects it and falls back to
#     searching ./config.json, ~/.xmrig.json etc. If a donate config is
#     found there it mines to donate.v2.xmrig.com. An invalid config must
#     never silently fall back.
#   - An enabled pool pointing at 127.0.0.1 with user "" keeps the config
#     valid (`xmrig --dry-run` passes), but there is no pool server and no
#     wallet, so no useful work can be submitted anywhere.
#   - donate-level: 0 requests no donation, but 6.27.0 rejects 0
#     (Pools::setDonateLevel requires >= the 1% minimum), so the level
#     stays at its default 1% -- upstream-enforced dev donation, with
#     no config switch to disable it. The donation strategy's idle
#     timer starts at service launch and does not wait for the primary
#     pool: after roughly 50-150 minutes it connects to the donation
#     pool and can mine for about a minute per window. So the "nothing
#     mines" idle state holds only while the service is stopped (the
#     default: created but not enabled); once an operator starts the
#     service -- even with this unchanged placeholder config --
#     donation can occur. Disclosed in the JSON notes; do not start
#     the service until that is acceptable.
#   - autosave: false prevents XMRig rewriting the operator's config on RPC
#     changes (hashrate-data / settings leak surface stays operator-owned).
#
# XMRIG_VERSION may be preset (e.g. for unattended/reproducible installs);
# it defaults to the pinned release below rather than "latest", so an
# upstream re-release cannot change what a fresh install receives.
XMRIG_VERSION="${XMRIG_VERSION:-6.27.0}"
if [[ ! "${XMRIG_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid XMRIG_VERSION value: $XMRIG_VERSION"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

case "$(uname -m)" in
x86_64) ;;
*)
  msg_error "Unsupported architecture: $(uname -m) (supported: x86_64)"
  exit 1
  ;;
esac

msg_info "Installing XMRig ${XMRIG_VERSION}"
XMRIG_RELEASE="v${XMRIG_VERSION}"
XMRIG_ASSET="xmrig-${XMRIG_VERSION}-linux-static-x64.tar.gz"
XMRIG_BASE="https://github.com/xmrig/xmrig/releases/download/${XMRIG_RELEASE}"
XMRIG_WORK="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 300 \
  -o "${XMRIG_WORK}/SHA256SUMS" "${XMRIG_BASE}/SHA256SUMS" || {
    msg_error "Failed to download XMRig checksums."
    rm -rf "${XMRIG_WORK}"
    exit 1
  }
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 \
  -o "${XMRIG_WORK}/${XMRIG_ASSET}" "${XMRIG_BASE}/${XMRIG_ASSET}" || {
    msg_error "Failed to download XMRig ${XMRIG_RELEASE}."
    rm -rf "${XMRIG_WORK}"
    exit 1
  }
# Upstream SHA256SUMS marks the asset binary-mode ("*name" in
# field 2), so accept the filename with or without the leading *.
printf '%s  %s\n' "$(awk -v f="${XMRIG_ASSET}" '$2 == f || $2 == "*" f {print $1; exit}' "${XMRIG_WORK}/SHA256SUMS")" "${XMRIG_WORK}/${XMRIG_ASSET}" | sha256sum --check || {
  msg_error "XMRig checksum verification failed."
  rm -rf "${XMRIG_WORK}"
  exit 1
}
mkdir -p /opt/xmrig /etc/xmrig
tar -xzf "${XMRIG_WORK}/${XMRIG_ASSET}" -C "${XMRIG_WORK}" || {
  msg_error "Failed to extract the XMRig release."
  rm -rf "${XMRIG_WORK}"
  exit 1
}
install -m 0755 "${XMRIG_WORK}/xmrig-${XMRIG_VERSION}/xmrig" /opt/xmrig/xmrig
rm -rf "${XMRIG_WORK}"
ln -sf /opt/xmrig/xmrig /usr/local/bin/xmrig
printf '%s\n' "${XMRIG_VERSION}" >/opt/xmrig/VERSION
chmod 0644 /opt/xmrig/VERSION
msg_ok "Installed XMRig ${XMRIG_VERSION}"

msg_info "Writing idle/benchmark configuration (no pool configured)"
# Generated config is mode 0600: once the operator edits in a real pool +
# wallet, the file must not be world-readable (wallet/pool credentials).
cat <<'EOF' >/etc/xmrig/config.json
{
    "autosave": false,
    "background": false,
    "colors": true,
    "donate-level": 0,
    "donate-over-proxy": 0,
    "http": {
        "enabled": false,
        "host": "127.0.0.1",
        "port": 0,
        "access-token": null,
        "restricted": true
    },
    "log-file": null,
    "pools": [
        {
            "algo": null,
            "coin": null,
            "url": "127.0.0.1:3333",
            "user": "",
            "pass": "x",
            "rig-id": null,
            "nicehash": false,
            "keepalive": false,
            "enabled": true,
            "tls": false,
            "tls-fingerprint": null,
            "daemon": false,
            "socks5": null,
            "self-select": null,
            "submit-to-origin": false
        }
    ],
    "pause-on-battery": true,
    "print-time": 60,
    "retries": 5,
    "retry-pause": 5,
    "syslog": false,
    "verbose": 0,
    "watch": true
}
EOF
chmod 0600 /etc/xmrig/config.json
msg_ok "Wrote configuration (operator must set pool + wallet to mine)"

msg_info "Creating Service (not enabled)"
cat <<'EOF' >/etc/systemd/system/xmrig.service
[Unit]
Description=XMRig CPU miner (operator-configured; see /etc/xmrig/config.json)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/xmrig/xmrig -c /etc/xmrig/config.json
WorkingDirectory=/opt/xmrig
Restart=on-failure
RestartSec=10
Nice=10

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/xmrig.service
$STD systemctl daemon-reload
# Deliberately NOT enabled and NOT started: with no real pool configured the
# miner must not run unattended. The operator enables it explicitly after
# editing the config.
msg_ok "Created Service (disabled; enable with: systemctl enable --now xmrig)"

motd_ssh
customize
cleanup_lxc
