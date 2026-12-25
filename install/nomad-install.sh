#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.nomadproject.io/ | Github: https://github.com/hashicorp/nomad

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
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating Nomad User"
id nomad >/dev/null 2>&1 || useradd --system --no-create-home --home-dir=/var/lib/nomad --shell /usr/sbin/nologin nomad
msg_ok "Created Nomad User"

# Pinned to the live-verified v2.1.1 release (2026-10-29). Nomad publishes
# zips only on releases.hashicorp.com (the GitHub release has no assets),
# so those URLs are used directly and the zip is checked against both the
# release SHA256SUMS file and the pinned hashes below.
# update_script() moves the container to the latest upstream release.
NOMAD_VERSION="2.1.1"
ARCH="$(arch_resolve)"
case "$ARCH" in
amd64)
  EXPECTED_SHA="073084f7690fdaea756ff1eff8b669b25c3a6c17778f19ae0c47606973ed3f39"
  ;;
arm64)
  EXPECTED_SHA="ed7222af2f9b924262a8c4e053688ad9e7a7c82fa9485d6d147261072b3b8d50"
  ;;
*)
  msg_error "Unsupported architecture: ${ARCH} (supported: amd64, arm64)"
  exit 1
  ;;
esac
ZIP_NAME="nomad_${NOMAD_VERSION}_linux_${ARCH}.zip"
DOWNLOAD_DIR="$(mktemp -d)" || {
  msg_error "Could not create a temporary directory; aborting install"
  exit 1
}

msg_info "Installing Nomad ${NOMAD_VERSION}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${DOWNLOAD_DIR}/${ZIP_NAME}" "https://releases.hashicorp.com/nomad/${NOMAD_VERSION}/${ZIP_NAME}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${DOWNLOAD_DIR}/nomad_SHA256SUMS" "https://releases.hashicorp.com/nomad/${NOMAD_VERSION}/nomad_${NOMAD_VERSION}_SHA256SUMS"
SUMS_SHA="$(grep " ${ZIP_NAME}\$" "${DOWNLOAD_DIR}/nomad_SHA256SUMS" | awk '{print $1}')"
ACTUAL_SHA="$(sha256sum "${DOWNLOAD_DIR}/${ZIP_NAME}" | awk '{print $1}')"
if [[ -z "${SUMS_SHA}" || "${SUMS_SHA}" != "${EXPECTED_SHA}" || "${ACTUAL_SHA}" != "${EXPECTED_SHA}" ]]; then
  msg_error "Checksum mismatch for Nomad package; aborting install"
  rm -rf "$DOWNLOAD_DIR"
  exit 1
fi
$STD unzip -o -q "${DOWNLOAD_DIR}/${ZIP_NAME}" nomad -d "${DOWNLOAD_DIR}"
if [[ ! -x "${DOWNLOAD_DIR}/nomad" ]]; then
  msg_error "Downloaded Nomad package contains no nomad binary; aborting install"
  rm -rf "$DOWNLOAD_DIR"
  exit 1
fi
$STD install -m 0755 "${DOWNLOAD_DIR}/nomad" /usr/local/bin/nomad
rm -rf "$DOWNLOAD_DIR"
msg_ok "Installed Nomad ${NOMAD_VERSION}"

msg_info "Creating Nomad Configuration"
mkdir -p /etc/nomad.d /var/lib/nomad
# Production-shaped single server (control plane) config — deliberately
# NOT Nomad's ephemeral `-dev` mode. bootstrap_expect=1 forms a one-node
# cluster with persistent Raft state in data_dir; that is a single point
# of failure, not HA. For HA run three server nodes with
# bootstrap_expect=3 and a server_join block on each. No client block:
# workload clients run as root on separate hosts (the exec/raw_exec
# drivers must run as root and raw_exec is disabled by default, so a
# client on this non-root server node would register ready with no
# usable drivers).
cat <<'EOF' >/etc/nomad.d/nomad.hcl
data_dir  = "/var/lib/nomad"
bind_addr = "0.0.0.0"
datacenter = "dc1"

server {
  enabled          = true
  bootstrap_expect = 1
}

ui {
  enabled = true
}
EOF
chown -R nomad:nomad /var/lib/nomad
chmod 0750 /var/lib/nomad
# The service runs as nomad:nomad, so the config directory itself must
# let that group traverse it — root:nomad 0750, config root:nomad 0640.
chown root:nomad /etc/nomad.d
chmod 0750 /etc/nomad.d
chown root:nomad /etc/nomad.d/nomad.hcl
chmod 0640 /etc/nomad.d/nomad.hcl
msg_ok "Created Nomad Configuration"

msg_info "Creating Service"
# Type=notify, matching HashiCorp's shipped unit: the agent sends
# READY=1 via sd_notify only after startup completes (listeners bound,
# Raft leader established), so `systemctl start` does not return —
# and is-active does not report active — for a half-initialized agent.
cat <<'EOF' >/etc/systemd/system/nomad.service
[Unit]
Description=HashiCorp Nomad
Documentation=https://developer.hashicorp.com/nomad/docs
Wants=network-online.target
After=network-online.target

[Service]
User=nomad
Group=nomad
Type=notify
NoNewPrivileges=true
PrivateTmp=true
ExecStart=/usr/local/bin/nomad agent -config=/etc/nomad.d/nomad.hcl
ExecReload=/bin/kill -HUP $MAINPID
ExecStop=/bin/kill $MAINPID
KillMode=process
KillSignal=SIGINT
LimitNOFILE=65536
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable -q --now nomad
# Even with Type=notify, confirm real readiness over HTTP before
# reporting success: a leader must answer /v1/status/leader. A fresh
# single server observed takes several seconds to elect itself.
nomad_ready() {
  systemctl is-active --quiet nomad && curl -fsS --max-time 2 http://127.0.0.1:4646/v1/status/leader >/dev/null 2>&1
}
for _ in $(seq 1 30); do
  nomad_ready && break
  sleep 1
done
if ! nomad_ready; then
  msg_error "Nomad failed to start; check: journalctl -u nomad"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
