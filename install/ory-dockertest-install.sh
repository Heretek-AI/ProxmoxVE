#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/dockertest

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Ory Dockertest settings. All values can be preset for unattended installs.
#   ORY_DOCKERTEST_VERSION  Exact tap package version (default: 4.0.1, the
#                           version pinned by homebrew-tap pkg/packages.json
#                           and its formula; "latest" is rejected because
#                           the per-package manifest is releases-shaped).
#   TAP_ARCH                Tap package arch (default: linux-x86_64, the
#                           only arch the standalone pipeline publishes
#                           for this package).
#   TAP_RELEASE_BASE        Tap release base override (default: the
#                           per-package ory-dockertest-latest rolling release).
# Ory Dockertest is a Go integration-test library, not a daemon or CLI:
# upstream ory/dockertest v4.0.1 publishes no binary assets and has no
# service. This installer provisions Docker Engine (core setup_docker) and
# the Go toolchain from the packaged go.mod's go directive (core setup_go),
# installs the checksum-verified standalone tap package via tap-pkg.func
# (source module + vendored deps + self-locating tap helper), and gates on
# a bounded probe: reachable Docker daemon, packaged helper path, and the
# offline vendored compile check (timeout 300 ory-dockertest verify). There
# is no systemd unit, no listening socket (tap port 18132 is reserved-only
# in the registry), no generated secret and no editable config file.
ORY_DOCKERTEST_VERSION="${ORY_DOCKERTEST_VERSION:-${var_ory_dockertest_version:-4.0.1}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
readonly ORY_DOCKERTEST_TAP_LIB="/usr/local/lib/heretek/tap-pkg.func"
readonly ORY_DOCKERTEST_BIN="/usr/local/bin/ory-dockertest"
readonly ORY_DOCKERTEST_CURRENT="/opt/ory-dockertest/current"
readonly ORY_DOCKERTEST_PACKAGE_BIN="${ORY_DOCKERTEST_CURRENT}/bin/ory-dockertest"
readonly ORY_DOCKERTEST_CACHE_DIR="/var/cache/ory-dockertest/gocache"

# Exact version only: no "latest", path traversal, whitespace, or shell
# metacharacters can reach tap_pkg_install.
ory_dockertest_version_valid() {
  local version="$1"
  if [[ "$version" == "latest" || ! "$version" =~ ^[0-9]+(\.[0-9]+)+([._-][A-Za-z0-9]+)*$ || ${#version} -gt 64 || "$version" == *".."* ]]; then
    return 1
  fi
  return 0
}

if ! ory_dockertest_version_valid "$ORY_DOCKERTEST_VERSION"; then
  msg_error "Invalid ORY_DOCKERTEST_VERSION value: $ORY_DOCKERTEST_VERSION (expected an exact version such as 4.0.1, not latest)"
  exit 1
fi

# Bounded Docker daemon readiness check (local unix socket; no network).
ory_dockertest_docker_ready() {
  command -v docker >/dev/null 2>&1 || return 1
  timeout 15 docker info >/dev/null 2>&1 || return 1
  return 0
}

# Bounded package probe: helper resolves the pinned module tree, Go and
# Docker are on PATH, and the offline vendored compile check succeeds.
# The library opens no listening socket, so there is no HTTP/DNS/TCP service
# probe; this honest compile/runtime check replaces it.
ory_dockertest_verify_package() {
  local module_dir
  [[ -x "$ORY_DOCKERTEST_BIN" ]] || return 1
  module_dir="$("$ORY_DOCKERTEST_BIN" path 2>/dev/null || true)"
  if [[ -z "$module_dir" || ! -f "$module_dir/go.mod" || ! -f "$module_dir/vendor/modules.txt" ]]; then
    return 1
  fi
  command -v go >/dev/null 2>&1 || return 1
  command -v docker >/dev/null 2>&1 || return 1
  mkdir -p "$ORY_DOCKERTEST_CACHE_DIR" || return 1
  ORY_DOCKERTEST_GOCACHE="$ORY_DOCKERTEST_CACHE_DIR" timeout 300 \
    "$ORY_DOCKERTEST_BIN" verify >/dev/null 2>&1
}

# Wait up to 120s for the Docker daemon, then run the bounded package
# verification once (the verify helper itself is wrapped in timeout 300).
ory_dockertest_wait_for_ready() {
  local deadline
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if ory_dockertest_docker_ready; then
      break
    fi
    sleep 3
  done
  ory_dockertest_docker_ready || return 1
  ory_dockertest_verify_package
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
$STD systemctl enable --now docker
msg_ok "Installed Docker"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$ORY_DOCKERTEST_TAP_LIB" \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source "$ORY_DOCKERTEST_TAP_LIB"
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (ory-dockertest-latest / ory-dockertest-<version>, both with --latest=false),
# so the repository-wide releases/latest/download default in tap-pkg.func
# never resolves to this package. Point the helper at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/ory-dockertest-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Ory Dockertest from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest" resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"4.0.1":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with homebrew-tap
# pkg/packages.json.
if ! tap_pkg_install ory-dockertest "$ORY_DOCKERTEST_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of ory-dockertest failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=ory-dockertest); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x "$ORY_DOCKERTEST_PACKAGE_BIN" ]]; then
  msg_error "Tap package activated but ${ORY_DOCKERTEST_PACKAGE_BIN} is missing or not executable."
  exit 1
fi
ln -sf "$ORY_DOCKERTEST_PACKAGE_BIN" "$ORY_DOCKERTEST_BIN"
msg_ok "Installed Ory Dockertest from the tap ($("$ORY_DOCKERTEST_BIN" --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Installing Go toolchain from the packaged go.mod"
module_dir="$("$ORY_DOCKERTEST_BIN" path)"
if [[ ! -s "$module_dir/go.mod" ]]; then
  msg_error "Packaged upstream go.mod missing at ${module_dir}/go.mod; refusing to guess the Go toolchain version."
  exit 1
fi
ORY_DOCKERTEST_GO_VERSION="$(grep -m1 '^go ' "$module_dir/go.mod" | awk '{print $2}')"
if [[ ! "$ORY_DOCKERTEST_GO_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  msg_error "Invalid go directive in ${module_dir}/go.mod: ${ORY_DOCKERTEST_GO_VERSION:-missing}"
  exit 1
fi
GO_VERSION="$ORY_DOCKERTEST_GO_VERSION" setup_go
msg_ok "Installed Go ${ORY_DOCKERTEST_GO_VERSION} ($(go version 2>/dev/null || printf 'go probe failed'))"

mkdir -p "$ORY_DOCKERTEST_CACHE_DIR"

msg_info "Waiting for Docker daemon and verifying the packaged module offline"
if ! ory_dockertest_wait_for_ready; then
  msg_error "Ory Dockertest verification failed: the Docker daemon must be reachable and '${ORY_DOCKERTEST_BIN} verify' must compile the vendored module offline. Check: systemctl status docker; ory-dockertest doctor"
  exit 1
fi
msg_ok "Verified Docker daemon, Go ${ORY_DOCKERTEST_GO_VERSION} and offline vendored module compile"

motd_ssh
customize
cleanup_lxc
