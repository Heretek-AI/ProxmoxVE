#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://peergos.org/ | Server: https://github.com/Peergos/Peergos

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Peergos settings. All values can be preset for unattended installs.
#   PEERGOS_VERSION     Tap package version (default: 1.46.0, the
#                       version pinned by the homebrew-tap formula;
#                       "latest" resolves from the tap manifest)
#   PEERGOS_PORT        Listen port (default: 18023, the tap registry
#                       port; upstream's default is 8000). The service
#                       always binds the loopback NAME localhost (see
#                       the probe note below), never an IP literal.
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package peergos-latest rolling release, or
#                       peergos-<version> when a version is pinned)
# The standalone package is upstream's fat Peergos.jar plus the
# formula launcher wrapper with its java default relocated to PATH:
# it bundles no JRE. The formula depends on openjdk@25 in Homebrew;
# here the host runtime is provisioned via setup_java (Temurin JDK
# 25 from the Adoptium repo) and verified before the service is
# enabled. Nothing is seeded: the daemon generates its config file
# (with the server identity keys), SQLite stores and local
# blockstore inside PEERGOS_PATH on first start.
PEERGOS_VERSION="${PEERGOS_VERSION:-1.46.0}"
PEERGOS_PORT="${PEERGOS_PORT:-18023}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. It mirrors
# the formula's var/peergos layout (/opt/peergos/var/peergos) while
# surviving 'current' swaps, which would orphan state kept inside
# the keg. PEERGOS_PATH pins the daemon at this path.
PEERGOS_DATA_DIR="/opt/peergos/var/peergos"

case "$PEERGOS_PORT" in
*[!0-9]* | '')
  msg_error "Invalid PEERGOS_PORT value: $PEERGOS_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((PEERGOS_PORT < 1 || PEERGOS_PORT > 65535)); then
  msg_error "PEERGOS_PORT out of range (1-65535): $PEERGOS_PORT"
  exit 1
fi
if [[ "$PEERGOS_VERSION" != "latest" && (! "$PEERGOS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PEERGOS_VERSION" == *".."*) ]]; then
  msg_error "Invalid PEERGOS_VERSION value: $PEERGOS_VERSION"
  exit 1
fi

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1".
peergos_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Bounded web UI probe: the daemon answers GET / with HTTP 200 once
# it is serving. The probe MUST use the name localhost, never the
# IP literal 127.0.0.1: upstream's web handler treats an IP-literal
# host as a domain name and serves the UI from a sandbox subpath
# that 404s at the root (the formula's verified finding), so the
# service binds -listen-host localhost and the probe matches it.
peergos_wait_for_ui() {
  local deadline code
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://localhost:${PEERGOS_PORT}/" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Java 25 (Temurin JDK)"
JAVA_VERSION="25" setup_java
peergos_major="$(peergos_java_major)"
if [[ -z "$peergos_major" ]] || ((peergos_major < 25)); then
  msg_error "Peergos requires Java 25 or newer on PATH (found: ${peergos_major:-none}); refusing to enable a service the jar would reject."
  exit 1
fi
msg_ok "Installed Java 25 (java -version major ${peergos_major})"
unset peergos_major

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (peergos-latest / peergos-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$PEERGOS_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/peergos-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/peergos-${PEERGOS_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Peergos from the homebrew-tap standalone release"
if ! tap_pkg_install peergos "$PEERGOS_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of peergos failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=peergos); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/peergos/current/bin/peergos ]]; then
  msg_error "Tap package activated but /opt/peergos/current/bin/peergos is missing or not executable."
  exit 1
fi
ln -sf /opt/peergos/current/bin/peergos /usr/local/bin/peergos
peergos_version_probe="$(PEERGOS_PATH="$PEERGOS_DATA_DIR" peergos version 2>/dev/null || true)"
msg_ok "Installed Peergos from the tap${peergos_version_probe:+ (${peergos_version_probe})}"
unset peergos_version_probe

msg_info "Creating Peergos data directory"
mkdir -p "$PEERGOS_DATA_DIR"
chmod 700 "$PEERGOS_DATA_DIR"
msg_ok "Created data directory (daemon generates config and stores on first start; nothing is seeded)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/peergos.service
[Unit]
Description=Peergos peer-to-peer encrypted file storage server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=PEERGOS_PATH=${PEERGOS_DATA_DIR}
ExecStart=/usr/local/bin/peergos daemon -port ${PEERGOS_PORT} -listen-host localhost -useIPFS false -generate-token true
WorkingDirectory=/opt/peergos/var
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q peergos
systemctl restart peergos
msg_ok "Created Service"

msg_info "Waiting for Peergos web UI probe"
if ! peergos_wait_for_ui; then
  msg_error "Peergos did not pass the web UI probe (http://localhost:${PEERGOS_PORT}/ expected HTTP 200) within 120 seconds. Check: journalctl -u peergos"
  exit 1
fi
msg_ok "Peergos web UI probe passed"

msg_info "Note: first sign-up needs a single-use token. -generate-token true prints a signup URL with a fresh token on every start: read it with 'journalctl -u peergos'. Mint more tokens with: PEERGOS_PATH=${PEERGOS_DATA_DIR} peergos quota token create (new users get the upstream default 1 GiB quota)."
msg_info "Note: the service binds the loopback name localhost:${PEERGOS_PORT} by default (the tap formula service bind) and speaks plain HTTP with no TLS listener. For internet use, keep the loopback bind, put a TLS reverse proxy in front of http://localhost:${PEERGOS_PORT}/, and add '-public-domain <domain> -public-server true' to ExecStart in /etc/systemd/system/peergos.service, then: systemctl daemon-reload && systemctl restart peergos. Do not expose the port raw; CLI flags in the unit win over the generated config file."
msg_info "Note: -useIPFS false stores blocks on the local disk blockstore under ${PEERGOS_DATA_DIR}/.ipfs instead of an external IPFS node. Back up ${PEERGOS_DATA_DIR} (generated config, identity keys and stores) as a whole."

motd_ssh
customize
cleanup_lxc
