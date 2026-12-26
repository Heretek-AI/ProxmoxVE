#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://unpoller.com

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  curl \
  ca-certificates
msg_ok "Installed Dependencies"

# Resolve the upstream release (latest by default; override with UNPOLLER_VERSION).
# Capture the full API body before parsing: piping curl straight into
# grep -m1 lets grep exit after the first match while curl is still
# writing, so curl fails with exit 23 (write error) under pipefail.
UNPOLLER_EMPTY=""
UNPOLLER_VERSION="${UNPOLLER_VERSION:-$UNPOLLER_EMPTY}"
if [[ -z "$UNPOLLER_VERSION" ]]; then
  UNPOLLER_RELEASE_JSON="$UNPOLLER_EMPTY"
  if ! UNPOLLER_RELEASE_JSON="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://api.github.com/repos/unpoller/unpoller/releases/latest 2>/dev/null)"; then
    UNPOLLER_RELEASE_JSON="$UNPOLLER_EMPTY"
  fi
  UNPOLLER_TAG_RE='"tag_name"[[:space:]]*:[[:space:]]*"v?([0-9]+\.[0-9]+\.[0-9]+)'
  if [[ "$UNPOLLER_RELEASE_JSON" =~ $UNPOLLER_TAG_RE ]]; then
    UNPOLLER_VERSION="${BASH_REMATCH[1]}"
  fi
  if [[ -z "$UNPOLLER_VERSION" ]]; then
    UNPOLLER_LOCATION="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://github.com/unpoller/unpoller/releases/latest 2>/dev/null | grep -i '^location:' | head -n 1 || true)"
    UNPOLLER_LOC_RE='/tag/v?([0-9]+\.[0-9]+\.[0-9]+)'
    if [[ "$UNPOLLER_LOCATION" =~ $UNPOLLER_LOC_RE ]]; then
      UNPOLLER_VERSION="${BASH_REMATCH[1]}"
    fi
  fi
fi
[[ "$UNPOLLER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Unpoller version (got: '${UNPOLLER_VERSION}')"
  exit 1
}
UNPOLLER_TAG="v${UNPOLLER_VERSION}"
UNPOLLER_REPO="https://github.com/unpoller/unpoller/releases/download/${UNPOLLER_TAG}"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) UNPOLLER_DEB="unpoller_Tux_64-bit.deb" ;;
arm64 | aarch64) UNPOLLER_DEB="unpoller_Tux_arm64.deb" ;;
armhf | armv7l) UNPOLLER_DEB="unpoller_Tux_armv7.deb" ;;
*)
  msg_error "Unsupported architecture for Unpoller: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Downloading and Verifying Unpoller ${UNPOLLER_VERSION}"
UNPOLLER_TMP="$(mktemp -d)"
trap 'rm -rf "${UNPOLLER_TMP}"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${UNPOLLER_REPO}/${UNPOLLER_DEB}" -o "${UNPOLLER_TMP}/${UNPOLLER_DEB}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${UNPOLLER_REPO}/unpoller_${UNPOLLER_VERSION}_checksums.txt" \
  -o "${UNPOLLER_TMP}/unpoller_${UNPOLLER_VERSION}_checksums.txt"
grep " ${UNPOLLER_DEB}\$" "${UNPOLLER_TMP}/unpoller_${UNPOLLER_VERSION}_checksums.txt" \
  >"${UNPOLLER_TMP}/expected.sha256"
[[ -s "${UNPOLLER_TMP}/expected.sha256" ]] || {
  msg_error "No checksum entry found for ${UNPOLLER_DEB} in upstream checksums.txt"
  exit 1
}
(cd "${UNPOLLER_TMP}" && sha256sum -c "expected.sha256" >/dev/null) || {
  msg_error "SHA256 verification failed for ${UNPOLLER_DEB}; refusing to install"
  exit 1
}
msg_ok "Verified Unpoller package checksum"

msg_info "Installing Unpoller"
$STD dpkg -i "${UNPOLLER_TMP}/${UNPOLLER_DEB}"
$STD apt-get install -f -y
printf '%s\n' "${UNPOLLER_VERSION}" >"$HOME/.unpoller"
msg_ok "Installed Unpoller"

msg_info "Writing Configuration Template"
$STD systemctl stop unpoller 2>/dev/null || true
# Prometheus exporter mode only. The UniFi password placeholder below must be
# replaced by the operator; the file is owner-only (0600) and never committed.
CONFIG_FILE="/etc/unpoller/up.conf"
mkdir -p "$(dirname "$CONFIG_FILE")"
cat <<'EOF' >"$CONFIG_FILE"
# Unpoller configuration (TOML). Edit the [unifi.defaults] section, then run:
#   systemctl restart unpoller
# This file contains your UniFi controller password - keep it 0600.

[poller]
  debug = false
  quiet = false
  plugins = []

[prometheus]
  disable = false
  http_listen = "0.0.0.0:9130"
  ssl_cert_path = ""
  ssl_key_path = ""
  report_errors = false
  dead_ports = false
  interval = "60s"

[influxdb]
  disable = true

[webserver]
  enable = false
  port = 37288
  html_path = "/usr/local/lib/unpoller/web"
  ssl_cert_path = ""
  ssl_key_path = ""
  max_events = 200

[unifi]
  dynamic = false

[unifi.defaults]
  url = "https://CHANGE_ME_CONTROLLER_HOST:8443"
  user = "CHANGE_ME_READONLY_USER"
  pass = "CHANGE_ME_UNIFI_PASSWORD"
  sites = ["all"]
  timeout = "60s"
  save_sites = true
EOF
chmod 600 "$CONFIG_FILE"
if id unpoller >/dev/null 2>&1; then
  chown unpoller:unpoller "$CONFIG_FILE"
fi
msg_ok "Wrote configuration template to ${CONFIG_FILE} (0600)"

msg_info "Enabling Unpoller Service"
$STD systemctl enable -q unpoller
if ! systemctl start unpoller 2>/dev/null; then
  msg_warn "Unpoller did not start yet - set the UniFi controller credentials in ${CONFIG_FILE} and run: systemctl restart unpoller"
fi
msg_ok "Enabled Unpoller Service"

motd_ssh
customize
cleanup_lxc
