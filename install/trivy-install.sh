#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/aquasecurity/trivy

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
  jq
msg_ok "Installed Dependencies"

# Trivy is a CLI scanner: the upstream release tarball carries a single
# static binary plus contrib templates. The install is pinned to 0.77.0
# and verified against the SHA-256 in the release checksums file.
TRIVY_VERSION="0.77.0"
TRIVY_CACHE_DIR="/var/cache/trivy"

cat <<'EOF' >/usr/local/bin/trivy-update
#!/usr/bin/env bash
# Downloads a Trivy release tarball, verifies it against the release
# checksums file, and installs the binary to /usr/local/bin/trivy.
set -euo pipefail
tag="${1:?usage: trivy-update <tag>}"
version="${tag#v}"
arch="$(dpkg --print-architecture)"
case "$arch" in
amd64) asset="Linux-64bit" ;;
arm64) asset="Linux-ARM64" ;;
armhf) asset="Linux-ARM" ;;
*)
  echo "Unsupported architecture: ${arch}" >&2
  exit 1
  ;;
esac
base="https://github.com/aquasecurity/trivy/releases/download/v${version}"
tarball="trivy_${version}_${asset}.tar.gz"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --max-time 600 \
  "${base}/${tarball}" -o "${tmp}/${tarball}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --max-time 60 \
  "${base}/trivy_${version}_checksums.txt" -o "${tmp}/checksums.txt"
grep "  ${tarball}$" "${tmp}/checksums.txt" >"${tmp}/expected.sha256"
[[ -s "${tmp}/expected.sha256" ]] || {
  echo "No checksum found for ${tarball} in trivy_${version}_checksums.txt" >&2
  exit 1
}
(cd "${tmp}" && sha256sum -c --quiet expected.sha256) || {
  echo "${tarball} does not match its SHA-256" >&2
  exit 1
}
tar -xzf "${tmp}/${tarball}" -C "${tmp}" trivy
install -m 0755 "${tmp}/trivy" /usr/local/bin/trivy
# Version marker read by check_for_gh_release ("trivy-version" slug in
# ct/trivy.sh). It must not be $HOME/.trivy: Trivy expects
# $HOME/.trivy/modules to be a directory and fails init ("not a
# directory") when a regular file sits there, breaking every scan.
if [[ -n "${HOME:-}" ]]; then
  printf '%s\n' "${version}" >"${HOME}/.trivy-version"
  # Remove the broken marker written by earlier installer versions.
  if [[ -f "${HOME}/.trivy" ]]; then
    rm -f "${HOME}/.trivy"
  fi
fi
EOF
chmod +x /usr/local/bin/trivy-update

msg_info "Installing Trivy ${TRIVY_VERSION}"
$STD /usr/local/bin/trivy-update "v${TRIVY_VERSION}"
msg_ok "Installed Trivy ${TRIVY_VERSION}"

msg_info "Configuring Trivy"
# Cache for the optional server unit only; plain CLI scans default to
# the per-user cache (~/.cache/trivy) unless --cache-dir or
# TRIVY_CACHE_DIR points them here.
mkdir -p "${TRIVY_CACHE_DIR}" /etc/trivy
msg_ok "Configured Trivy"

# Optional client/server mode. The unit is installed but not enabled:
# Trivy is a CLI by default, and server mode serves plain HTTP, so it
# stays opt-in (see the catalog notes). It binds loopback only and uses
# the shared cache below; widen --listen only behind a token and a
# TLS-terminating proxy.
msg_info "Creating Trivy Server Service"
cat <<EOF >/etc/systemd/system/trivy-server.service
[Unit]
Description=Trivy vulnerability scanner server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment="TRIVY_CACHE_DIR=${TRIVY_CACHE_DIR}"
ExecStart=/usr/local/bin/trivy server --listen localhost:4954 --cache-dir ${TRIVY_CACHE_DIR}
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created Trivy Server Service"

motd_ssh
customize
cleanup_lxc
