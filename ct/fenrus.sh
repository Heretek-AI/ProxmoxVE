#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/revenz/Fenrus

APP="Fenrus"
var_tags="${var_tags:-dashboard;homepage;dotnet}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/fenrus/Fenrus.dll ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  if [[ ! -x /usr/local/bin/fenrus-build ]]; then
    msg_error "Fenrus build helper not found; reinstall ${APP} to restore /usr/bin/update."
    exit 1
  fi

  # Fenrus has no versioned releases or tags upstream, so updates track
  # the newest master commit. fenrus-build publishes the new commit to a
  # staging directory first and only touches the running service after
  # the build succeeds, and the data directory (/opt/fenrus/data) is
  # never part of the publish output, so user data survives the swap.
  local CURRENT=""
  CURRENT="$(cat /opt/fenrus/.fenrus-commit 2>/dev/null || true)"
  msg_info "Checking for updates"
  local LATEST=""
  LATEST="$(/usr/local/bin/fenrus-build --latest)"
  if [[ ! "$LATEST" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Could not read the latest Fenrus commit from GitHub; refusing to update."
    exit 1
  fi
  msg_ok "Checked for updates"
  if [[ "$CURRENT" == "$LATEST" ]]; then
    # Skip the rebuild only. A previous update can have recorded this
    # commit and then failed to start Fenrus, so the already-current path
    # still goes through the startup and health checks below.
    msg_ok "${APP} is already at the latest commit (${LATEST:0:12}); verifying the service"
  else
    msg_info "Building and installing the latest Fenrus (${LATEST:0:12}) (patience)"
    if ! $STD /usr/local/bin/fenrus-build "$LATEST"; then
      msg_error "Fenrus build failed; check the service state before relying on it: systemctl status fenrus; journalctl -u fenrus"
      exit 1
    fi
    msg_ok "Installed the latest Fenrus"
  fi

  # fenrus-build restarts the service after the swap; make sure it is
  # running even if it had been stopped before the update (or a previous
  # already-current update failed to start it), then wait for it to
  # answer before reporting success.
  if ! systemctl is-active --quiet fenrus; then
    if ! systemctl start fenrus; then
      msg_error "Fenrus is at the latest commit (${LATEST:0:12}) but the service failed to start. Check: journalctl -u fenrus"
      exit 1
    fi
  fi

  msg_info "Waiting for Fenrus to become healthy"
  local FENRUS_HEALTHY=""
  local FENRUS_HEALTH_DEADLINE=$((SECONDS + 30))
  local FENRUS_TIME_LEFT FENRUS_CURL_MAX_TIME
  while ((SECONDS < FENRUS_HEALTH_DEADLINE)); do
    FENRUS_TIME_LEFT=$((FENRUS_HEALTH_DEADLINE - SECONDS))
    if ((FENRUS_TIME_LEFT <= 0)); then
      break
    fi
    FENRUS_CURL_MAX_TIME="${FENRUS_TIME_LEFT}"
    if ((FENRUS_CURL_MAX_TIME > 5)); then
      FENRUS_CURL_MAX_TIME=5
    fi
    if curl -fsS --connect-timeout 2 --max-time "${FENRUS_CURL_MAX_TIME}" "http://127.0.0.1:3000/" >/dev/null 2>&1; then
      FENRUS_HEALTHY="yes"
      break
    fi
    FENRUS_TIME_LEFT=$((FENRUS_HEALTH_DEADLINE - SECONDS))
    if ((FENRUS_TIME_LEFT > 1)); then
      FENRUS_TIME_LEFT=1
    fi
    if ((FENRUS_TIME_LEFT > 0)); then
      sleep "${FENRUS_TIME_LEFT}"
    fi
  done
  if [[ -z "$FENRUS_HEALTHY" ]]; then
    msg_error "Fenrus did not become healthy within 30 seconds after the update. Check: journalctl -u fenrus"
    exit 1
  fi
  msg_ok "Fenrus is healthy"

  if [[ "$CURRENT" == "$LATEST" ]]; then
    msg_ok "${APP} is already at the latest commit (${LATEST:0:12}) and healthy"
  else
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single
# echo, so no empty string literal is repeated per line. Fenrus
# serves plain HTTP on 3000, so the address is printed scheme-less;
# the loopback health probes above stay exempt and unchanged.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s%s:3000%s\n%s%s First run: complete the initial configuration at /init-config. There is no default user; the first user you register becomes the admin.%s\n%s%s After setup, turn off open registrations in System settings before exposing Fenrus beyond your LAN.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
