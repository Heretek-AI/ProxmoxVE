#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theotherp/nzbhydra2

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
  python3 \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating NZBHydra2 User"
if ! id nzbhydra2 &>/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin nzbhydra2
fi
msg_ok "Created NZBHydra2 User"

msg_info "Installing NZBHydra2"
mkdir -p /opt/nzbhydra2/data

asset_arch=""
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) asset_arch="amd64" ;;
arm64 | aarch64) asset_arch="arm64" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

# Upstream publishes per-arch ZIPs (nzbhydra2-<version>-<arch>-linux.zip)
# without checksums, so the download relies on HTTPS from GitHub Releases.
# Both the amd64 and arm64 ZIPs ship a native GraalVM "core" binary and
# need no Java (verified against the v9.5.0 assets). The generic JAR
# under lib/ is a separate *-generic.zip asset this installer does not
# fetch; the lib/*.jar + Java 17 fallback below only covers a payload
# that has no native binary.
fetch_and_deploy_gh_release "nzbhydra2" "theotherp/nzbhydra2" "prebuild" "latest" "/opt/nzbhydra2" "nzbhydra2-*-${asset_arch}-linux.zip"

if [[ ! -f /opt/nzbhydra2/nzbhydra2wrapperPy3.py ]]; then
  msg_error "Downloaded NZBHydra2 payload has no Python wrapper"
  exit 1
fi
if [[ -f /opt/nzbhydra2/core ]]; then
  chmod 755 /opt/nzbhydra2/core
  if ! /opt/nzbhydra2/core --version >/dev/null 2>&1; then
    msg_error "Downloaded NZBHydra2 binary does not run on this system"
    exit 1
  fi
else
  # Generic payload (separate *-generic.zip): wrapper runs lib/*.jar via Java 17.
  JAVA_VERSION="17" setup_java
  if [[ -z "$(find /opt/nzbhydra2/lib -maxdepth 1 -name '*.jar' -print -quit 2>/dev/null)" ]]; then
    msg_error "Downloaded NZBHydra2 payload has no lib JAR"
    exit 1
  fi
fi
chmod 755 /opt/nzbhydra2/nzbhydra2wrapperPy3.py
msg_ok "Installed NZBHydra2"

msg_info "Setting Permissions"
chown -R nzbhydra2:nzbhydra2 /opt/nzbhydra2
chmod 750 /opt/nzbhydra2 /opt/nzbhydra2/data
msg_ok "Set Permissions"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/nzbhydra2.service
[Unit]
Description=NZBHydra 2 (Usenet/Newznab meta search)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nzbhydra2
Group=nzbhydra2
WorkingDirectory=/opt/nzbhydra2
ExecStart=/usr/bin/python3 /opt/nzbhydra2/nzbhydra2wrapperPy3.py --nobrowser --datafolder /opt/nzbhydra2/data
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/opt/nzbhydra2

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
systemctl enable -q --now nzbhydra2
if ! systemctl is-active --quiet nzbhydra2; then
  msg_error "NZBHydra2 failed to start; check: journalctl -u nzbhydra2"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
