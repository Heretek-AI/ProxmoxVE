#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/browser-use/web-ui

APP="Browser Use WebUI"
var_tags="${var_tags:-ai;browser;automation;llm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_webui_version="${var_webui_version:-}"
export var_webui_ollama_endpoint="${var_webui_ollama_endpoint:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/web-ui-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="web-ui"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/web-ui/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/web-ui-update ]]; then
    msg_error "${APP} updater /usr/local/bin/web-ui-update is missing; reinstall the container to restore it."
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_webui_version:-}" && "${var_webui_version}" != "latest" ]]; then
    pinned="v${var_webui_version#v}"
  fi

  if check_for_gh_release "web-ui" "browser-use/web-ui" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # web-ui-update downloads and verifies the release, builds the new
    # Python 3.11 venv and Playwright Chromium, swaps source and venv,
    # and only then restarts the service; a failed update rolls back
    # to the previous release. /opt/web-ui/.env is never rewritten.
    $STD /usr/local/bin/web-ui-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:7788${CL}"
echo -e "${INFO}${YW} Add your LLM API keys (or Ollama endpoint) in /opt/web-ui/.env inside the container (mode 600), then run: systemctl restart web-ui${CL}"
echo -e "${INFO}${YW} The WebUI has no built-in authentication: keep it on a trusted LAN (or behind your HTTPS reverse proxy).${CL}"
