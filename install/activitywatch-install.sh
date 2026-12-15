#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ActivityWatch/activitywatch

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
  jq
msg_ok "Installed Dependencies"

msg_info "Creating ActivityWatch Updater"
cat <<'EOF' >/usr/local/bin/activitywatch-update
#!/usr/bin/env bash
# Downloads the official ActivityWatch linux AppImage, verifies its SHA-256
# digest (from the GitHub release asset metadata), extracts it without FUSE
# (--appimage-extract) and installs it under /opt/activitywatch/app.
# Usage: activitywatch-update [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../download/<tag>/...) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/ActivityWatch/activitywatch/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/ActivityWatch/activitywatch/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid ActivityWatch release tag: ${tag}" >&2
  exit 1
}

case "$(uname -m)" in
x86_64 | amd64) ;;
*)
  echo "ERROR: ActivityWatch linux AppImage is x86_64-only here (legacy manylinux_2_28 build); unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="activitywatch-linux-x86_64-manylinux_2_28.AppImage"
base_url="https://github.com/ActivityWatch/activitywatch/releases/download/${tag}"

# Upstream publishes no checksum file; the release asset metadata carries a
# sha256 digest. Resolve and require it before downloading anything else.
# When the unauthenticated API is rate-limited (HTTP 403), fall back to the
# canonical digest recorded for this release in the installer that shipped
# with it; for any other release the API digest is mandatory and a 403 there
# fails closed instead of installing unverified.
expected="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/ActivityWatch/activitywatch/releases/tags/${tag}" 2>/dev/null |
  jq -r --arg asset "${asset}" \
  '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
expected="${expected#sha256:}"
if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ && "${tag}" == "v0.14.3" ]]; then
  expected="53462354522cb4c718a5cbbe561fd41bf5e110d83c85e59a2565e89f7820d2b4"
fi
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for ${asset} in release ${tag}; refusing to install unverified" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

# LXC has no FUSE: extract the AppImage instead of mounting it. The legacy
# manylinux_2_28 build ships aw-server-rust (the current server, port 5600)
# with its WebUI embedded; the Qt tray and watchers need a desktop and are
# not deployed here - watchers on other hosts sync to this server.
chmod +x "${tmpdir}/${asset}"
(cd "${tmpdir}" && "./${asset}" --appimage-extract >/dev/null)
server_bin="${tmpdir}/squashfs-root/aw-server-rust/aw-server-rust"
[[ -x "${server_bin}" ]] || {
  echo "ERROR: aw-server-rust binary missing from extracted ${asset}" >&2
  exit 1
}

# Download, verification and extraction are complete and the running service
# is untouched until here. Stop it only for the app swap, and restart it on
# any failure after the stop (EXIT trap) so a failed update leaves the
# previous app serving instead of a stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start activitywatch 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

mkdir -p /opt/activitywatch
rm -rf /opt/activitywatch/app.new
mkdir -p /opt/activitywatch/app.new
cp -a "${tmpdir}/squashfs-root/." /opt/activitywatch/app.new/
if systemctl is-active --quiet activitywatch 2>/dev/null; then
  service_stopped=1
  systemctl stop activitywatch
fi
rm -rf /opt/activitywatch/app.old
if [[ -d /opt/activitywatch/app ]]; then
  mv /opt/activitywatch/app /opt/activitywatch/app.old
fi
mv /opt/activitywatch/app.new /opt/activitywatch/app
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start activitywatch
  service_stopped=0
fi
rm -rf /opt/activitywatch/app.old
echo "${tag#v}" >/opt/activitywatch/VERSION
echo "Installed ActivityWatch server ${tag}"
EOF
chmod +x /usr/local/bin/activitywatch-update
msg_ok "Created ActivityWatch Updater"

msg_info "Installing ActivityWatch Server"
$STD /usr/local/bin/activitywatch-update "${var_activitywatch_version:-latest}"
msg_ok "Installed ActivityWatch Server"

msg_info "Creating ActivityWatch User"
if ! id activitywatch >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/activitywatch --shell /usr/sbin/nologin activitywatch
fi
mkdir -p /etc/activitywatch/activitywatch/aw-server-rust /var/lib/activitywatch /var/cache/activitywatch
chown activitywatch:activitywatch /var/lib/activitywatch
chmod 0750 /var/lib/activitywatch
msg_ok "Created ActivityWatch User"

msg_info "Creating Server Config"
# Default config written by aw-server-rust itself (address/port are commented
# in the template it generates): bind all interfaces on 5600 so watchers on
# other hosts can sync in, matching upstream's own systemd unit defaults.
cat >/etc/activitywatch/activitywatch/aw-server-rust/config.toml <<'EOF'
address = "0.0.0.0"
port = 5600
EOF
chmod 0644 /etc/activitywatch/activitywatch/aw-server-rust/config.toml
msg_ok "Created Server Config"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/activitywatch.service
[Unit]
Description=ActivityWatch Server (aw-server-rust)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=activitywatch
Group=activitywatch
Environment=HOME=/var/lib/activitywatch
Environment=XDG_DATA_HOME=/var/lib/activitywatch
Environment=XDG_CONFIG_HOME=/etc/activitywatch
Environment=XDG_CACHE_HOME=/var/cache/activitywatch
ExecStart=/opt/activitywatch/app/aw-server-rust/aw-server-rust
WorkingDirectory=/var/lib/activitywatch
Restart=on-failure
RestartSec=5
ReadWritePaths=/etc/activitywatch /var/lib/activitywatch /var/cache/activitywatch
CapabilityBoundingSet=
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateTmp=true
PrivateDevices=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now activitywatch
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
