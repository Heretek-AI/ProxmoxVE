#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090 # dynamic core boot source (CI excludes SC1090 for this pattern)
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jaedync/crucible-strix-halo

APP="Crucible"
var_tags="${var_tags:-ai;llm;inference;rocm;strix-halo}"
var_cpu="${var_cpu:-16}"
var_ram="${var_ram:-98304}"
var_disk="${var_disk:-150}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"
var_nesting="${var_nesting:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -e /opt/crucible/current && ! -L /usr/local/bin/crucible ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Fetching tap-pkg helper"
  curl -fsSL -o /tmp/tap-pkg.func \
    "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func" || {
      msg_error "Could not fetch tap-pkg.func"
      exit 1
    }
  # shellcheck source=/dev/null
  source /tmp/tap-pkg.func
  msg_ok "Fetched tap-pkg helper"

  msg_info "Stopping Service"
  systemctl stop crucible-llm
  msg_ok "Stopped Service"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps `current` after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed `current`; an unconditional
  # rollback would silently downgrade to `.previous` on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/crucible/current 2>/dev/null || true)
  if tap_pkg_update crucible "${CRUCIBLE_VERSION:-latest}" "${TAP_ARCH:-linux-x86_64}"; then
    if [[ -x /opt/crucible/current/bin/crucible ]]; then
      ln -sf /opt/crucible/current/bin/crucible /usr/local/bin/crucible
    fi
    msg_ok "Updated ${APP}"
  else
    local current_after=""
    current_after=$(readlink /opt/crucible/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback crucible || msg_error "Rollback failed"
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    systemctl start crucible-llm
    exit 1
  fi

  msg_info "Starting Service"
  systemctl start crucible-llm
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API (after the model download and load finish):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8790/v1${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/crucible/crucible.env${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback crucible && systemctl restart crucible-llm${CL}"
