#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.com/gitlab-org/gitlab-runner | Docs: https://docs.gitlab.com/runner/

APP="GitLab Runner"
var_tags="${var_tags:-ci;gitlab;devtools}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

export var_gitlab_runner_url="${var_gitlab_runner_url:-}"
export var_gitlab_runner_token="${var_gitlab_runner_token:-}"
export var_gitlab_runner_name="${var_gitlab_runner_name:-}"
export var_gitlab_runner_executor="${var_gitlab_runner_executor:-docker}"
export var_gitlab_runner_docker_image="${var_gitlab_runner_docker_image:-alpine:latest}"
export var_gitlab_runner_docker_privileged="${var_gitlab_runner_docker_privileged:-false}"
export var_gitlab_runner_ssh_host="${var_gitlab_runner_ssh_host:-}"

# The runner authentication token is a per-run secret, not a reusable app
# setting. Core's app-defaults saver collects every exported var_* from the
# environment except whitelisted/reserved/per-run keys, so mark the token
# VAR_RESERVED (core contract: keys declared by the script are never saved
# to, carried over from, or loaded out of the app defaults file). The other
# runner vars above stay reusable defaults. Older core copies without
# VAR_RESERVED simply ignore the array and never persisted custom vars.
VAR_RESERVED+=(var_gitlab_runner_token)

header_info "$APP"
variables
# Pin the slug to install/gitlab-runner-install.sh; variables() derives
# NSAPP/var_install from APP ("GitLab Runner" -> gitlabrunner).
NSAPP="gitlab-runner"
var_install="${NSAPP}-install"
# Preserve App Defaults saved under the pre-fix derived slug.
legacy_defaults="/usr/local/community-scripts/defaults/gitlabrunner.vars"
defaults_path="/usr/local/community-scripts/defaults/${NSAPP}.vars"
if [[ -f "$legacy_defaults" && ! -e "$defaults_path" ]]; then
  mkdir -p "$(dirname "$defaults_path")"
  mv -- "$legacy_defaults" "$defaults_path"
fi
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! command -v gitlab-runner >/dev/null 2>&1; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  apt_update_safe
  # NO_DOCKER_PRUNE=1: apt upgrade must not prune the runner's Docker
  # images/containers mid-update (upstream packaging behaviour).
  if ! NO_DOCKER_PRUNE=1 apt-get install -y gitlab-runner; then
    msg_error "${APP} update failed; check: journalctl -xeu gitlab-runner"
    exit 1
  fi
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  if ! systemctl restart gitlab-runner; then
    msg_error "Failed to restart ${APP} after update; check: journalctl -xeu gitlab-runner"
    exit 1
  fi
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
# The token has been handed to the in-container install; drop it from this
# host process so nothing later in this run can persist or echo it.
unset var_gitlab_runner_token
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Runner service: gitlab-runner (systemctl status gitlab-runner)${CL}"
echo -e "${INFO}${YW} Config: /etc/gitlab-runner/config.toml${CL}"
echo -e "${INFO}${YW} If registration was skipped, register inside the container:${CL}"
echo -e "${TAB}sudo gitlab-runner register --non-interactive --url <URL> --token <TOKEN> --name <NAME> --executor docker --docker-image alpine:latest${CL}"
echo -e "${TAB}sudo systemctl restart gitlab-runner${CL}"
