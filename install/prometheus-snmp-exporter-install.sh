#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://prometheus.io/ | Github: https://github.com/prometheus/snmp_exporter

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

msg_info "Creating Prometheus User"
id prometheus >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin prometheus
msg_ok "Created Prometheus User"

# Pinned to the live-verified v0.31.0 release assets (linux-amd64/arm64)
# with upstream sha256sums.txt verification; update_script() moves the
# container to the latest upstream release. Override with
# SNMP_EXPORTER_VERSION=X.Y.Z.
SNMP_EXPORTER_VERSION="${SNMP_EXPORTER_VERSION:-0.31.0}"
[[ "$SNMP_EXPORTER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Invalid SNMP Exporter version (got: '${SNMP_EXPORTER_VERSION}')"
  exit 1
}
SNMP_EXPORTER_REPO="https://github.com/prometheus/snmp_exporter/releases/download/v${SNMP_EXPORTER_VERSION}"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) SNMP_EXPORTER_ARCH="linux-amd64" ;;
arm64 | aarch64) SNMP_EXPORTER_ARCH="linux-arm64" ;;
*)
  msg_error "Unsupported architecture for SNMP Exporter: $(uname -m)"
  exit 1
  ;;
esac
SNMP_EXPORTER_TARBALL="snmp_exporter-${SNMP_EXPORTER_VERSION}.${SNMP_EXPORTER_ARCH}.tar.gz"

msg_info "Downloading and Verifying SNMP Exporter ${SNMP_EXPORTER_VERSION}"
SNMP_EXPORTER_TMP="$(mktemp -d)"
# catch_errors already installed on_exit as the EXIT trap (it writes
# the completion/failure markers the host waits for). Chain the
# temp-dir cleanup with on_exit instead of replacing it, preserving
# the exit status on_exit reads (pattern: install/convex-install.sh).
snmp_exporter_install_exit() {
  local rc=$?
  set +e
  rm -rf "${SNMP_EXPORTER_TMP}"
  (exit "${rc}")
  on_exit
}
trap snmp_exporter_install_exit EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${SNMP_EXPORTER_REPO}/${SNMP_EXPORTER_TARBALL}" \
  -o "${SNMP_EXPORTER_TMP}/${SNMP_EXPORTER_TARBALL}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${SNMP_EXPORTER_REPO}/sha256sums.txt" \
  -o "${SNMP_EXPORTER_TMP}/sha256sums.txt"
grep " ${SNMP_EXPORTER_TARBALL}\$" "${SNMP_EXPORTER_TMP}/sha256sums.txt" \
  >"${SNMP_EXPORTER_TMP}/expected.sha256"
[[ -s "${SNMP_EXPORTER_TMP}/expected.sha256" ]] || {
  msg_error "No checksum entry found for ${SNMP_EXPORTER_TARBALL} in upstream sha256sums.txt"
  exit 1
}
(cd "${SNMP_EXPORTER_TMP}" && sha256sum -c "expected.sha256" >/dev/null) || {
  msg_error "SHA256 verification failed for ${SNMP_EXPORTER_TARBALL}; refusing to install"
  exit 1
}
msg_ok "Verified SNMP Exporter package checksum"

msg_info "Installing SNMP Exporter"
mkdir -p /opt/prometheus-snmp-exporter
tar -xzf "${SNMP_EXPORTER_TMP}/${SNMP_EXPORTER_TARBALL}" -C /opt/prometheus-snmp-exporter --strip-components=1
chmod 0755 /opt/prometheus-snmp-exporter/snmp_exporter
msg_ok "Installed SNMP Exporter"

msg_info "Writing Configuration"
# Seed the operator config from the tarball's default snmp.yml (upstream
# generator output for the built-in modules). Replace it with output
# from the snmp_generator tool (same upstream repo: generator.yml ->
# snmp.yml) for your devices, then restart the service. Generated
# configs can embed SNMP credentials, so keep the file group-readable
# only and owned by the prometheus user.
mkdir -p /etc/prometheus-snmp-exporter
chown prometheus:prometheus /etc/prometheus-snmp-exporter
chmod 0750 /etc/prometheus-snmp-exporter
if [[ ! -f /etc/prometheus-snmp-exporter/snmp.yml ]]; then
  install -o prometheus -g prometheus -m 0640 \
    /opt/prometheus-snmp-exporter/snmp.yml /etc/prometheus-snmp-exporter/snmp.yml
fi
/opt/prometheus-snmp-exporter/snmp_exporter --dry-run \
  --config.file=/etc/prometheus-snmp-exporter/snmp.yml >/dev/null 2>&1 || {
    msg_error "SNMP Exporter config /etc/prometheus-snmp-exporter/snmp.yml failed validation (--dry-run)"
    exit 1
  }
msg_ok "Wrote configuration to /etc/prometheus-snmp-exporter/snmp.yml (0640)"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/prometheus-snmp-exporter.service
[Unit]
Description=Prometheus SNMP Exporter
Wants=network-online.target
After=network-online.target

[Service]
User=prometheus
Group=prometheus
Type=simple
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ExecStart=/opt/prometheus-snmp-exporter/snmp_exporter \
    --config.file=/etc/prometheus-snmp-exporter/snmp.yml \
    --web.listen-address=0.0.0.0:9116
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now prometheus-snmp-exporter
msg_ok "Created Service"

msg_info "Waiting for SNMP Exporter"
# Bounded poll (~30s budget); each request is capped at 2s so a socket
# that accepts but never answers cannot hang the install.
snmp_ready=0
snmp_deadline=$((SECONDS + 30))
while ((SECONDS < snmp_deadline)); do
  if curl -fs --connect-timeout 2 --max-time 2 http://127.0.0.1:9116/ >/dev/null 2>&1; then
    snmp_ready=1
    break
  fi
  sleep 1
done
if [[ "$snmp_ready" != "1" ]]; then
  msg_error "SNMP Exporter did not become ready on port 9116 within ~30 seconds; check: journalctl -u prometheus-snmp-exporter"
  exit 1
fi
# Record the installed version for check_for_gh_release
# (misc/tools.func reads $HOME/.prometheus-snmp-exporter); written only
# after the service is verified ready.
printf '%s\n' "${SNMP_EXPORTER_VERSION}" >"$HOME/.prometheus-snmp-exporter"
msg_ok "SNMP Exporter Is Responding"

motd_ssh
customize
cleanup_lxc
