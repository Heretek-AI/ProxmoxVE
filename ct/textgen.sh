#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/oobabooga/text-generation-webui

APP="TextGen"
var_tags="${var_tags:-ai;llm;inference}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_textgen_version="${var_textgen_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/textgen/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_textgen_version:-}" && "${var_textgen_version}" != "latest" ]]; then
    pinned="v${var_textgen_version#v}"
  fi

  if check_for_gh_release "textgen" "oobabooga/textgen" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # textgen-update downloads and verifies the release before stopping
    # the service for the app swap, and restarts it on failure. user_data/
    # (models, settings, characters) is preserved across updates.
    $STD /usr/local/bin/textgen-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start textgen
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:7860${CL}"
echo -e "${INFO}${YW} API (OpenAI-compatible): http://${IP}:5000/v1 (enabled with --api, on port 5000 not the Gradio port 7860)${CL}"
echo -e "${INFO}${YW} Place GGUF models in /opt/textgen/textgen-*/user_data/models inside the container.${CL}"
echo -e "${INFO}${YW} CPU-only portable build: no GPU is used. The UI (7860) and the API (5000) listen on 0.0.0.0 without auth by default - restrict both ports to trusted clients, or set --gradio-auth for the UI and --api-key/--admin-key for the API separately in CMD_FLAGS.txt.${CL}"
