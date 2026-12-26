#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/daniela-hase/onvif-server

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# daniela-hase/onvif-server is a Node.js app (per its README and
# Dockerfile), not a Go binary: it presents an existing camera's
# RTSP/snapshot streams as virtual ONVIF Profile S devices ("Onvif
# Cardinal") so third-party cameras work with UniFi Protect 5.x.
# Upstream publishes source only — no releases, no tags — and the
# GHCR image (ghcr.io/daniela-hase/onvif-server) was last built
# 2024-10-16, predating the pinned commit, so this installer installs
# the pinned commit tarball natively on Node 22 (matching upstream's
# Dockerfile node:22-alpine) after sha256 verification. No lockfile
# exists upstream (it is gitignored): npm install resolves the
# versions pinned in package.json (only simple-node-logger-se floats
# within its ^21.8.19 range).
#
# One container = one virtual device. Upstream resolves the bind IP
# from the interface MAC in config.yaml, so the seeded device presents
# this container's eth0 MAC/IP (unique per LXC — UniFi Protect
# identifies cameras by MAC, so repeat installs, one per camera, are
# the intended deployment). The seeded target is upstream's README
# example and MUST be replaced with the operator's real camera before
# Protect can use it. Operator config is preserved across reinstalls:
# the seed is written only when no config existed before apt ran
# (recorded below, cf. bind9-install.sh).
ONVIF_SERVER_COMMIT="7aa2c541b67b1a2760887a1706d7a5e45e5ae1a4"
ONVIF_SERVER_TARBALL_URL="https://codeload.github.com/daniela-hase/onvif-server/tar.gz/${ONVIF_SERVER_COMMIT}"
ONVIF_SERVER_TARBALL_SHA256="bdf6c8d85024be5d394c08a106e4479e78db684e5cb02c488ac77ab5a9ba2fd4"
ONVIF_SERVER_DIR="/opt/onvif-server"
ONVIF_SERVER_CONFIG="/etc/onvif-server/config.yaml"
ONVIF_SERVER_SERVICE="onvif-server"
ONVIF_SERVER_USER="onvif"

ONVIF_CONFIG_PREEXISTED="0"
if [[ -f "${ONVIF_SERVER_CONFIG}" ]]; then
  ONVIF_CONFIG_PREEXISTED="1"
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2
msg_ok "Installed Dependencies"

msg_info "Setting up Node.js"
NODE_VERSION="22" setup_nodejs
msg_ok "Set up Node.js"

msg_info "Creating Service User"
if ! id -u "${ONVIF_SERVER_USER}" >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin "${ONVIF_SERVER_USER}"
fi
msg_ok "Created Service User"

msg_info "Installing ${ONVIF_SERVER_SERVICE} (${ONVIF_SERVER_COMMIT:0:7})"
ONVIF_STAGE="$(mktemp -d)"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${ONVIF_STAGE}/src.tar.gz" "${ONVIF_SERVER_TARBALL_URL}"; then
  msg_error "Download failed; refusing to continue."
  exit 1
fi
if ! printf '%s  %s\n' "${ONVIF_SERVER_TARBALL_SHA256}" "${ONVIF_STAGE}/src.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Tarball checksum mismatch; refusing to install unverified code."
  exit 1
fi
mkdir -p "${ONVIF_STAGE}/app"
if ! tar xzf "${ONVIF_STAGE}/src.tar.gz" -C "${ONVIF_STAGE}/app" --strip-components=1; then
  msg_error "Tarball extraction failed; refusing to continue."
  exit 1
fi
if ! (cd "${ONVIF_STAGE}/app" && $STD npm install --omit=dev --no-audit --no-fund --ignore-scripts); then
  msg_error "npm install failed; refusing to continue."
  exit 1
fi
if systemctl is-active --quiet "${ONVIF_SERVER_SERVICE}"; then
  $STD systemctl stop "${ONVIF_SERVER_SERVICE}"
fi
rm -rf "${ONVIF_SERVER_DIR}"
cp -a "${ONVIF_STAGE}/app" "${ONVIF_SERVER_DIR}"
rm -rf "${ONVIF_STAGE}"
chown -R root:root "${ONVIF_SERVER_DIR}"
chmod -R go+rX "${ONVIF_SERVER_DIR}"
msg_ok "Installed ${ONVIF_SERVER_SERVICE}"

# Derive this container's primary interface MAC/IPv4. The MAC is
# seeded into the config (upstream binds the IPv4 resolved from it);
# the IPv4 is the readiness-probe target.
ONVIF_IFACE="eth0"
if [[ ! -d "/sys/class/net/${ONVIF_IFACE}" ]]; then
  for _onvif_iface in /sys/class/net/*; do
    _onvif_name="$(basename "${_onvif_iface}")"
    if [[ "${_onvif_name}" != "lo" ]]; then
      ONVIF_IFACE="${_onvif_name}"
      break
    fi
  done
fi
ONVIF_MAC="$(cat "/sys/class/net/${ONVIF_IFACE}/address" 2>/dev/null || true)"
if ! [[ "${ONVIF_MAC}" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
  msg_error "Could not determine a valid MAC address for ${ONVIF_IFACE}; refusing to seed configuration."
  exit 1
fi
ONVIF_IP="$(ip -4 -o addr show dev "${ONVIF_IFACE}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
if [[ -z "${ONVIF_IP}" ]]; then
  msg_error "Could not determine an IPv4 address for ${ONVIF_IFACE}; refusing to continue."
  exit 1
fi

# Seed upstream's README example configuration on fresh installs only.
# The target camera, stream paths and geometry are EXAMPLE values the
# operator must replace (or regenerate with --create-config against a
# real camera); no credential material is ever written by this script.
if [[ "${ONVIF_CONFIG_PREEXISTED}" != "1" ]]; then
  msg_info "Writing Example Configuration"
  ONVIF_UUID="$(cat /proc/sys/kernel/random/uuid)"
  mkdir -p /etc/onvif-server
  cat <<EOF >"${ONVIF_SERVER_CONFIG}"
# =====================================================================
# EXAMPLE CONFIGURATION FROM THE UPSTREAM README - NOT YOUR CAMERA.
# Replace the target block (hostname, ports, RTSP/snapshot paths) and
# the stream geometry (width/height/framerate/bitrate) with your real
# camera's values, then restart: systemctl restart onvif-server
# Or generate a config from a real ONVIF camera instead:
#   cd /opt/onvif-server && node main.js --create-config
# (interactive; then replace its <ONVIF PROXY MAC ADDRESS HERE> with
# this container's MAC below, and merge the result into this file.)
# No passwords live in this file: UniFi Protect adoption uses the REAL
# camera's ONVIF username/password. Never embed credentials in the
# RTSP/snapshot paths below.
# =====================================================================
onvif:
  # mac: this container's ${ONVIF_IFACE} MAC, seeded at install time.
  # Upstream binds the IPv4 address of the interface with this MAC.
  # To present a different address, set hostname: explicitly here.
  - mac: ${ONVIF_MAC}
    ports:
      server: 8081
      rtsp: 8554
      snapshot: 8580
    name: Channel1
    uuid: ${ONVIF_UUID}
    highQuality:
      rtsp: /cam/realmonitor?channel=1&subtype=0&unicast=true&proto=Onvif
      snapshot: /onvif/snapshot?channel=1&subtype=0
      width: 2592
      height: 1944
      framerate: 12
      bitrate: 2048
      quality: 4
    lowQuality:
      rtsp: /cam/realmonitor?channel=1&subtype=1&unicast=true&proto=Onvif
      snapshot: /onvif/snapshot?channel=1&subtype=1
      width: 352
      height: 288
      framerate: 12
      bitrate: 160
      quality: 1
    # EXAMPLE TARGET - replace with your real ONVIF camera / RTSP host.
    target:
      hostname: 192.168.1.152
      ports:
        rtsp: 554
        snapshot: 80
EOF
  chown "root:${ONVIF_SERVER_USER}" "${ONVIF_SERVER_CONFIG}"
  chmod 0640 "${ONVIF_SERVER_CONFIG}"
  msg_ok "Wrote example configuration to ${ONVIF_SERVER_CONFIG}"
fi

# Validate the effective configuration (seeded, or a preserved operator
# file on reinstall) parses as YAML before starting anything, so a
# broken edit surfaces here instead of as a silently dead service
# (upstream exits on invalid config without serving).
msg_info "Validating Configuration"
if ! (cd "${ONVIF_SERVER_DIR}" && node -e "const fs=require('fs');const YAML=require('yaml');YAML.parse(fs.readFileSync('${ONVIF_SERVER_CONFIG}','utf8'));"); then
  msg_error "Configuration is not valid YAML. Fix ${ONVIF_SERVER_CONFIG} and re-run."
  exit 1
fi
msg_ok "Configuration is valid YAML"

msg_info "Creating Service"
ONVIF_NODE_BIN="$(command -v node)"
cat <<EOF >/etc/systemd/system/"${ONVIF_SERVER_SERVICE}".service
[Unit]
Description=Virtual ONVIF Server (daniela-hase/onvif-server)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${ONVIF_SERVER_USER}
Group=${ONVIF_SERVER_USER}
WorkingDirectory=${ONVIF_SERVER_DIR}
ExecStart=${ONVIF_NODE_BIN} ${ONVIF_SERVER_DIR}/main.js ${ONVIF_SERVER_CONFIG}
Restart=on-failure
RestartSec=10
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q "${ONVIF_SERVER_SERVICE}"
if ! $STD systemctl restart "${ONVIF_SERVER_SERVICE}"; then
  msg_error "Failed to start ${ONVIF_SERVER_SERVICE}. Check: journalctl -u ${ONVIF_SERVER_SERVICE}"
  exit 1
fi

# Bounded readiness probe: upstream's unauthenticated /snapshot.png
# answers 200 once the SOAP server is bound to this container's IPv4.
# interface_port is null in the catalog because upstream binds only
# that MAC-resolved address (never loopback), so a loopback probe of
# 8081 can never pass; the generic listener probe applies instead.
ONVIF_SCHEME="http"
ONVIF_PROBE_URL="${ONVIF_SCHEME}://${ONVIF_IP}:8081/snapshot.png"
onvif_probe_out=""
onvif_deadline=$((SECONDS + 30))
while ((SECONDS < onvif_deadline)); do
  onvif_probe_out="$(curl -fsS --max-time 3 --connect-timeout 2 -o /dev/null -w '%{http_code}' "${ONVIF_PROBE_URL}" 2>/dev/null || true)"
  if [[ "${onvif_probe_out}" == "200" ]]; then
    break
  fi
  sleep 1
done
if [[ "${onvif_probe_out}" != "200" ]]; then
  msg_error "Virtual ONVIF Server did not answer on ${ONVIF_PROBE_URL} within 30 seconds. Check: journalctl -u ${ONVIF_SERVER_SERVICE} (a common cause is a config mac matching no interface)."
  exit 1
fi

# Completion marker for update_script: written only after the pinned
# code is installed and the server answers. Updates refuse to run
# without it, so a half-installed tree is retried, not trusted.
printf '%s\n' "${ONVIF_SERVER_COMMIT}" >"${ONVIF_SERVER_DIR}/.installed-commit"
msg_ok "Virtual ONVIF Server is healthy (${ONVIF_IP}:8081)"

motd_ssh
customize
cleanup_lxc
