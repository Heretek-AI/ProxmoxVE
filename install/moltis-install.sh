#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/moltis-org/moltis

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Web UI port (must match frontend interface_port 13131) and a single
# empty-string value reused by the share staging logic below.
MOLTIS_PORT="13131"
MOLTIS_EMPTY=""

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  libgomp1 \
  libstdc++6
msg_ok "Installed Dependencies"

msg_info "Creating Moltis User"
if ! id moltis >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/moltis --shell /usr/sbin/nologin moltis
fi
mkdir -p /var/lib/moltis /var/lib/moltis/.moltis /opt/moltis
chown moltis:moltis /var/lib/moltis /var/lib/moltis/.moltis
chmod 0750 /var/lib/moltis
# The updater stages the web share assets under ~/.moltis/share as root;
# pre-creating .moltis owned by the service user keeps every runtime
# write (database, sessions, memory) under the service home writable
# even before the first updater-created tree lands there.
chmod 0750 /var/lib/moltis/.moltis
msg_ok "Created Moltis User"

msg_info "Creating Moltis Updater"
cat <<'EOF' >/usr/local/bin/moltis-update
#!/usr/bin/env bash
# Downloads the official Moltis binary release, verifies its published
# SHA-256 checksum, and installs the binary to /opt/moltis/moltis (plus the
# release's share assets under the service home, mirroring upstream's
# binary installer layout).
# Usage: moltis-update [latest | YYYYMMDD.NN | vX.Y.Z]
set -euo pipefail

# Single empty-string value reused by the share staging logic below.
# (Defined here as well as in the installer: this heredoc body runs as
# a standalone script under set -u, so it cannot borrow the
# installer's variable.)
MOLTIS_EMPTY=""

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/moltis-org/moltis/releases/latest | jq -r '.tag_name')"
else
  tag="${requested}"
fi
version="${tag#v}"
[[ "${version}" =~ ^[0-9]{8}\.[0-9]+(-beta\.[0-9]+)?$ || "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Moltis release tag: ${tag}" >&2
  exit 1
}
# Date-based tags (YYYYMMDD.NN) are bare; semver tags carry a "v" prefix.
# Asset names use the bare version either way (mirrors upstream install.sh).
if [[ "${version}" =~ ^[0-9]{8}\. ]]; then
  tag="${version}"
else
  tag="v${version}"
fi

case "$(uname -m)" in
x86_64) target="x86_64-unknown-linux-gnu" ;;
aarch64 | arm64) target="aarch64-unknown-linux-gnu" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="moltis-${version}-${target}.tar.gz"
base_url="https://github.com/moltis-org/moltis/releases/download/${tag}"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "${base_url}/${asset}.sha256" -o "${tmpdir}/${asset}.sha256"

(cd "${tmpdir}" && sha256sum -c --quiet "${asset}.sha256") || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

mkdir -p "${tmpdir}/extract" /opt/moltis
tar -xzf "${tmpdir}/${asset}" -C "${tmpdir}/extract"
binary="${tmpdir}/extract/moltis"
[[ -x "${binary}" ]] || {
  echo "ERROR: moltis binary missing from ${asset}" >&2
  exit 1
}

# Stage the shared web/WASM assets next to the binary swap. Upstream's
# installer copies share/moltis (or share/ when it directly holds web/ and
# wasm/) into ~/.moltis/share; the service home is /var/lib/moltis.
if [[ -d "${tmpdir}/extract/share/moltis" ]]; then
  share_src="${tmpdir}/extract/share/moltis"
elif [[ -d "${tmpdir}/extract/share/web" && -d "${tmpdir}/extract/share/wasm" ]]; then
  share_src="${tmpdir}/extract/share"
else
  share_src="${MOLTIS_EMPTY}"
fi
if [[ -n "${share_src}" ]]; then
  mkdir -p "${tmpdir}/share.new"
  cp -R "${share_src}/." "${tmpdir}/share.new/"
  chown -R moltis:moltis "${tmpdir}/share.new"
fi
install -m 0755 "${binary}" "/opt/moltis/moltis.new"

# Download, SHA-256 verification, extraction, and staging are complete and
# the running service is untouched until here. Stop it only for the binary
# (and share) swap, and restart it on any failure after the stop (EXIT
# trap) so a failed update leaves the previous binary serving instead of a
# stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start moltis 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

was_active=0
if systemctl is-active --quiet moltis 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop moltis
fi
mv -f "/opt/moltis/moltis.new" "/opt/moltis/moltis"
# The service home must stay writable by the unprivileged service
# user: .moltis is created here as root (mkdir runs before the share
# tree is moved in), so hand ownership to moltis right away. A
# root-owned .moltis would make the first database/session write fail
# and the service would exit before binding its port.
if [[ -d "${tmpdir}/share.new" ]]; then
  install -d -o moltis -g moltis -m 0750 /var/lib/moltis/.moltis
  rm -rf /var/lib/moltis/.moltis/share.old
fi
if [[ -d "${tmpdir}/share.new" && -d /var/lib/moltis/.moltis/share ]]; then
  mv /var/lib/moltis/.moltis/share /var/lib/moltis/.moltis/share.old
fi
if [[ -d "${tmpdir}/share.new" ]]; then
  mv "${tmpdir}/share.new" /var/lib/moltis/.moltis/share
  rm -rf /var/lib/moltis/.moltis/share.old
fi
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start moltis
  service_stopped=0
fi
echo "${version}" >"${HOME:-/root}/.moltis"
echo "Installed Moltis ${version}"
EOF
chmod +x /usr/local/bin/moltis-update
msg_ok "Created Moltis Updater"

msg_info "Installing Moltis"
$STD /usr/local/bin/moltis-update "${var_moltis_version:-latest}"
# Repair ownership of any root-created runtime tree left by the
# updater before the first service start (see the share staging note
# in moltis-update).
if [[ -d /var/lib/moltis/.moltis ]]; then
  chown -R moltis:moltis /var/lib/moltis/.moltis
fi
msg_ok "Installed Moltis"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/moltis.service
[Unit]
Description=Moltis personal agent server
After=network-online.target
Wants=network-online.target
Documentation=https://docs.moltis.org

[Service]
Type=simple
User=moltis
Group=moltis
Environment=HOME=/var/lib/moltis
ExecStart=/opt/moltis/moltis --bind 0.0.0.0 --port 13131 --no-open-browser
WorkingDirectory=/var/lib/moltis
Restart=on-failure
RestartSec=5
ReadWritePaths=/var/lib/moltis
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
$STD systemctl enable --now moltis
msg_ok "Created Service"

msg_info "Waiting for Moltis to become healthy"
# Scheme-less loopback TCP probe: the web UI port must accept
# connections before this install may report success. enable --now
# alone cannot prove the first start survived (a crash-looping unit
# still enables cleanly), so gate completion on the listening port
# and surface the journal tail when the deadline passes.
MOLTIS_HEALTHY=0
for _ in $(seq 1 60); do
  if (exec 3<>"/dev/tcp/127.0.0.1/${MOLTIS_PORT}") 2>/dev/null; then
    MOLTIS_HEALTHY=1
    break
  fi
  sleep 2
done
if [[ "${MOLTIS_HEALTHY}" -ne 1 ]]; then
  msg_error "Moltis did not become healthy within 120 seconds. Recent service log:"
  journalctl -u moltis --no-pager -n 50 2>/dev/null || true
  exit 1
fi
msg_ok "Moltis is healthy"

motd_ssh
customize
cleanup_lxc
