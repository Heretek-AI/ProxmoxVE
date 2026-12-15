#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/actions/runner

APP="GitHub Self-Hosted Runner"
var_tags="${var_tags:-ci;github-actions}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

export var_github_runner_url="${var_github_runner_url:-}"
export var_github_runner_token="${var_github_runner_token:-}"
export var_github_runner_name="${var_github_runner_name:-}"
export var_github_runner_labels="${var_github_runner_labels:-}"
export var_github_runner_workdir="${var_github_runner_workdir:-/opt/actions-runner/_work}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/actions-runner/run.sh ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "actions-runner" "actions/runner"; then
    local registered=0
    [[ -f /opt/actions-runner/.runner ]] && registered=1

    if [[ "$registered" == "1" ]]; then
      msg_info "Stopping Service"
      (cd /opt/actions-runner && ./svc.sh stop)
      msg_ok "Stopped Service"

      msg_info "Backing up runner configuration"
      BACKUP_DIR="/opt/actions-runner.backup"
      mkdir -p "$BACKUP_DIR"
      for f in .runner .credentials .credentials_rsaparams .env .path; do
        [[ -f /opt/actions-runner/$f ]] && cp -a /opt/actions-runner/$f "$BACKUP_DIR/"
      done
      msg_ok "Backed up configuration"
    fi

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "actions-runner" "actions/runner" "prebuild" "latest" "/opt/actions-runner" "actions-runner-linux-$(arch_resolve "x64" "arm64")-*.tar.gz"

    if [[ "$registered" == "1" ]]; then
      msg_info "Restoring runner configuration"
      for f in .runner .credentials .credentials_rsaparams .env .path; do
        [[ -f "$BACKUP_DIR/$f" ]] && cp -a "$BACKUP_DIR/$f" /opt/actions-runner/
      done
      rm -rf "$BACKUP_DIR"
      chown -R runner:runner /opt/actions-runner
      for cred in .credentials .credentials_rsaparams; do
        [[ -f "/opt/actions-runner/$cred" ]] && chmod 600 "/opt/actions-runner/$cred"
      done
      msg_ok "Restored configuration"

      msg_info "Starting Service"
      if ! (cd /opt/actions-runner && ./svc.sh start); then
        msg_error "Failed to start ${APP} service. Check journalctl -xeu 'actions.runner.*'"
        exit 1
      fi
      msg_ok "Started Service"
    else
      chown -R runner:runner /opt/actions-runner
      msg_warn "Runner was never registered; updated the binary only. Register it with config.sh (see the install notes)."
    fi
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Runner service: actions.runner.* (systemctl status 'actions.runner.*')${CL}"
echo -e "${INFO}${YW} If registration was skipped, configure inside the container:${CL}"
echo -e "${TAB}cd /opt/actions-runner && sudo -u runner ./config.sh --url <URL> --token <TOKEN> --name <NAME>${CL}"
echo -e "${TAB}sudo ./svc.sh install runner && sudo ./svc.sh start${CL}"
