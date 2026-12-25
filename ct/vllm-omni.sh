#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/vllm-project/vllm-omni

APP="vLLM-Omni"
var_tags="${var_tags:-ai;llm;inference;multimodal}"
var_cpu="${var_cpu:-8}"
var_ram="${var_ram:-16384}"
var_disk="${var_disk:-80}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

# Only exported variables reach the install script through lxc-attach.
export var_vllm_omni_model="${var_vllm_omni_model:-Qwen/Qwen2.5-Omni-3B}"
export var_vllm_omni_version="${var_vllm_omni_version:-0.34.0}"

header_info "$APP"
variables
# Set the slug AFTER variables() so NSAPP/var_install always resolve to
# install/vllm-omni-install.sh regardless of how variables() derives them.
NSAPP="vllm-omni"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/vllm-omni/venv/bin/vllm ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "vllm-omni" "vllm-project/vllm-omni"; then
    local target_version="${CHECK_UPDATE_RELEASE#v}"
    msg_info "Updating ${APP} to ${target_version}"
    # vllm-omni-update fetches and verifies the matching vllm/vllm-omni
    # releases and the local install before stopping the service, and
    # restarts it on any failure after the stop.
    local service_stopped=0 status=0
    trap 'status=$?; trap - EXIT; if [[ ${status} -ne 0 && ${service_stopped} -eq 1 ]]; then msg_error "Update failed; restarting ${APP} service with the existing installation!"; systemctl start vllm-omni 2>/dev/null || true; fi; exit ${status}' EXIT

    msg_info "Stopping Service"
    if systemctl is-active --quiet vllm-omni; then
      systemctl stop vllm-omni || exit 1
      service_stopped=1
    fi
    msg_ok "Stopped Service"

    $STD /usr/local/bin/vllm-omni-update "${target_version}" || exit 1
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start vllm-omni || exit 1
    service_stopped=0
    trap - EXIT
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
echo -e "${INFO}${YW} OpenAI-compatible API endpoint:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8091/v1${CL}"
echo -e "${INFO}${YW} This server is GPU-only: it needs an NVIDIA, AMD ROCm, Intel XPU or MUSA GPU passed through to the container. See /opt/vllm-omni/GPU_PASSTHROUGH.md inside the container.${CL}"
