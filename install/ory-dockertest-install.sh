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
#   ORY_DOCKERTEST_VERSION  Upstream ory/dockertest release tag or "latest"
#                           (default: var_ory_dockertest_version from ct,
#                           else latest)
# Ory Dockertest is a Go integration-test library, not a daemon or CLI:
# upstream ory/dockertest publishes no binary assets and has no service.
# This installer provisions Docker Engine (core setup_docker), fetches
# ory/dockertest directly from GitHub releases into /opt/ory-dockertest/module,
# installs the Go toolchain matching go.mod (core setup_go), vendors Go
# dependencies (go mod vendor), installs /usr/local/bin/ory-dockertest
# (version/path/doctor/verify helper), and gates on a bounded probe:
# reachable Docker daemon plus offline vendored compile check (ory-dockertest
# verify). There is no systemd unit, no listening socket, no generated secret,
# and no editable config file.
ORY_DOCKERTEST_VERSION="${ORY_DOCKERTEST_VERSION:-${var_ory_dockertest_version:-latest}}"
readonly ORY_DOCKERTEST_DIR="/opt/ory-dockertest"
readonly ORY_DOCKERTEST_MODULE_DIR="/opt/ory-dockertest/module"
readonly ORY_DOCKERTEST_BIN="/usr/local/bin/ory-dockertest"
readonly ORY_DOCKERTEST_CACHE_DIR="/var/cache/ory-dockertest/gocache"

ory_dockertest_version_valid() {
  local version="$1"
  if [[ -z "$version" || ${#version} -gt 64 || "$version" == *".."* ]]; then
    return 1
  fi
  [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

if ! ory_dockertest_version_valid "$ORY_DOCKERTEST_VERSION"; then
  msg_error "Invalid ORY_DOCKERTEST_VERSION value: $ORY_DOCKERTEST_VERSION (expected latest or a tag such as v4.0.1)"
  exit 1
fi

ory_dockertest_docker_ready() {
  command -v docker >/dev/null 2>&1 || return 1
  timeout 15 docker info >/dev/null 2>&1 || return 1
  return 0
}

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
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
$STD systemctl enable --now docker
msg_ok "Installed Docker"

ory_release_tag="latest"
if [[ "$ORY_DOCKERTEST_VERSION" != "latest" ]]; then
  ory_release_tag="v${ORY_DOCKERTEST_VERSION#v}"
fi
install -d -m 0755 "$ORY_DOCKERTEST_DIR"
fetch_and_deploy_gh_release "ory-dockertest" "ory/dockertest" "tarball" "$ory_release_tag" "$ORY_DOCKERTEST_MODULE_DIR"
unset ory_release_tag

if [[ ! -s "${ORY_DOCKERTEST_MODULE_DIR}/go.mod" ]]; then
  msg_error "Upstream go.mod missing at ${ORY_DOCKERTEST_MODULE_DIR}/go.mod."
  exit 1
fi

msg_info "Installing Go toolchain from go.mod"
ORY_DOCKERTEST_GO_VERSION="$(grep -m1 '^go ' "${ORY_DOCKERTEST_MODULE_DIR}/go.mod" | awk '{print $2}')"
if [[ ! "$ORY_DOCKERTEST_GO_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  msg_error "Invalid go directive in ${ORY_DOCKERTEST_MODULE_DIR}/go.mod: ${ORY_DOCKERTEST_GO_VERSION:-missing}"
  exit 1
fi
GO_VERSION="$ORY_DOCKERTEST_GO_VERSION" setup_go
msg_ok "Installed Go ${ORY_DOCKERTEST_GO_VERSION} ($(go version 2>/dev/null || printf 'go probe failed'))"

msg_info "Vendoring Ory Dockertest Go dependencies"
(
  cd "$ORY_DOCKERTEST_MODULE_DIR"
  $STD go mod vendor
)
if [[ ! -f "${ORY_DOCKERTEST_MODULE_DIR}/vendor/modules.txt" ]]; then
  msg_error "go mod vendor failed to create ${ORY_DOCKERTEST_MODULE_DIR}/vendor/modules.txt."
  exit 1
fi
msg_ok "Vendored Go dependencies"

msg_info "Installing native Ory Dockertest helper"
cat <<'LAUNCHER' >"$ORY_DOCKERTEST_BIN"
#!/bin/sh
set -eu

ORY_DOCKERTEST_MODULE="${ORY_DOCKERTEST_MODULE:-/opt/ory-dockertest/module}"
ORY_DOCKERTEST_VERSION_FILE="/root/.ory-dockertest"

current_version() {
  if [ -s "$ORY_DOCKERTEST_VERSION_FILE" ]; then
    tr -d '[:space:]' <"$ORY_DOCKERTEST_VERSION_FILE"
  else
    printf 'unknown\n'
  fi
}

min_go_version() {
  if [ -s "$ORY_DOCKERTEST_MODULE/go.mod" ]; then
    awk '/^go / { print $2; exit }' "$ORY_DOCKERTEST_MODULE/go.mod"
  else
    printf '1.25.5\n'
  fi
}

usage() {
  cat <<'USAGE'
Usage: ory-dockertest <command>

Ory Dockertest (github.com/ory/dockertest/v4) is a Go integration-test
library, not a server, daemon or CLI. This helper exposes the installed
upstream module source and its vendored dependencies:

  version, --version   print the installed upstream library version
  path                 print the installed module directory
  doctor               check Go toolchain and Docker daemon access
  verify               compile-check the vendored module offline
  help, --help         show this help

Environment:
  ORY_DOCKERTEST_GOCACHE   Go build cache directory for verify
                           (default: ${TMPDIR:-/tmp}/ory-dockertest-gocache)
USAGE
}

fail() {
  printf 'ory-dockertest: %s\n' "$*" >&2
  exit 1
}

require_module() {
  if [ ! -f "$ORY_DOCKERTEST_MODULE/go.mod" ] || [ ! -f "$ORY_DOCKERTEST_MODULE/go.sum" ]; then
    fail "module source is missing under $ORY_DOCKERTEST_MODULE"
  fi
  if [ ! -f "$ORY_DOCKERTEST_MODULE/vendor/modules.txt" ]; then
    fail "vendored dependencies are missing under $ORY_DOCKERTEST_MODULE/vendor"
  fi
}

go_version_at_least() {
  awk -v have="$1" -v need="$2" 'BEGIN {
    nh = split(have, h, ".");
    nn = split(need, n, ".");
    for (i = 1; i <= 3; i++) {
      hv = (i <= nh && h[i] != "") ? h[i] + 0 : 0;
      nv = (i <= nn && n[i] != "") ? n[i] + 0 : 0;
      if (hv > nv) exit 0;
      if (hv < nv) exit 1;
    }
    exit 0;
  }'
}

require_go() {
  min_go=$(min_go_version)
  if ! command -v go >/dev/null 2>&1; then
    fail "Go toolchain not found on PATH (need >= $min_go)"
  fi
  raw=$(go version 2>/dev/null) || fail "go version failed"
  ver=$(printf '%s\n' "$raw" | awk '{print $3}')
  ver=${ver#go}
  if ! go_version_at_least "$ver" "$min_go"; then
    fail "Go $ver is older than required $min_go ($raw)"
  fi
  printf '%s\n' "$raw"
}

docker_ready() {
  if ! command -v docker >/dev/null 2>&1; then
    return 1
  fi
  if command -v timeout >/dev/null 2>&1; then
    timeout 15 docker info >/dev/null 2>&1
  else
    docker info >/dev/null 2>&1
  fi
}

case "${1:-help}" in
-h | --help | help)
  usage
  ;;
--version | version)
  ver=$(current_version)
  printf 'ory-dockertest %s (upstream github.com/ory/dockertest/v4 v%s Go library)\n' "$ver" "$ver"
  ;;
path)
  require_module
  printf '%s\n' "$ORY_DOCKERTEST_MODULE"
  ;;
doctor)
  require_module
  printf 'module: %s\n' "$ORY_DOCKERTEST_MODULE"
  go_raw=$(require_go) || exit 1
  printf 'go: %s\n' "$go_raw"
  if docker_ready; then
    printf 'docker: ready\n'
  else
    fail "Docker daemon is not reachable (Docker-in-LXC needs nesting enabled)"
  fi
  printf 'ok\n'
  ;;
verify)
  require_module
  require_go >/dev/null || exit 1
  cache_dir="${ORY_DOCKERTEST_GOCACHE:-${TMPDIR:-/tmp}/ory-dockertest-gocache}"
  mkdir -p "$cache_dir" || fail "cannot create Go build cache directory: $cache_dir"
  (
    cd "$ORY_DOCKERTEST_MODULE" || exit 1
    GOPROXY=off GOSUMDB=off GOTOOLCHAIN=local GOCACHE="$cache_dir" \
      go test -mod=vendor -run '^$' ./...
  )
  ;;
*)
  usage >&2
  exit 2
  ;;
esac
LAUNCHER
chmod 0755 "$ORY_DOCKERTEST_BIN"
msg_ok "Installed native helper ($("$ORY_DOCKERTEST_BIN" --version 2>/dev/null || printf 'version probe failed'))"

mkdir -p "$ORY_DOCKERTEST_CACHE_DIR"

msg_info "Waiting for Docker daemon and verifying the module offline"
if ! ory_dockertest_wait_for_ready; then
  msg_error "Ory Dockertest verification failed: the Docker daemon must be reachable and '${ORY_DOCKERTEST_BIN} verify' must compile the vendored module offline. Check: systemctl status docker; ory-dockertest doctor"
  exit 1
fi
msg_ok "Verified Docker daemon, Go ${ORY_DOCKERTEST_GO_VERSION} and offline vendored module compile"

motd_ssh
customize
cleanup_lxc
