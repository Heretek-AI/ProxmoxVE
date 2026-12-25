#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dongdongbh/Mindwtr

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
  git \
  jq \
  openssl \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating Mindwtr Cloud Updater"
cat <<'EOF' >/usr/local/bin/mindwtr-cloud-update
#!/usr/bin/env bash
# Installs or updates the Mindwtr Cloud sync server (apps/cloud in the
# dongdongbh/Mindwtr monorepo). The official release assets (.deb, .AppImage,
# .rpm) are the Tauri desktop app, so - exactly like upstream's own Docker
# build stage - the server is built from the release source tarball with Bun
# (pinned upstream runtime, .bun-version 1.4.5) into a single server.js bundle
# and run under systemd on port 8787.
# Usage: mindwtr-cloud-update [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../download/<tag>/...) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/dongdongbh/Mindwtr/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/dongdongbh/Mindwtr/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Mindwtr release tag: ${tag}" >&2
  exit 1
}

app_dir="/opt/mindwtr-cloud"
bun_bin="${app_dir}/bun"
bun_version="1.4.5"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

ensure_bun() {
  if [[ -x "${bun_bin}" ]]; then
    return 0
  fi
  case "$(uname -m)" in
  x86_64 | amd64)
    asset="bun-linux-x64.zip"
    pinned_digest="94559b3b528995a49452f9f2404cec74f2efd7d06e0a000a8cd214b02c3666eb"
    ;;
  aarch64 | arm64)
    asset="bun-linux-aarch64.zip"
    pinned_digest="18656a3bf0ea5641f5796ae4213b75255579a70a0fded2f337933785568cdf84"
    ;;
  *)
    echo "ERROR: unsupported architecture for Bun runtime: $(uname -m)" >&2
    exit 1
    ;;
  esac

  # Upstream publishes sha256 digests in the release asset metadata. Resolve
  # and require one before downloading; fall back to the digest pinned for
  # bun-v${bun_version} above when the API is rate-limited, since that
  # version is fixed here and the pin is exact.
  expected="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/oven-sh/bun/releases/tags/bun-v${bun_version}" 2>/dev/null |
    jq -r --arg asset "${asset}" \
    '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
  expected="${expected#sha256:}"
  if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ ]]; then
    expected="${pinned_digest}"
  fi

  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    "https://github.com/oven-sh/bun/releases/download/bun-v${bun_version}/${asset}" \
    -o "${tmpdir}/${asset}"
  echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
    echo "ERROR: SHA-256 verification failed for ${asset}" >&2
    exit 1
  }

  unzip -q "${tmpdir}/${asset}" -d "${tmpdir}/bunpkg"
  mkdir -p "${app_dir}"
  install -m 0755 "${tmpdir}/bunpkg/${asset%.zip}/bun" "${bun_bin}"
}

ensure_bun

msg="Downloading Mindwtr ${tag} source"
echo "${msg}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "https://github.com/dongdongbh/Mindwtr/archive/refs/tags/${tag}.tar.gz" \
  -o "${tmpdir}/mindwtr.tar.gz"

tar -xzf "${tmpdir}/mindwtr.tar.gz" -C "${tmpdir}"
src_dir="$(find "${tmpdir}" -mindepth 1 -maxdepth 1 -type d -name 'Mindwtr-*' | head -n 1)"
[[ -n "${src_dir}" && -f "${src_dir}/apps/cloud/src/server.ts" ]] || {
  echo "ERROR: apps/cloud server sources missing from Mindwtr ${tag} tarball" >&2
  exit 1
}

# Same filtered production install + single-file bundle as upstream's
# docker/cloud/Dockerfile build stage.
echo "Building Mindwtr Cloud server (apps/cloud) from source"
cd "${src_dir}"
"${bun_bin}" install --frozen-lockfile --ignore-scripts --no-optional --production \
  --filter mindwtr-cloud --filter @mindwtr/core
"${bun_bin}" build apps/cloud/src/server.ts --target bun --outfile "${tmpdir}/server.js.new"
[[ -s "${tmpdir}/server.js.new" ]] || {
  echo "ERROR: built server.js is missing or empty" >&2
  exit 1
}

# Download, verification of the runtime, extraction and the build are
# complete and the running service is untouched until here. Stop it only
# for the file swap, and restart it on any failure after the stop (EXIT
# trap) so a failed update leaves the previous bundle serving instead of
# a stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start mindwtr-cloud 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

mkdir -p "${app_dir}"
install -m 0644 "${tmpdir}/server.js.new" "${app_dir}/.server.js.new"
if systemctl is-active --quiet mindwtr-cloud 2>/dev/null; then
  service_stopped=1
  systemctl stop mindwtr-cloud
fi
mv "${app_dir}/.server.js.new" "${app_dir}/server.js"
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start mindwtr-cloud
  service_stopped=0
fi

# Record the installed release only now that the new bundle is in place:
# /opt/mindwtr-cloud/VERSION is the install guard, ~/.mindwtr-cloud is the
# version file check_for_gh_release compares against upstream releases.
printf '%s\n' "${tag#v}" >"${app_dir}/VERSION"
printf '%s\n' "${tag}" >"${HOME:-/root}/.mindwtr-cloud"
echo "Installed Mindwtr Cloud server ${tag}"
EOF
chmod +x /usr/local/bin/mindwtr-cloud-update
msg_ok "Created Mindwtr Cloud Updater"

msg_info "Installing Mindwtr Cloud Server"
$STD /usr/local/bin/mindwtr-cloud-update "${var_mindwtr_cloud_version:-latest}"
msg_ok "Installed Mindwtr Cloud Server"

msg_info "Creating Mindwtr Cloud User"
if ! id mindwtr-cloud >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/mindwtr-cloud --shell /usr/sbin/nologin mindwtr-cloud
fi
mkdir -p /var/lib/mindwtr-cloud/data /etc/mindwtr-cloud
chown mindwtr-cloud:mindwtr-cloud /var/lib/mindwtr-cloud /var/lib/mindwtr-cloud/data
chmod 0750 /var/lib/mindwtr-cloud /var/lib/mindwtr-cloud/data
chmod 0750 /etc/mindwtr-cloud
msg_ok "Created Mindwtr Cloud User"

msg_info "Creating Server Config"
# The cloud server refuses to start without an auth token (20-512 chars).
# Generate one random token for this install and store it only in the
# mode-0600 env file inside the container; it is never committed.
MINDWTR_TOKEN_VALUE="$(openssl rand -hex 32)"
(
  umask 077
  cat <<EOF >/etc/mindwtr-cloud/mindwtr-cloud.env
NODE_ENV=production
MINDWTR_CLOUD_AUTH_TOKENS=${MINDWTR_TOKEN_VALUE}
MINDWTR_CLOUD_CORS_ORIGIN=http://${LOCAL_IP}:8787
MINDWTR_CLOUD_DATA_DIR=/var/lib/mindwtr-cloud/data
MINDWTR_CLOUD_TRUST_PROXY_HEADERS=false
EOF
)
chmod 0600 /etc/mindwtr-cloud/mindwtr-cloud.env
msg_ok "Created Server Config"
echo -e "${INFO}${YW} Mindwtr Cloud sync token (use it in Mindwtr Settings > Sync > Self-Hosted):${CL}"
echo -e "${TAB}${BGN}${MINDWTR_TOKEN_VALUE}${CL}"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/mindwtr-cloud.service
[Unit]
Description=Mindwtr Cloud Sync Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=mindwtr-cloud
Group=mindwtr-cloud
EnvironmentFile=/etc/mindwtr-cloud/mindwtr-cloud.env
Environment=HOME=/var/lib/mindwtr-cloud
ExecStart=/opt/mindwtr-cloud/bun /opt/mindwtr-cloud/server.js --host 0.0.0.0 --port 8787
WorkingDirectory=/var/lib/mindwtr-cloud
Restart=on-failure
RestartSec=5
ReadWritePaths=/var/lib/mindwtr-cloud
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

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now mindwtr-cloud
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
