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
  # Fall back to the first IPv4 address hostname reports; never take an
  # unbracketed IPv6 address, which the IPv4 listeners below cannot serve.
  ETCD_IP="$(hostname -I 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1 || true)"
fi
if [[ -z "$ETCD_IP" ]]; then
  msg_error "etcd requires an IPv4 address (the service binds IPv4 listeners on ports 2379/2380); no IPv4 address found. IPv6-only containers are not supported by this installer."
  exit 1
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
ETCD_HEALTH_DEADLINE=$((SECONDS + 30))
while ((SECONDS < ETCD_HEALTH_DEADLINE)); do
  ETCD_TIME_LEFT=$((ETCD_HEALTH_DEADLINE - SECONDS))
  # SECONDS may have advanced past the deadline since the loop guard;
  # a non-positive budget must stop the loop - curl --max-time 0 would
  # disable the transfer timeout and block past the 30s deadline.
  if ((ETCD_TIME_LEFT <= 0)); then
    break
  fi
  ETCD_CURL_MAX_TIME="${ETCD_TIME_LEFT}"
  if ((ETCD_CURL_MAX_TIME > 5)); then
    ETCD_CURL_MAX_TIME=5
  fi
  # Probe via loopback: the service binds 0.0.0.0:2379 (see the unit
  # above), so 127.0.0.1 reaches the same listener inside this container.
  if curl -fsS --connect-timeout 2 --max-time "${ETCD_CURL_MAX_TIME}" "http://127.0.0.1:2379/health" >/dev/null 2>&1; then
    ETCD_HEALTHY="yes"
    break
  fi
  ETCD_TIME_LEFT=$((ETCD_HEALTH_DEADLINE - SECONDS))
  if ((ETCD_TIME_LEFT > 1)); then
    ETCD_TIME_LEFT=1
  fi
  if ((ETCD_TIME_LEFT > 0)); then
    sleep "${ETCD_TIME_LEFT}"
  fi
done
if [[ -n "$ETCD_HEALTHY" ]]; then
  msg_ok "etcd is healthy on ${ETCD_IP}:2379"
else
  msg_error "etcd did not become healthy within 30 seconds. Check: journalctl -u etcd"
  exit 1
fi

motd_ssh
customize
# customize() writes /usr/bin/update with a fixed upstream
# (community-scripts) URL. Point this fork's containers at the
# Heretek-AI ct/etcd.sh instead, so 'update' runs this PR's staged,
# verified update/rollback logic rather than upstream's.
# shellcheck disable=SC2016 # single quotes: content is literal for /usr/bin/update
printf '%s\n' 'set -a; [ -f /etc/profile.d/90-http-proxy.sh ] && . /etc/profile.d/90-http-proxy.sh; set +a; bash -c "$(curl -fsSL https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main/ct/etcd.sh)"' >/usr/bin/update
chmod +x /usr/bin/update
cleanup_lxc
