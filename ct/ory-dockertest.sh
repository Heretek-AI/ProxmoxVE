#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/dockertest

APP="Ory Dockertest"
var_tags="${var_tags:-development;docker;go;testing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Ory Dockertest runs tests against Docker containers. Docker-in-LXC works
# unprivileged with nesting enabled (the same default as the upstream Docker
# CT and ddev); privileged mode would map container root to host root for no
# functional gain. Set var_unprivileged=0 before creation only as a fallback
# if the Docker daemon fails to start on an old kernel.
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_ory_dockertest_version before creating the container to override
# the exact tap version pinned below; empty keeps the 4.0.1 pin.
export var_ory_dockertest_version="${var_ory_dockertest_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ory-dockertest-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Ory Dockertest" would
# strip the space to orydockertest and miss the hyphenated slug).
NSAPP="ory-dockertest"
var_install="${NSAPP}-install"
color
catch_errors

readonly ORY_DOCKERTEST_VERSION_PIN="4.0.1"
readonly ORY_DOCKERTEST_TAP_LIB="/usr/local/lib/heretek/tap-pkg.func"
readonly ORY_DOCKERTEST_BIN="/usr/local/bin/ory-dockertest"
readonly ORY_DOCKERTEST_CURRENT="/opt/ory-dockertest/current"
readonly ORY_DOCKERTEST_CACHE_DIR="/var/cache/ory-dockertest/gocache"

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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$ORY_DOCKERTEST_CURRENT" && ! -x "${ORY_DOCKERTEST_CURRENT}/bin/ory-dockertest" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$ORY_DOCKERTEST_TAP_LIB" ]]; then
    msg_error "tap-pkg helper not found at ${ORY_DOCKERTEST_TAP_LIB}; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (ory-dockertest-latest / ory-dockertest-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/ory-dockertest-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source "$ORY_DOCKERTEST_TAP_LIB"

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts array,
  # but the per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"4.0.1":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="$ORY_DOCKERTEST_VERSION_PIN"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink "$ORY_DOCKERTEST_CURRENT" 2>/dev/null || true)
  if ! tap_pkg_update ory-dockertest "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink "$ORY_DOCKERTEST_CURRENT" 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback ory-dockertest || msg_error "Rollback failed"
      ln -sf "${ORY_DOCKERTEST_CURRENT}/bin/ory-dockertest" "$ORY_DOCKERTEST_BIN" 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf "${ORY_DOCKERTEST_CURRENT}/bin/ory-dockertest" "$ORY_DOCKERTEST_BIN"
  msg_ok "Updated ${APP} package"

  # The library starts no service to restart: verify the activated helper,
  # module tree, Go/Docker availability and offline vendored compile with
  # bounded timeouts instead. Roll back when that probe fails and re-check
  # the rolled-back version.
  msg_info "Verifying updated package (Docker daemon, Go toolchain, offline compile)"
  if ory_dockertest_wait_for_ready; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the post-update probe; rolling back"
  if tap_pkg_rollback ory-dockertest; then
    ln -sf "${ORY_DOCKERTEST_CURRENT}/bin/ory-dockertest" "$ORY_DOCKERTEST_BIN"
    if ory_dockertest_wait_for_ready; then
      msg_error "Rolled back to the previous ${APP} version (verified again); the update itself failed"
    else
      msg_error "Rollback version also failed the probe; check Docker/Go and /opt/ory-dockertest"
    fi
  else
    msg_error "Rollback failed; check /opt/ory-dockertest"
  fi
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no empty
# string literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Ory Dockertest is a Go integration-test library, not a server or CLI: there is no web interface and no listening port (tap port 18132 is reserved only). Docker Engine and the Go toolchain from the packaged go.mod (go 1.25.5 or newer) are installed, Docker is running, and the pinned v4.0.1 module source with vendored dependencies is installed under /opt/ory-dockertest/current/share/ory-dockertest/module.%s\n%s%s Helper commands (tap-provided, not upstream): ory-dockertest --version | --help | path | doctor | verify. Run tests as root or a user in the docker group; docker socket access is root-equivalent inside this container, so treat the LXC as trusted-only and never expose the Docker socket or add a public TCP listener.%s\n%s%s Using it in a project: create a Go module with Go >= 1.25.5, add github.com/ory/dockertest/v4 (go get github.com/ory/dockertest/v4@v4.0.1) or a local replace pointing at $(ory-dockertest path), and run tests with a reachable Docker daemon; upstream examples pull container images at test time and need network access. No secrets, config file or default credentials are generated.%s\n%s%s Updating pins the exact version 4.0.1 via tap_pkg_update against the per-package ory-dockertest-latest release (the releases-shaped manifest makes latest resolution fail closed; bump the pin in ct/ory-dockertest.sh when the tap publishes a new version) and rolls back when the post-update probe fails. Rollback manually: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback ory-dockertest%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
