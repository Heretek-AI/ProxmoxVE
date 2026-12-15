#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/AnalogJ/scrutiny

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
  gnupg \
  jq \
  smartmontools
msg_ok "Installed Dependencies"

msg_info "Setting Up InfluxDB Repository"
setup_deb822_repo \
  "influxdata" \
  "https://repos.influxdata.com/influxdata-archive.key" \
  "https://repos.influxdata.com/debian" \
  "stable"
msg_ok "Set Up InfluxDB Repository"

msg_info "Installing InfluxDB"
$STD apt-get install -y influxdb2
msg_ok "Installed InfluxDB"

msg_info "Restricting InfluxDB to Localhost"
mkdir -p /etc/influxdb
cat <<'EOF' >/etc/influxdb/config.toml
http-bind-address = "127.0.0.1:8086"
EOF
systemctl enable -q influxdb
msg_ok "Restricted InfluxDB to Localhost"

msg_info "Creating Scrutiny User"
if ! id -u scrutiny >/dev/null 2>&1; then
  $STD adduser --system scrutiny --group --home /opt/scrutiny --no-create-home
fi
usermod -aG disk scrutiny
msg_ok "Created Scrutiny User"

msg_info "Creating Scrutiny Directories"
mkdir -p /opt/scrutiny/bin /opt/scrutiny/config /opt/scrutiny/web
msg_ok "Created Scrutiny Directories"

cat <<'EOF' >/usr/local/bin/scrutiny-install-binaries
#!/usr/bin/env bash
# Downloads the Scrutiny web binary, collector binary and frontend for a
# release version (without the leading "v") and installs them under
# /opt/scrutiny. Every file is checked against the SHA256 digest published
# with the GitHub release (falling back to the digests pinned for v0.10.0);
# a mismatch or a missing digest refuses the install.
set -euo pipefail

version="${1:?usage: scrutiny-install-binaries <version>}"
case "$version" in
v*) version="${version#v}" ;;
esac
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Scrutiny version: $version" >&2
  exit 1
}

case "$(uname -m)" in
x86_64 | amd64) arch="amd64" ;;
aarch64 | arm64) arch="arm64" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

web_bin="scrutiny-web-linux-${arch}"
collector_bin="scrutiny-collector-metrics-linux-${arch}"
frontend_tar="scrutiny-web-frontend.tar.gz"
base_url="https://github.com/AnalogJ/scrutiny/releases/download/v${version}"

expected_digest() {
  local name="$1" digest=""
  if [[ "$version" == "0.10.0" ]]; then
    case "$name" in
    scrutiny-web-linux-amd64) digest="aef180aa5187f77567d670310a7574a90d09cbda19b72540134eb32cd66bcdb0" ;;
    scrutiny-web-linux-arm64) digest="e066b818c1239c98f71a2d6354ef967011421ae1ef6e5d0f1ade2d45306a68c8" ;;
    scrutiny-collector-metrics-linux-amd64) digest="d1d5180b10b2c183670c931c38ae149544627a0525640664b754d3a0fc48a5ad" ;;
    scrutiny-collector-metrics-linux-arm64) digest="8b50d2bdbe67860e6c65549a58ac00640a864ed8453b2d085d4d1a71112c48f2" ;;
    scrutiny-web-frontend.tar.gz) digest="344fe65088295f07d9edbc94f278dd4b09912c65a8b8958532f273c25b772a56" ;;
    esac
  fi
  if [[ -z "$digest" ]]; then
    local release_json
    release_json="$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      "https://api.github.com/repos/AnalogJ/scrutiny/releases/tags/v${version}")"
    digest="$(printf '%s' "$release_json" | jq -r --arg name "$name" '
      (.assets // [])[] | select(.name == $name) | (.digest // "")
    ' | head -n 1)"
    digest="${digest#sha256:}"
  fi
  printf '%s' "$digest"
}

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

for asset in "$web_bin" "$collector_bin" "$frontend_tar"; do
  echo "Downloading ${asset} (v${version})"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    -o "${workdir}/${asset}" "${base_url}/${asset}"
  expected="$(expected_digest "$asset")"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || {
    echo "ERROR: no published SHA256 digest for ${asset}; refusing to install" >&2
    exit 1
  }
  printf '%s  %s\n' "$expected" "${workdir}/${asset}" | sha256sum -c -
done

mkdir -p /opt/scrutiny/bin /opt/scrutiny/web
install -m 755 "${workdir}/${web_bin}" /opt/scrutiny/bin/scrutiny-web
install -m 755 "${workdir}/${collector_bin}" /opt/scrutiny/bin/scrutiny-collector-metrics
rm -rf /opt/scrutiny/web.new
mkdir -p /opt/scrutiny/web.new
tar -xzf "${workdir}/${frontend_tar}" -C /opt/scrutiny/web.new
if [[ -d /opt/scrutiny/web.new/dist ]]; then
  cp -a /opt/scrutiny/web.new/dist/. /opt/scrutiny/web.new/
  rm -rf /opt/scrutiny/web.new/dist
fi
rm -rf /opt/scrutiny/web.old
if [[ -d /opt/scrutiny/web ]]; then
  mv /opt/scrutiny/web /opt/scrutiny/web.old
fi
mv /opt/scrutiny/web.new /opt/scrutiny/web
rm -rf /opt/scrutiny/web.old
echo "${version}" >/opt/scrutiny/.version
echo "${version}" >"${HOME:-/root}/.scrutiny"
echo "Installed Scrutiny v${version} (${arch})"
EOF
chmod +x /usr/local/bin/scrutiny-install-binaries

msg_info "Installing Scrutiny Binaries"
$STD /usr/local/bin/scrutiny-install-binaries 0.10.0
msg_ok "Installed Scrutiny Binaries"

msg_info "Configuring Scrutiny"
if [[ ! -f /opt/scrutiny/config/scrutiny.yaml ]]; then
  cat <<'EOF' >/opt/scrutiny/config/scrutiny.yaml
version: 1

web:
  listen:
    port: 8080
    host: 0.0.0.0
  database:
    location: /opt/scrutiny/config/scrutiny.db
  src:
    frontend:
      path: /opt/scrutiny/web
  influxdb:
    host: localhost
    port: 8086
EOF
fi
if [[ ! -f /opt/scrutiny/config/collector.yaml ]]; then
  cat <<'EOF' >/opt/scrutiny/config/collector.yaml
version: 1

host:
  id: ''
EOF
fi
chown -R scrutiny:scrutiny /opt/scrutiny
chmod 750 /opt/scrutiny/config
msg_ok "Configured Scrutiny"

msg_info "Creating Scrutiny Web Service"
cat <<'EOF' >/etc/systemd/system/scrutiny-web.service
[Unit]
Description=Scrutiny S.M.A.R.T monitoring web service
After=network-online.target influxdb.service
Wants=network-online.target influxdb.service

[Service]
Type=simple
User=scrutiny
Group=scrutiny
WorkingDirectory=/opt/scrutiny
ExecStart=/opt/scrutiny/bin/scrutiny-web start --config /opt/scrutiny/config/scrutiny.yaml
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/opt/scrutiny/config

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q scrutiny-web
msg_ok "Created Scrutiny Web Service"

msg_info "Creating Scrutiny Collector Service"
cat <<'EOF' >/etc/systemd/system/scrutiny-collector.service
[Unit]
Description=Scrutiny S.M.A.R.T metrics collector
After=network-online.target scrutiny-web.service
Wants=network-online.target

[Service]
Type=oneshot
User=scrutiny
Group=disk
ExecStart=/opt/scrutiny/bin/scrutiny-collector-metrics run --api-endpoint http://localhost:8080 --config /opt/scrutiny/config/collector.yaml
AmbientCapabilities=CAP_SYS_RAWIO
CapabilityBoundingSet=CAP_SYS_RAWIO
NoNewPrivileges=yes
KeyringMode=private
LockPersonality=yes
MemoryDenyWriteExecute=yes
ProtectSystem=strict
ProtectHome=yes
PrivateDevices=no
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
ProtectHostname=yes
ProtectKernelLogs=yes
RemoveIPC=yes
RestrictSUIDSGID=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
IPAddressDeny=any
IPAddressAllow=localhost

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q scrutiny-collector.service
msg_ok "Created Scrutiny Collector Service"

msg_info "Creating Scrutiny Collector Timer"
cat <<'EOF' >/etc/systemd/system/scrutiny-collector.timer
[Unit]
Description=Run the Scrutiny collector daily

[Timer]
OnCalendar=*-*-* 02:00:00
Persistent=true
RandomizedDelaySec=30
Unit=scrutiny-collector.service

[Install]
WantedBy=timers.target
EOF
systemctl enable -q --now scrutiny-collector.timer
msg_ok "Created Scrutiny Collector Timer"

msg_info "Starting Scrutiny Services"
systemctl start influxdb
systemctl start scrutiny-web
msg_info "Waiting for Scrutiny Web API"
web_ready=0
for _ in $(seq 1 30); do
  if (exec 3<>/dev/tcp/127.0.0.1/8080) 2>/dev/null; then
    web_ready=1
    break
  fi
  sleep 2
done
if [[ "$web_ready" != "1" ]]; then
  msg_error "Scrutiny Web API did not become ready on port 8080"
  exit 1
fi
systemctl start scrutiny-collector.service
msg_ok "Started Scrutiny Services"

motd_ssh
customize
cleanup_lxc
