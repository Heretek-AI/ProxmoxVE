#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

APP="Gufo"
var_tags="${var_tags:-ai;llm;inference;rocm}"
var_cpu="${var_cpu:-16}"
var_ram="${var_ram:-49152}"
var_disk="${var_disk:-120}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage

  # Resource gate applies only to the legacy source-build path below. The
  # Homebrew bottle upgrade needs no build resources, and the raised
  # var_cpu/var_ram defaults must not block unattended updates of existing
  # LXCs provisioned smaller than the new defaults.
  if [[ -x /home/linuxbrew/.linuxbrew/bin/brew ]] && su - linuxbrew -c "/home/linuxbrew/.linuxbrew/bin/brew list heretek-ai/tap/gufo" &>/dev/null; then
    msg_info "Updating ${APP} via Homebrew"
    if ! su - linuxbrew -c "HOMEBREW_NO_AUTO_UPDATE=0 /home/linuxbrew/.linuxbrew/bin/brew update && /home/linuxbrew/.linuxbrew/bin/brew upgrade heretek-ai/tap/gufo"; then
      msg_error "Homebrew update/upgrade failed; not restarting ${APP}."
      exit 1
    fi
    if su - linuxbrew -c "/home/linuxbrew/.linuxbrew/bin/brew list heretek-ai/tap/gufo-ds41" &>/dev/null; then
      if ! su - linuxbrew -c "/home/linuxbrew/.linuxbrew/bin/brew upgrade heretek-ai/tap/gufo-ds41"; then
        msg_error "Homebrew upgrade of gufo-ds41 failed; not restarting ${APP}."
        exit 1
      fi
    fi
    msg_ok "Updated ${APP}"

    msg_info "Restarting Service"
    systemctl restart gufo
    msg_ok "Restarted Service"
    msg_ok "Updated successfully!"
    exit
  fi

  if [[ ! -x /usr/local/bin/gufo-build ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  check_container_resources

  if check_for_gh_release "gufo" "gufo-org/gufo"; then
    msg_info "Building ${APP} ${CHECK_UPDATE_RELEASE} (can take a while if not cached)"
    $STD /usr/local/bin/gufo-build "$CHECK_UPDATE_RELEASE"
    msg_ok "Built ${APP} ${CHECK_UPDATE_RELEASE}"

    msg_info "Restarting Service"
    systemctl restart gufo
    msg_ok "Restarted Service"

    msg_info "Removing Old Builds"
    $STD /nix/var/nix/profiles/default/bin/nix-collect-garbage -d
    msg_ok "Removed Old Builds"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API (after the model download finishes):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080/v1${CL}"
echo -e "${INFO}${YW} API key (inside the container): cat ~/gufo.creds${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/gufo/gufo.env${CL}"
