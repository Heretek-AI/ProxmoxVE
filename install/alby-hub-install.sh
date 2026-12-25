#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getAlby/hub

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  bzip2 \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Creating Alby Hub Updater"
cat <<'EOF' >/usr/local/bin/alby-hub-update
#!/usr/bin/env bash
# Downloads the official Alby Hub server release, verifies its SHA-256
# checksum against the release manifest.txt, and installs
# bin/albyhub + lib/libldk_node.so to /opt/albyhub (the binary resolves
# libldk_node.so via its $ORIGIN/../lib RPATH, so keep that layout).
# Usage: alby-hub-update [latest | vX.Y.Z]
set -euo pipefail

# Serialize concurrent updater invocations before any staging writes:
# two runs would otherwise overwrite the shared *.new/*.prev files and
# could install one release while recording another. Hold the lock on
# fd 9 through backup, swap, startup validation, version recording and
# EXIT cleanup; the EXIT trap releases it implicitly at process exit.
exec 9>/var/lock/alby-hub-update.lock
if ! flock -n 9; then
  echo "ERROR: another alby-hub-update is already running" >&2
  exit 1
fi

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/getAlby/hub/releases/latest | jq -r '.tag_name')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Alby Hub release tag: ${tag}" >&2
  exit 1
}

case "$(uname -m)" in
x86_64) arch_suffix="x86_64" ;;
aarch64 | arm64) arch_suffix="aarch64" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="albyhub-Server-Linux-${arch_suffix}.tar.bz2"
base_url="https://github.com/getAlby/hub/releases/download/${tag}"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "${base_url}/manifest.txt" -o "${tmpdir}/manifest.txt"

# manifest.txt lines look like:
#   <sha256>  ./albyhub-Server-Linux-x86_64.tar.bz2
expected="$(awk -v file="${asset}" '$2 == file || $2 == "./" file {print $1}' "${tmpdir}/manifest.txt")"
actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
fi

mkdir -p "${tmpdir}/extract"
tar -xjf "${tmpdir}/${asset}" -C "${tmpdir}/extract"
binary="${tmpdir}/extract/bin/albyhub"
ldk_lib="${tmpdir}/extract/lib/libldk_node.so"
[[ -x "${binary}" && -f "${ldk_lib}" ]] || {
  echo "ERROR: albyhub binary or libldk_node.so missing from ${asset}" >&2
  exit 1
}

# Download, SHA-256 verification and extraction are complete and the
# running service is untouched until here. Back up the current files,
# stop the service only for the swap, and on any failure after the swap
# restore the previous files and restart via the EXIT trap, so a failed
# update leaves the previous binary serving instead of a stopped service.
mkdir -p /opt/albyhub/bin /opt/albyhub/lib
install -m 0755 "${binary}" "/opt/albyhub/bin/albyhub.new"
install -m 0644 "${ldk_lib}" "/opt/albyhub/lib/libldk_node.so.new"

have_prev=0
if [[ -f /opt/albyhub/bin/albyhub && -f /opt/albyhub/lib/libldk_node.so ]]; then
  cp -a /opt/albyhub/bin/albyhub /opt/albyhub/bin/albyhub.prev
  cp -a /opt/albyhub/lib/libldk_node.so /opt/albyhub/lib/libldk_node.so.prev
  have_prev=1
fi

service_stopped=0
swapped=0
rollback_on_failure() {
  if [[ "${swapped}" -eq 1 && "${have_prev}" -eq 1 ]]; then
    mv -f /opt/albyhub/bin/albyhub.prev /opt/albyhub/bin/albyhub 2>/dev/null || true
    mv -f /opt/albyhub/lib/libldk_node.so.prev /opt/albyhub/lib/libldk_node.so 2>/dev/null || true
    have_prev=0
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start albyhub 2>/dev/null || true
  fi
  rm -f /opt/albyhub/bin/albyhub.new /opt/albyhub/lib/libldk_node.so.new
  rm -rf "${tmpdir}"
  # The lock file itself is deliberately left in place: unlinking it here
  # would let a concurrent updater open a fresh inode and win flock on a
  # different file while this run still holds fd 9. Process exit closes
  # fd 9 and releases the lock.
}
trap rollback_on_failure EXIT

was_active=0
if systemctl is-active --quiet albyhub 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop albyhub
fi
swapped=1
mv -f /opt/albyhub/bin/albyhub.new /opt/albyhub/bin/albyhub
mv -f /opt/albyhub/lib/libldk_node.so.new /opt/albyhub/lib/libldk_node.so
# Keep rollback enabled until the replacement is confirmed running:
# Type=simple can let `systemctl start` succeed before a broken new
# binary exits, so a bounded is-active poll must pass before swapped
# is cleared, the backups are deleted, or the new version is recorded.
# On failure the EXIT trap (swapped=1) restores both previous files.
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start albyhub
  service_stopped=0
  startup_deadline=$((SECONDS + 30))
  started=0
  while ((SECONDS < startup_deadline)); do
    if systemctl is-active --quiet albyhub; then
      started=1
      break
    fi
    sleep 1
  done
  if [[ "${started}" -ne 1 ]]; then
    echo "ERROR: Alby Hub ${tag} did not stay running after startup; rolling back" >&2
    systemctl stop albyhub 2>/dev/null || true
    service_stopped=1
    exit 1
  fi
fi
swapped=0
if [[ "${have_prev}" -eq 1 ]]; then
  rm -f /opt/albyhub/bin/albyhub.prev /opt/albyhub/lib/libldk_node.so.prev
fi
echo "${tag#v}" >"${HOME:-/root}/.albyhub"
echo "Installed Alby Hub ${tag}"
EOF
chmod +x /usr/local/bin/alby-hub-update
msg_ok "Created Alby Hub Updater"

msg_info "Creating Alby Hub User"
if ! id albyhub >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/albyhub --shell /usr/sbin/nologin albyhub
fi
mkdir -p /var/lib/albyhub /etc/albyhub
chown albyhub:albyhub /var/lib/albyhub
chmod 0750 /var/lib/albyhub
msg_ok "Created Alby Hub User"

msg_info "Installing Alby Hub"
$STD /usr/local/bin/alby-hub-update "${var_alby_hub_version:-latest}"
# /opt/albyhub stays root-owned: root executes /opt/albyhub/bin/albyhub
# during updates, so the albyhub service user must not be able to
# replace the binary or its library. Only /var/lib/albyhub (the data
# directory) is writable by the service user.
chown -R root:root /opt/albyhub
chmod 0755 /opt/albyhub /opt/albyhub/bin /opt/albyhub/lib
msg_ok "Installed Alby Hub"

msg_info "Creating Alby Hub Config"
# Seeded only when missing, so a generated SETUP_CODE survives reinstalls.
# The environment file holds the one-time setup code, so it stays
# root-only (0600); systemd reads it as root before dropping privileges.
# LDK_GOSSIP_SOURCE is left empty to match upstream's own linux-x86_64
# installer start.sh. AUTO_UNLOCK_PASSWORD is deliberately not set:
# unlock the hub with its password after every (re)start.
if [[ ! -e /etc/albyhub/albyhub.env ]]; then
  setup_code="$(LC_ALL=C od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  cat >/etc/albyhub/albyhub.env <<EOF
WORK_DIR=/var/lib/albyhub
DATABASE_URI=/var/lib/albyhub/nwc.db
PORT=8080
SETUP_CODE=${setup_code}
LDK_GOSSIP_SOURCE=
EOF
  chmod 0600 /etc/albyhub/albyhub.env
fi
msg_ok "Created Alby Hub Config"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/albyhub.service
[Unit]
Description=Alby Hub Bitcoin Lightning wallet (NWC hub)
Documentation=https://albyhub.com
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=albyhub
Group=albyhub
EnvironmentFile=/etc/albyhub/albyhub.env
ExecStart=/opt/albyhub/bin/albyhub
WorkingDirectory=/var/lib/albyhub
Restart=on-failure
RestartSec=5
SyslogIdentifier=albyhub
ReadWritePaths=/var/lib/albyhub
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
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now albyhub
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
