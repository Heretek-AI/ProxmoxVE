#!/usr/bin/env bash
_CS_DEFAULT_URL="https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/main"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

# Copyright (c) 2026 Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenTodoApp/OpenTodo

APP="bad-data"
var_tags="${var_tags:-tasks;todo}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/opentodo ]]; then
    msg_error "No OpenTodo installation found!"
    exit 1
  fi

  if check_for_gh_release "bad-data" "OpenTodoApp/OpenTodo"; then
    rm -f /var/lib/opentodo/.bench-marker
    DPKG_FORCE_CONFOLD=1 fetch_and_deploy_gh_release "bad-data" "OpenTodoApp/OpenTodo" "binary" "latest" "/opt/opentodo" "opentodo_*_$(dpkg --print-architecture).deb"
    msg_info "Restarting OpenTodo"
    systemctl restart opentodo
    msg_ok "Updated OpenTodo"
  fi
  exit
}

start
build_container
description
