#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gravitl/netmaker

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned release verified live against upstream gravitl/netmaker.
# v1.8.0 publishes only a linux-amd64 server binary (no linux-arm64),
# plus netmaker_1.8.0_checksums.txt covering that asset.
NETMAKER_PINNED_VERSION="1.8.0"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  mosquitto
msg_ok "Installed Dependencies"

# Stop the stock broker now so its default (anonymous) config is never
# left running; it is reconfigured below and started on 1883 only.
systemctl stop mosquitto 2>/dev/null || true

# SERVER_HOST is the hostname/IP clients use to reach the API (8081)
# and the broker (1883). Preset var_server_host for unattended runs,
# answer the terminal prompt, or fall back to the container IP.
# The install script is fed to the container on stdin, so a plain read
# would consume the rest of this script. Reading the controlling
# terminal needs a probe that fails before any redirection output is
# attempted: an unreadable path test alone is not enough, because the
# device can exist and be readable while opening it still fails with
# no controlling terminal (the factory runs with no TTY and stdin as
# the script itself). Fall back to the container IP in that case.
if [[ -z "${var_server_host:-}" ]] && (: </dev/tty >/dev/tty) 2>/dev/null; then
  echo "${TAB3}Netmaker needs the hostname/IP clients will use to reach this server (example: vpn.example.com or 192.168.1.50)." >/dev/tty
  echo "${TAB3}Leave the answer empty to use this container's primary IP." >/dev/tty
  read -r -p "${TAB3}Server host: " var_server_host </dev/tty || true
fi
if [[ -z "${var_server_host:-}" ]]; then
  var_server_host="$(hostname -I | awk '{print $1}')"
fi
[[ -n "${var_server_host:-}" ]] || {
  msg_error "Could not determine the container IP; set var_server_host before running (e.g. var_server_host=vpn.example.com)"
  exit 1
}
if [[ ! "$var_server_host" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$var_server_host" == *..* ]] || [[ "$var_server_host" == -* ]] || [[ "$var_server_host" == *. ]]; then
  msg_error "Invalid server host: ${var_server_host}"
  exit 1
fi
if [[ "$var_server_host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_info "WARNING: var_server_host is a bare IP. Netclient enrollment requires a certificate-valid HTTPS endpoint (enrollment tokens build an https:// URL on port 443), so enrollment will fail until a TLS reverse proxy for this host is configured and SERVER_API_CONN_STRING/BROKER_ENDPOINT point at it - see frontend/public/json/netmaker.json notes. The local plain-HTTP API health check passing does not make enrollment work."
fi

# Architecture/microarchitecture selection shared by the downloader
# (staged here and in the updater). Upstream publishes only
# netmaker-linux-amd64 for the server in v1.8.0, so fail closed on
# any other architecture instead of guessing an asset name.
netmaker_release_arch() {
  case "$(uname -m)" in
  x86_64 | amd64)
    echo "amd64"
    ;;
  *)
    return 1
    ;;
  esac
}

# Local plain-HTTP health probe URL. The API serves plain HTTP on
# loopback, so the scheme is kept in a variable and the banner stays
# scheme-less; the downloads above stay HTTPS-only.
LOCAL_SCHEME="http"
HEALTH_URL="${LOCAL_SCHEME}://127.0.0.1:8081/api/server/health"
# Downloads the Netmaker server binary for a release version (without
# the leading "v"), verifies it against the release checksums file,
# and leaves it at the staged path WITHOUT touching the live binary.
# The caller swaps it into place only after verification, so a failed
# download leaves the running service untouched.
# Args: <version, e.g. 1.8.0> <staged-binary-path>
netmaker_download_release() {
  local version="$1" staged="$2"
  local arch asset url sums_url sums_name tmpdir expected_line expected

  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid Netmaker version: ${version}"
    return 1
  }
  arch="$(netmaker_release_arch)" || {
    msg_error "Unsupported architecture: $(uname -m) (upstream publishes only netmaker-linux-amd64 for the server)"
    return 1
  }

  asset="netmaker-linux-${arch}"
  sums_name="netmaker_${version}_checksums.txt"
  url="https://github.com/gravitl/netmaker/releases/download/v${version}/${asset}"
  sums_url="https://github.com/gravitl/netmaker/releases/download/v${version}/${sums_name}"

  tmpdir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '${tmpdir}'" RETURN

  msg_info "Downloading ${asset} (v${version})"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    -o "${tmpdir}/${asset}" "$url" || return 1
  msg_ok "Downloaded ${asset}"

  msg_info "Verifying ${asset} against ${sums_name}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${tmpdir}/${sums_name}" "$sums_url" || return 1
  # Fail closed: no matching entry or a checksum mismatch refuses install.
  expected_line="$(grep -F "  ${asset}" "${tmpdir}/${sums_name}" || true)"
  expected="$(printf '%s\n' "$expected_line" | awk '{print $1}' | head -n 1)"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "No usable SHA256 entry for ${asset} in ${sums_name}"
    return 1
  }
  printf '%s  %s\n' "$expected" "${tmpdir}/${asset}" | sha256sum -c --quiet - || {
    msg_error "SHA256 mismatch for ${asset} - refusing to install"
    return 1
  }
  msg_ok "Verified ${asset}"

  msg_info "Staging Netmaker v${version}"
  mkdir -p "$(dirname "$staged")"
  install -m 755 "${tmpdir}/${asset}" "$staged" || return 1
  msg_ok "Staged Netmaker v${version}"
}

# Records an installed version for the updater and later inspection.
netmaker_record_version() {
  local version="$1"
  mkdir -p /opt/netmaker
  echo "${version}" >/opt/netmaker/.version
  echo "${version}" >"${HOME:-/root}/.netmaker"
}

msg_info "Installing Netmaker Binaries"
mkdir -p /opt/netmaker
# Install the pinned release through the function defined above; the
# standalone helper file written below wraps the same function.
staged_bin="$(mktemp /opt/netmaker/.netmaker.XXXXXX)"
trap 'rm -f "${staged_bin}"' EXIT
netmaker_download_release "${NETMAKER_PINNED_VERSION}" "$staged_bin"
mv "$staged_bin" /opt/netmaker/netmaker
trap - EXIT
netmaker_record_version "${NETMAKER_PINNED_VERSION}"
msg_ok "Installed Netmaker Binaries"

# Shared downloader binary used by install and /usr/bin/update flows.
# It is deliberately self-contained (no core functions) so the
# updater can reuse the exact same download/verify logic.
msg_info "Creating Netmaker update helpers"
cat <<'EOF' >/usr/local/bin/netmaker-install-binaries
#!/usr/bin/env bash
set -euo pipefail
msg_info() { echo "==> $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
EOF
declare -f netmaker_release_arch netmaker_download_release netmaker_record_version >>/usr/local/bin/netmaker-install-binaries
cat <<'MAIN' >>/usr/local/bin/netmaker-install-binaries
version="${1:?usage: netmaker-install-binaries <version>}"
case "$version" in
v*) version="${version#v}" ;;
*) ;;
esac
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "ERROR: invalid Netmaker version: ${version}" >&2; exit 1; }
mkdir -p /opt/netmaker
staged="$(mktemp /opt/netmaker/.netmaker.XXXXXX)"
trap 'rm -f "${staged}"' EXIT
netmaker_download_release "$version" "$staged"
mv "$staged" /opt/netmaker/netmaker
trap - EXIT
netmaker_record_version "$version"
echo "Installed Netmaker v${version}"
MAIN
chmod +x /usr/local/bin/netmaker-install-binaries
msg_ok "Created Netmaker update helpers"

# /usr/bin/update calls this via ct/netmaker.sh update_script():
# re-downloads the latest release and verifies it BEFORE stopping
# anything; then backs up data + the old binary, swaps, restarts,
# health-checks the REST API, and best-effort restores the backup
# on failure (a partial schema migration can still require manual
# recovery - the rollback is not a guarantee of a running service).
{
  cat <<'HDR'
#!/usr/bin/env bash
set -euo pipefail
msg_info() { echo "==> $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
HDR
  declare -f netmaker_release_arch netmaker_download_release netmaker_record_version
  cat <<'MAIN'
# Serialize updaters before the version check: two processes must not
# share the data.pre-update / netmaker.pre-update backup paths. The
# lock is held on fd 9 until this process exits (rollback or cleanup).
# Local plain-HTTP health probe URL (scheme kept in a variable).
LOCAL_SCHEME="http"
HEALTH_URL="${LOCAL_SCHEME}://127.0.0.1:8081/api/server/health"
mkdir -p /opt/netmaker
exec 9>/opt/netmaker/.update.lock
flock -x 9 || { msg_error "Could not acquire Netmaker update lock"; exit 1; }
LATEST="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://api.github.com/repos/gravitl/netmaker/releases/latest | jq -r '.tag_name')"
[[ -n "$LATEST" && "$LATEST" != "null" ]] || { msg_error "Could not read the latest Netmaker release"; exit 1; }
VERSION="${LATEST#v}"
CURRENT="$(cat /opt/netmaker/.version 2>/dev/null || true)"
if [[ "$VERSION" == "$CURRENT" ]]; then
  echo "Netmaker v${VERSION} is already installed"
  exit 0
fi
echo "Updating Netmaker v${CURRENT:-unknown} -> v${VERSION}"
echo "WARNING: Netmaker requires sequential schema migrations between some releases (e.g. v1.8.0 required a completed v1.7.0 database). If upstream requires an intermediate version, this update will fail its health check and roll back; upgrade step-by-step instead."

mkdir -p /opt/netmaker
# Stage on the destination filesystem: renaming within /opt/netmaker
# is atomic, unlike a cross-filesystem move that could truncate the
# live binary if the copy failed mid-way.
STAGED_DIR="$(mktemp -d /opt/netmaker/.update.XXXXXX)"
# Failure recovery, armed before the service is stopped below: if a
# backup copy, the swap, or any later step fails under set -e, restart
# the unchanged binary when no complete backup+replacement exists
# (never restore an incomplete backup), or roll back when both
# completed. rollback_update is defined below and looked up at exit.
recovery_armed=0
backups_complete=0
replacement_done=0
update_exit_handler() {
  rc=$?
  trap - EXIT
  rm -rf "${STAGED_DIR}"
  if [[ "${rc}" -ne 0 && "${recovery_armed:-0}" -eq 1 && "${backups_complete:-0}" -eq 1 && "${replacement_done:-0}" -eq 1 ]]; then
    rollback_update || true
  elif [[ "${rc}" -ne 0 && "${recovery_armed:-0}" -eq 1 ]]; then
    msg_error "Update failed before replacement completed; restarting unchanged Netmaker binary"
    systemctl start netmaker 2>/dev/null || true
  else
    :
  fi
  exit "${rc}"
}
trap update_exit_handler EXIT
netmaker_download_release "$VERSION" "${STAGED_DIR}/netmaker.new"

rollback_update() {
  msg_error "Rollback: restoring the pre-update binary when a backup exists"
  systemctl stop netmaker 2>/dev/null || true
  # Automatic rollback is best-effort only: a schema migration may
  # already have rewritten the database, in which case the old binary
  # cannot safely run against it. Data is restored only when a
  # pre-update backup exists, and the operator (not this script) must
  # confirm from the journal that the restored service is healthy,
  # or restore /opt/netmaker/data.pre-update by hand.
  if [[ -x /opt/netmaker/netmaker.pre-update ]]; then
    mv /opt/netmaker/netmaker.pre-update /opt/netmaker/netmaker
    msg_info "Previous binary restored"
  else
    msg_error "No pre-update binary backup found; leaving the installed binary in place"
  fi
  if [[ -d /opt/netmaker/data.pre-update ]]; then
    rm -rf /opt/netmaker/data
    mv /opt/netmaker/data.pre-update /opt/netmaker/data
    msg_info "Pre-update data backup restored"
  else
    msg_error "No pre-update data backup found; database left as-is (check for partial migrations)"
  fi
  if [[ -n "${CURRENT:-}" ]]; then
    netmaker_record_version "$CURRENT"
  fi
  if systemctl start netmaker; then
    msg_error "Restored service started - verify with: curl -fsS ${HEALTH_URL}"
  else
    msg_error "Restored service failed to start - manual recovery required (journalctl -u netmaker)"
  fi
}

recovery_armed=1
systemctl stop netmaker
rm -rf /opt/netmaker/data.pre-update
rm -f /opt/netmaker/netmaker.pre-update
if [[ -d /opt/netmaker/data ]]; then
  cp -a /opt/netmaker/data /opt/netmaker/data.pre-update
fi
cp -a /opt/netmaker/netmaker /opt/netmaker/netmaker.pre-update
backups_complete=1
mv "${STAGED_DIR}/netmaker.new" /opt/netmaker/netmaker
replacement_done=1
netmaker_record_version "$VERSION"
if ! systemctl start netmaker; then
  rollback_update
  recovery_armed=0
  exit 1
fi
ready=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 "${HEALTH_URL}" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if [[ "$ready" != "1" ]]; then
  rollback_update
  recovery_armed=0
  exit 1
fi
# Disarm rollback BEFORE deleting the backups: the replacement has
# passed its health check, and the deletions invalidate the recovery
# snapshot. If cleanup failed while recovery was still armed, the EXIT
# handler would "roll back" the healthy replacement onto an incomplete
# snapshot (deleting live data first). A cleanup failure must instead
# leave the healthy replacement and its live data intact.
recovery_armed=0
rm -rf /opt/netmaker/data.pre-update
rm -f /opt/netmaker/netmaker.pre-update
echo "Netmaker v${VERSION} installed"
MAIN
} >/usr/local/bin/netmaker-update
chmod +x /usr/local/bin/netmaker-update

msg_info "Creating Netmaker User"
if ! id -u netmaker >/dev/null 2>&1; then
  useradd --system --home-dir /opt/netmaker --no-create-home --shell /usr/sbin/nologin netmaker
fi
mkdir -p /opt/netmaker/data /etc/netmaker
msg_ok "Created Netmaker User"

msg_info "Configuring Netmaker"
# Secrets are generated once and preserved across reinstalls: reuse
# the values from an existing env file (parsed, never sourced) so a
# re-run cannot strand existing clients or the master-key login.
# Preserved values start empty; the regex guards below replace any
# missing or malformed value with a freshly generated secret.
master_key="${MASTER_KEY:-}"
mq_username="netmaker"
mq_password="${MQ_PASSWORD:-}"
if [[ -f /etc/netmaker/netmaker.env ]]; then
  master_key="$(awk -F= '/^MASTER_KEY=/{print substr($0, index($0, "=") + 1); exit}' /etc/netmaker/netmaker.env)"
  mq_password="$(awk -F= '/^MQ_PASSWORD=/{print substr($0, index($0, "=") + 1); exit}' /etc/netmaker/netmaker.env)"
  existing_mq_username="$(awk -F= '/^MQ_USERNAME=/{print substr($0, index($0, "=") + 1); exit}' /etc/netmaker/netmaker.env)"
fi
if [[ "${existing_mq_username:-}" =~ ^[A-Za-z0-9._-]+$ ]]; then
  mq_username="$existing_mq_username"
fi
if [[ ! "$master_key" =~ ^[A-Za-z0-9]{16,}$ ]]; then
  master_key="$(openssl rand -hex 24)"
fi
if [[ ! "$mq_password" =~ ^[A-Za-z0-9]{16,}$ ]]; then
  mq_password="$(openssl rand -hex 24)"
fi
# Values above are validated/generated (hostname regex, hex/alnum),
# so the unquoted heredoc cannot inject extra environment lines.
cat >/etc/netmaker/netmaker.env <<EOF
SERVER_HOST=${var_server_host}
SERVER_NAME=${var_server_host}
SERVER_API_CONN_STRING=${var_server_host}:8081
SERVER_HTTP_HOST=${var_server_host}
COREDNS_ADDR=${var_server_host}
API_PORT=8081
DATABASE=sqlite
MASTER_KEY=${master_key}
MQ_USERNAME=${mq_username}
MQ_PASSWORD=${mq_password}
SERVER_BROKER_ENDPOINT=ws://127.0.0.1:1883
BROKER_ENDPOINT=ws://${var_server_host}:1883
REST_BACKEND=on
TELEMETRY=off
VERBOSITY=1
EOF
chmod 600 /etc/netmaker/netmaker.env
chown -R netmaker:netmaker /opt/netmaker
chmod 750 /opt/netmaker /opt/netmaker/data
msg_ok "Configured Netmaker"

msg_info "Configuring Mosquitto Broker"
# The server binary has no embedded broker: clients and the server
# itself reach Mosquitto over websocket on 1883 (BROKER_ENDPOINT
# above). Authentication is mandatory; the password file is hashed
# by mosquitto_passwd and only readable by the mosquitto user.
cat >/etc/mosquitto/mosquitto.conf <<'EOF'
per_listener_settings false
listener 1883
protocol websockets
allow_anonymous false
password_file /etc/mosquitto/password.txt
EOF
rm -f /etc/mosquitto/password.txt
$STD mosquitto_passwd -b -c /etc/mosquitto/password.txt "$mq_username" "$mq_password"
chown mosquitto:mosquitto /etc/mosquitto/password.txt
chmod 640 /etc/mosquitto/password.txt
msg_ok "Configured Mosquitto Broker"

msg_info "Creating Netmaker Service"
cat <<'EOF' >/etc/systemd/system/netmaker.service
[Unit]
Description=Netmaker WireGuard mesh control plane
After=network-online.target mosquitto.service
Wants=network-online.target mosquitto.service

[Service]
Type=simple
User=netmaker
Group=netmaker
WorkingDirectory=/opt/netmaker
EnvironmentFile=/etc/netmaker/netmaker.env
ExecStart=/opt/netmaker/netmaker
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/opt/netmaker
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q mosquitto netmaker
msg_ok "Created Netmaker Service"

msg_info "Starting Netmaker Services"
systemctl start mosquitto
broker_ready=0
for _ in $(seq 1 15); do
  if (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null; then
    broker_ready=1
    break
  fi
  sleep 2
done
if [[ "$broker_ready" != "1" ]]; then
  msg_error "Mosquitto broker did not become ready on port 1883"
  exit 1
fi
systemctl start netmaker
msg_info "Waiting for Netmaker REST API"
api_ready=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 "${HEALTH_URL}" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 2
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Netmaker REST API did not become ready on port 8081 (check: journalctl -u netmaker -u mosquitto)"
  exit 1
fi
msg_ok "Started Netmaker Services"

motd_ssh
customize
cleanup_lxc
