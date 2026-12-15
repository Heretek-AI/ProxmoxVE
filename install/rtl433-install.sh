#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/merbanan/rtl_433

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
  librtlsdr0 \
  libssl3 \
  libusb-1.0-0 \
  unzip
msg_ok "Installed Dependencies"

# Pinned upstream release. The SHA-256 below is the digest GitHub publishes
# for the release asset (verified live against the 25.12 release); the
# download is checked against it before anything is extracted or run.
# Never pipe a release script straight into a shell.
RTL433_VERSION="25.12"
RTL433_SHA256_AMD64="db590bcfc5600b75dfbb06953a081ca2fbf5cc709f0b7aaa3e11129caf97c84b"
RTL433_SHA256_ARM64="e653af3925d705a5d90efb2b9cdc29dae14986c6e2170f6a654c5e4f6b2bf141"
RTL433_MQTT_BROKER="${var_mqtt_broker:-mqtt://127.0.0.1:1883}"

case "$(arch_resolve "amd64" "arm64")" in
amd64)
  RTL433_SHA256="${RTL433_SHA256_AMD64}"
  RTL433_ARCH="amd64"
  ;;
arm64)
  RTL433_SHA256="${RTL433_SHA256_ARM64}"
  RTL433_ARCH="arm64"
  ;;
esac

msg_info "Installing RTL433 v${RTL433_VERSION}"
RTL433_WORKDIR="$(mktemp -d)"
trap 'rm -rf "${RTL433_WORKDIR:-}"' EXIT
RTL433_ASSET="rtl_433-rtlsdr-openssl3-Linux-${RTL433_ARCH}-${RTL433_VERSION}.zip"
RTL433_URL="https://github.com/merbanan/rtl_433/releases/download/${RTL433_VERSION}/${RTL433_ASSET}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "${RTL433_URL}" -o "${RTL433_WORKDIR}/${RTL433_ASSET}"
echo "${RTL433_SHA256}  ${RTL433_WORKDIR}/${RTL433_ASSET}" | sha256sum -c --quiet - || {
  msg_error "The RTL433 release does not match its pinned SHA-256"
  rm -rf "${RTL433_WORKDIR}"
  exit 1
}

mkdir -p /opt/rtl433
$STD unzip -q -o "${RTL433_WORKDIR}/${RTL433_ASSET}" -d /opt/rtl433
if [[ ! -x /opt/rtl433/rtl_433 ]]; then
  msg_error "Unpacked archive contains no rtl_433 binary at /opt/rtl433/rtl_433"
  exit 1
fi
# The upstream Linux binary links against librtlsdr.so.2 (built on Ubuntu
# 24.04 against a newer librtlsdr); Debian 13 ships SONAME librtlsdr.so.0
# with the identical symbol set (verified: all 21 rtlsdr_* symbols the
# binary imports are exported by Debian's librtlsdr.so.2.0.1). Rewrite the
# DT_NEEDED entry in place - same byte length, so no ELF layout change.
sed -i 's/librtlsdr\.so\.2/librtlsdr.so.0/' /opt/rtl433/rtl_433
chmod +x /opt/rtl433/rtl_433
if ! /opt/rtl433/rtl_433 -V >/dev/null 2>&1; then
  msg_error "Installed rtl_433 binary does not run (library mismatch?)"
  exit 1
fi
rm -rf "${RTL433_WORKDIR}"
trap - EXIT
printf '%s\n' "${RTL433_VERSION}" >"$HOME/.rtl433"
msg_ok "Installed RTL433 v${RTL433_VERSION}"

msg_info "Creating Configuration"
cat <<EOF >/opt/rtl433/rtl_433.conf
# rtl_433 configuration - edit and restart the service to apply.
# See https://github.com/merbanan/rtl_433/blob/master/docs/BUILDING.md and
# run 'rtl_433 -h' for every option. Lines are "keyword argument".
# (Do not embed command output here: this heredoc must not execute
# rtl_433, which is not on PATH during install.)

# Receive frequency (default 433.92M). Add more -f lines to hop bands.
frequency 433.92M

# Publish decoded events as JSON to MQTT (default broker: localhost).
# Format: output mqtt://host[:port][,user=...,pass=...,retain=...]
# Authentication can also come from the MQTT_USERNAME / MQTT_PASSWORD
# environment variables in the systemd unit below.
output ${RTL433_MQTT_BROKER}

# Also print decoded events as JSON to stdout/the journal
# (journalctl -u rtl433 -f), and diagnostic log records to stderr.
# NOTE: 'output log' alone prints diagnostics only - it drops decoded
# sensor events, so the JSON event output above is what makes decoded
# events visible in the journal.
output json
output log
EOF
msg_ok "Created Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/rtl433.service
[Unit]
Description=RTL433 SDR Receiver
Documentation=https://github.com/merbanan/rtl_433
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/rtl433/rtl_433 -c /opt/rtl433/rtl_433.conf
Restart=on-failure
RestartSec=5
SyslogIdentifier=rtl433
# Uncomment and set if your MQTT broker needs authentication:
#Environment=MQTT_USERNAME=user
#Environment=MQTT_PASSWORD=secret
NoNewPrivileges=yes
PrivateDevices=no
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/opt/rtl433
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
$STD systemctl enable -q rtl433
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
