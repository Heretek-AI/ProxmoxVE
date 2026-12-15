#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chartdb/chartdb | https://chartdb.io

APP="ChartDB"
var_tags="${var_tags:-databases;erd;diagrams;sql}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/chartdb/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Completion marker: recorded only after the build succeeds and nginx
  # is restarted. A checkout alone must never count as a completed
  # update: if the dependency install or build fails after checkout,
  # HEAD already points at the new tag, so comparing HEAD alone would
  # make a retry wrongly report "No update required".
  # /opt/chartdb/config.js (the runtime window.env served at /config.js)
  # lives outside dist/ and is deliberately left untouched here, so
  # operator AI settings survive updates.
  local version_marker="/opt/chartdb/.installed-version"
  local service_stopped=0

  # On any failure after nginx was stopped, restart it with whatever
  # dist/ is on disk so a failed update preserves availability. The
  # marker is deliberately not written on this path, so a retry
  # re-runs the dependency install/build/restart steps below.
  restore_service_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restarting Service with the existing build!"
      systemctl start nginx 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restore_service_on_failure EXIT

  msg_info "Checking for Updates"
  cd /opt/chartdb || exit
  CURRENT_COMMIT=$(git rev-parse HEAD)
  $STD git fetch --tags --quiet origin
  LATEST_TAG=$(git tag --list 'v*' --sort=-v:refname | head -n 1)
  if [[ -z "${LATEST_TAG}" ]]; then
    msg_error "No release tag found for ${APP}!"
    exit 1
  fi
  LATEST_COMMIT=$(git rev-list -n 1 "${LATEST_TAG}")

  INSTALLED_VERSION="$(cat "${version_marker}" 2>/dev/null || true)"
  if [[ "${CURRENT_COMMIT}" == "${LATEST_COMMIT}" && "${INSTALLED_VERSION}" == "${LATEST_TAG}" ]]; then
    trap - EXIT
    msg_ok "No update required. Already at ${LATEST_TAG}."
    exit
  fi

  msg_info "Stopping Service"
  systemctl stop nginx
  service_stopped=1
  msg_ok "Stopped Service"

  if [[ "${CURRENT_COMMIT}" != "${LATEST_COMMIT}" ]]; then
    msg_info "Updating ${APP} to ${LATEST_TAG}"
    cd /opt/chartdb || exit
    $STD git checkout "${LATEST_TAG}" || exit 1
    UPDATED_COMMIT=$(git rev-parse HEAD)
    if [[ "${UPDATED_COMMIT}" != "${LATEST_COMMIT}" ]]; then
      msg_error "Checkout of ${LATEST_TAG} did not land on the expected commit!"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${LATEST_TAG}"
  else
    # HEAD is already at the target but the marker is missing/stale: a
    # previous attempt checked out the tag and then failed. Re-run the
    # remainder instead of reporting "No update required".
    msg_info "Resuming ${APP} update to ${LATEST_TAG}; previous attempt did not complete"
  fi

  # Upstream's `npm run build` gates on `eslint --max-warnings 0`,
  # which fails on current releases (hundreds of warnings, zero
  # errors), so run the same compile steps it wraps (tsc + vite
  # build) directly. Analytics stays disabled at build time as well
  # as in /config.js; the Vite build needs >2 GiB of Node heap.
  msg_info "Building ${APP}"
  export VITE_DISABLE_ANALYTICS=true
  export NODE_OPTIONS=--max-old-space-size=3072
  cd /opt/chartdb || exit
  $STD npm ci --no-audit --no-fund || exit 1
  $STD npx tsc -b || exit 1
  $STD npx vite build || exit 1
  if [[ ! -f /opt/chartdb/dist/index.html ]]; then
    msg_error "Build of ${LATEST_TAG} did not produce dist/index.html!"
    exit 1
  fi
  msg_ok "Built ${APP}"

  msg_info "Starting Service"
  systemctl start nginx || exit 1
  service_stopped=0
  msg_ok "Started Service"

  # Only a fully successful build + restart counts as updated.
  printf '%s\n' "${LATEST_TAG}" >"${version_marker}" || exit 1
  trap - EXIT
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
