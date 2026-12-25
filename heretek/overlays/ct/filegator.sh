#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/filegator/filegator

APP="FileGator"
var_tags="${var_tags:-files;file-manager;sharing}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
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

  if [[ ! -x /opt/filegator/filegator ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "filegator" "filegator/filegator"; then
    local asset_arch=""
    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) asset_arch="amd64" ;;
    arm64 | aarch64) asset_arch="arm64" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac

    # Stage, verify and smoke-test the new binary BEFORE stopping the
    # service. fetch_and_deploy_gh_release makes its own GitHub API call
    # (separate from check_for_gh_release above) and records the new
    # version in ~/.filegator before we swap, so remember the installed
    # version and restore it on abort.
    local version_file="$HOME/.filegator"
    local had_version_file=0
    local old_version=""
    if [[ -f "$version_file" ]]; then
      had_version_file=1
      old_version="$(cat "$version_file")"
    fi
    restore_version_file() {
      if [[ "$had_version_file" == "1" ]]; then
        printf '%s\n' "$old_version" >"$version_file"
      else
        rm -f "$version_file"
      fi
    }

    local staged_dir=""
    staged_dir="$(mktemp -d)" || {
      msg_error "Failed to create staging directory for ${APP} update"
      exit 1
    }
    # create_backup exits the script itself on failure, bypassing the
    # explicit abort paths below. Restore the recorded version from EXIT
    # cleanup until the staged binary has actually been swapped in, so
    # the still-running old binary is never left with the new version
    # recorded.
    local binary_swapped=0
    trap 'rm -rf "${staged_dir:-}"; [[ "${binary_swapped}" == "1" ]] || restore_version_file' EXIT

    msg_info "Downloading ${APP} ${CHECK_UPDATE_RELEASE} to staging (service keeps running)"
    if ! fetch_and_deploy_gh_release "filegator" "filegator/filegator" "prebuild" "latest" "$staged_dir" "filegator_*_linux_${asset_arch}.tar.gz"; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "Failed to download ${APP} ${CHECK_UPDATE_RELEASE}; service left running"
      exit 1
    fi

    if [[ ! -x "$staged_dir/filegator" ]]; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "No staged ${APP} binary was downloaded; aborting update, service left running"
      exit 1
    fi
    if ! "$staged_dir/filegator" -h >/dev/null 2>&1; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "New ${APP} binary does not run on this system; aborting update, service left running"
      exit 1
    fi

    # Back up before stopping too: create_backup exits the script itself
    # on failure, which must not strand a stopped service.
    create_backup /opt/filegator/private /opt/filegator/repository

    msg_info "Stopping Service"
    systemctl stop filegator
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} ${CHECK_UPDATE_RELEASE}"
    if ! install -m 0755 "$staged_dir/filegator" "/opt/filegator/filegator.new" ||
      ! mv -f "/opt/filegator/filegator.new" "/opt/filegator/filegator"; then
      restore_version_file
      rm -f "/opt/filegator/filegator.new"
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "Failed to install staged ${APP} binary; restarting existing service"
      systemctl start filegator || true
      exit 1
    fi
    binary_swapped=1
    restore_backup
    chown root:filegator /opt/filegator/filegator
    chmod 755 /opt/filegator/filegator
    rm -rf "$staged_dir"
    trap - EXIT
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start filegator
    if ! systemctl is-active --quiet filegator; then
      msg_error "${APP} failed to start after update; check: journalctl -u filegator"
      exit 1
    fi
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} The generated admin password is in /opt/filegator/credentials.txt inside the container. Change it after first login.${CL}"
