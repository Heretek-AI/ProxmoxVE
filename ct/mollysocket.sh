#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mollyim/mollysocket

APP="MollySocket"
var_tags="${var_tags:-messaging;signal;unifiedpush;push}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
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

  if [[ ! -x /opt/mollysocket/mollysocket ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "mollysocket" "mollyim/mollysocket"; then
    local asset_arch=""
    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) asset_arch="amd64" ;;
    arm64 | aarch64) asset_arch="arm64" ;;
    armhf | armv7l) asset_arch="arm_v7" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac

    # Stage and verify the new binary BEFORE stopping the service.
    # fetch_and_deploy_gh_release makes its own GitHub API call (the one in
    # check_for_gh_release above is a separate call), so stopping first
    # would leave the service down whenever that fetch or download fails.
    # It also records the new version in ~/.mollysocket before we swap the
    # binary, so remember the installed version and restore it on abort.
    local version_file="$HOME/.mollysocket"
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
    if ! fetch_and_deploy_gh_release "mollysocket" "mollyim/mollysocket" "singlefile" "latest" "$staged_dir" "mollysocket-linux_${asset_arch}"; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "Failed to download ${APP} ${CHECK_UPDATE_RELEASE}; service left running"
      exit 1
    fi

    if [[ ! -x "$staged_dir/mollysocket" ]]; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "No staged ${APP} binary was downloaded; aborting update, service left running"
      exit 1
    fi
    if ! "$staged_dir/mollysocket" --version >/dev/null 2>&1; then
      restore_version_file
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "Downloaded ${APP} binary does not run on this system; aborting update, service left running"
      exit 1
    fi

    # Back up before stopping too: create_backup exits the script itself
    # on failure, which must not strand a stopped service.
    create_backup /opt/mollysocket/conf.toml /opt/mollysocket/vapid.key /opt/mollysocket/mollysocket.db

    msg_info "Stopping Service"
    systemctl stop mollysocket
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} ${CHECK_UPDATE_RELEASE}"
    if ! install -m 0755 "$staged_dir/mollysocket" "/opt/mollysocket/mollysocket.new" ||
      ! mv -f "/opt/mollysocket/mollysocket.new" "/opt/mollysocket/mollysocket"; then
      restore_version_file
      rm -f "/opt/mollysocket/mollysocket.new"
      rm -rf "$staged_dir"
      trap - EXIT
      msg_error "Failed to install staged ${APP} binary; restarting existing service"
      systemctl start mollysocket || true
      exit 1
    fi
    binary_swapped=1
    chown root:mollysocket /opt/mollysocket/mollysocket
    chmod 755 /opt/mollysocket/mollysocket
    rm -rf "$staged_dir"
    trap - EXIT
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start mollysocket
    if ! systemctl is-active --quiet mollysocket; then
      msg_error "${APP} failed to start after update; check: journalctl -u mollysocket"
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
echo -e "${INFO}${YW} Backend address (plain HTTP, internal only — not directly registerable):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8020${CL}"
echo -e "${INFO}${YW} BLOCKING: Molly rejects plain-HTTP endpoints, and the QR code encodes the URL you open — a QR shown on the plain-HTTP page above cannot complete registration. Put a TLS (HTTPS) reverse proxy in front of this port (forward Host and X-Original-URL) and register Molly only via the https:// proxy URL. Do not expose plain HTTP to the internet.${CL}"
echo -e "${INFO}${YW} After registering your Molly account, restrict allowed_uuids in /opt/mollysocket/conf.toml to your account UUID, then run: systemctl restart mollysocket${CL}"
