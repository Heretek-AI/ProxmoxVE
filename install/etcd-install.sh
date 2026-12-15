#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://etcd.io/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

ETCD_VERSION="3.7.4"
ETCD_SHA256_AMD64="a0d47d07d081c12611fe69dc81a16ae8dd758401c0fe3a83d508823a1dac558e"
ETCD_SHA256_ARM64="3f5d12a3b4119141bd5bc80a0a895100d049d6c85a2c76b1bb767204a899024a"

case "$(uname -m)" in
x86_64)
  ETCD_ARCH="amd64"
  ETCD_SHA256="$ETCD_SHA256_AMD64"
  ;;
aarch64)
  ETCD_ARCH="arm64"
  ETCD_SHA256="$ETCD_SHA256_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

msg_info "Installing etcd ${ETCD_VERSION}"
ETCD_TARBALL="etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}.tar.gz"
ETCD_URL="https://github.com/etcd-io/etcd/releases/download/v${ETCD_VERSION}/${ETCD_TARBALL}"
ETCD_TMP="$(mktemp -d)"
$STD curl -fsSL -o "${ETCD_TMP}/${ETCD_TARBALL}" "$ETCD_URL"
if ! echo "${ETCD_SHA256}  ${ETCD_TMP}/${ETCD_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for ${ETCD_TARBALL}"
  exit 1
fi
mkdir -p /opt/etcd
$STD tar -xzf "${ETCD_TMP}/${ETCD_TARBALL}" -C /opt/etcd --strip-components=1 \
  "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcd" \
  "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcdctl" \
  "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcdutl"
rm -rf "$ETCD_TMP"
ln -sf /opt/etcd/etcd /usr/local/bin/etcd
ln -sf /opt/etcd/etcdctl /usr/local/bin/etcdctl
ln -sf /opt/etcd/etcdutl /usr/local/bin/etcdutl
msg_ok "Installed etcd ${ETCD_VERSION}"

msg_info "Creating etcd User and Data Directory"
if ! id etcd >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin etcd
fi
mkdir -p /var/lib/etcd
chown etcd:etcd /var/lib/etcd /opt/etcd
chmod 750 /var/lib/etcd
msg_ok "Created etcd User and Data Directory"

ETCD_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' || true)"
if [[ -z "$ETCD_IP" ]]; then
  ETCD_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
fi
if [[ -z "$ETCD_IP" ]]; then
  ETCD_IP="127.0.0.1"
fi

msg_info "Creating etcd Service"
cat <<EOF >/etc/systemd/system/etcd.service
[Unit]
Description=etcd distributed key-value store
Documentation=https://etcd.io/docs/
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=etcd
Group=etcd
ExecStart=/opt/etcd/etcd \\
    --name=default \\
    --data-dir=/var/lib/etcd \\
    --listen-peer-urls=http://0.0.0.0:2380 \\
    --listen-client-urls=http://0.0.0.0:2379 \\
    --advertise-client-urls=http://${ETCD_IP}:2379 \\
    --initial-advertise-peer-urls=http://${ETCD_IP}:2380 \\
    --initial-cluster=default=http://${ETCD_IP}:2380 \\
    --initial-cluster-token=etcd-cluster \\
    --initial-cluster-state=new
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/var/lib/etcd

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now etcd
msg_ok "Created etcd Service"

msg_info "Waiting for etcd to become healthy"
ETCD_HEALTHY=""
for _ in $(seq 1 30); do
  if curl -fsS "http://${ETCD_IP}:2379/health" >/dev/null 2>&1; then
    ETCD_HEALTHY="yes"
    break
  fi
  sleep 1
done
if [[ -n "$ETCD_HEALTHY" ]]; then
  msg_ok "etcd is healthy on http://${ETCD_IP}:2379"
else
  msg_error "etcd did not become healthy within 30 seconds. Check: journalctl -u etcd"
  exit 1
fi

motd_ssh
customize
cleanup_lxc
