#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Suwayomi/Suwayomi-Server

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
  jq \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing Java Runtime"
JAVA_VERSION="25" setup_java
msg_ok "Installed Java Runtime"

msg_info "Creating Suwayomi Updater"
cat <<'EOF' >/usr/local/bin/suwayomi-update
#!/usr/bin/env bash
# Downloads the official Suwayomi-Server jar release, verifies it against
# the release's published Checksums.sha256, and installs it to
# /opt/suwayomi/Suwayomi-Server.jar.
# Usage: suwayomi-update [latest | vX.Y.Z]
set -euo pipefail

# Serialize concurrent updater invocations before any staging writes:
# two runs would otherwise overwrite the shared *.jar.new/*.jar.prev
# files and could install one release while recording another. Hold the
# lock on fd 9 through staging, swap, startup validation and the version
# write; the EXIT trap releases it implicitly at process exit. The lock
# file itself stays in place (unlinking it would let a concurrent run
# lock a different inode).
exec 9>/var/lock/suwayomi-update.lock
if ! flock -n 9; then
  echo "ERROR: another suwayomi-update is already running" >&2
  exit 1
fi

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/Suwayomi/Suwayomi-Server/releases/latest | jq -r '.tag_name')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Suwayomi-Server release tag: ${tag}" >&2
  exit 1
}

asset="Suwayomi-Server-${tag}.jar"
base_url="https://github.com/Suwayomi/Suwayomi-Server/releases/download/${tag}"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 1800 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "${base_url}/Checksums.sha256" -o "${tmpdir}/Checksums.sha256"

grep -F "  ${asset}" "${tmpdir}/Checksums.sha256" | {
  read -r expected _
  [[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
    echo "ERROR: no valid checksum entry for ${asset} in Checksums.sha256" >&2
    exit 1
  }
  printf '%s  %s\n' "${expected}" "${tmpdir}/${asset}" | sha256sum --check --quiet
} || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

# Download and SHA-256 verification are complete and the running service
# is untouched until here. Back the current jar up FIRST, stop the service
# only for the swap, and keep the backup until the new jar is confirmed
# running: restarting the service alone cannot recover if the new jar
# fails to start, so on any failure after the swap the EXIT trap restores
# the previous jar and restarts it.
mkdir -p /opt/suwayomi
install -m 0644 "${tmpdir}/${asset}" "/opt/suwayomi/Suwayomi-Server.jar.new"

have_prev=0
if [[ -f /opt/suwayomi/Suwayomi-Server.jar ]]; then
  cp -a /opt/suwayomi/Suwayomi-Server.jar /opt/suwayomi/Suwayomi-Server.jar.prev
  have_prev=1
fi

service_stopped=0
swapped=0
rollback_on_failure() {
  # Restore stop->swap->start of the PREVIOUS release: stop whatever
  # is running (the replacement service if it was started, otherwise
  # a no-op), restore its JAR, and restart it only if the service was
  # active before the update (was_active). The old trap restored the
  # JAR while the replacement process kept running and
  # service_stopped=0 suppressed the restart, leaving the restored
  # previous JAR installed but the replacement process alive (and the
  # caller reporting failure without restarting anything).
  if [[ "${swapped}" -eq 1 && "${have_prev}" -eq 1 ]]; then
    systemctl stop suwayomi 2>/dev/null || true
    mv -f /opt/suwayomi/Suwayomi-Server.jar.prev /opt/suwayomi/Suwayomi-Server.jar 2>/dev/null || true
    have_prev=0
    service_stopped="${was_active}"
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start suwayomi 2>/dev/null || true
  fi
  rm -f /opt/suwayomi/Suwayomi-Server.jar.new
  rm -rf "${tmpdir}"
}
trap rollback_on_failure EXIT

was_active=0
if systemctl is-active --quiet suwayomi 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop suwayomi
fi
swapped=1
mv -f "/opt/suwayomi/Suwayomi-Server.jar.new" "/opt/suwayomi/Suwayomi-Server.jar"
# Keep rollback enabled until the replacement is confirmed running:
# a bounded is-active poll must pass before swapped is cleared, the
# backup deleted, or the new version recorded. On failure the EXIT trap
# (swapped=1) restores the previous jar.
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start suwayomi
  service_stopped=0
  startup_deadline=$((SECONDS + 30))
  started=0
  while ((SECONDS < startup_deadline)); do
    if systemctl is-active --quiet suwayomi; then
      started=1
      break
    fi
    sleep 1
  done
  if [[ "${started}" -ne 1 ]]; then
    echo "ERROR: Suwayomi-Server ${tag} did not stay running after startup; rolling back" >&2
    # The trap stops the replacement, restores the previous JAR and
    # restarts it (service_stopped is set there once the JAR is
    # restored); do not pre-set it to 1 here or the trap's stop would
    # be conflated with an already-stopped service.
    exit 1
  fi
fi
swapped=0
if [[ "${have_prev}" -eq 1 ]]; then
  rm -f /opt/suwayomi/Suwayomi-Server.jar.prev
fi
echo "${tag#v}" >"${HOME:-/root}/.suwayomi"
echo "Installed Suwayomi-Server ${tag}"
EOF
chmod +x /usr/local/bin/suwayomi-update
msg_ok "Created Suwayomi Updater"

msg_info "Installing Suwayomi-Server"
mkdir -p /opt/suwayomi
$STD /usr/local/bin/suwayomi-update "${var_suwayomi_version:-latest}"
msg_ok "Installed Suwayomi-Server"

msg_info "Creating Suwayomi User"
if ! id suwayomi >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/suwayomi --shell /usr/sbin/nologin suwayomi
fi
mkdir -p /var/lib/suwayomi
chown suwayomi:suwayomi /var/lib/suwayomi
chmod 0750 /var/lib/suwayomi
msg_ok "Created Suwayomi User"

msg_info "Creating Server Config"
if [[ ! -f /var/lib/suwayomi/server.conf ]]; then
  # Seed the upstream reference config (port 4567, JRE 21+ defaults) so the
  # stable config file exists from first install; the server upgrades it
  # on subsequent starts.
  conf_tmp="$(mktemp -d)"
  $STD unzip -q -j /opt/suwayomi/Suwayomi-Server.jar server-reference.conf -d "$conf_tmp"
  mv "$conf_tmp/server-reference.conf" /var/lib/suwayomi/server.conf
  rm -rf "$conf_tmp"
  chown suwayomi:suwayomi /var/lib/suwayomi/server.conf
  chmod 0640 /var/lib/suwayomi/server.conf
fi
msg_ok "Created Server Config"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/suwayomi.service
[Unit]
Description=Suwayomi-Server (Mihon/Tachiyomi extension manga reader server)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=suwayomi
Group=suwayomi
Environment="DBUS_SESSION_BUS_ADDRESS=disabled:"
ExecStart=/usr/bin/java -Dsuwayomi.tachidesk.config.server.rootDir=/var/lib/suwayomi -Dsuwayomi.tachidesk.config.server.initialOpenInBrowserEnabled=false -Dsuwayomi.tachidesk.config.server.systemTrayEnabled=false -jar /opt/suwayomi/Suwayomi-Server.jar
WorkingDirectory=/var/lib/suwayomi
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
ReadWritePaths=/var/lib/suwayomi

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now suwayomi
if ! systemctl is-active --quiet suwayomi; then
  msg_error "Suwayomi-Server failed to start; check: journalctl -u suwayomi"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
