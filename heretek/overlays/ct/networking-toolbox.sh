#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lissy93/networking-toolbox

APP="Networking Toolbox"
var_tags="${var_tags:-network;tools;utilities}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# ("networkingtoolbox-install"), which does not match the real installer
# path install/networking-toolbox-install.sh. Set the slug AFTER
# variables() (pattern: ct/netboot-xyz.sh).
NSAPP="networking-toolbox"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/networking-toolbox ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "networking-toolbox" "lissy93/networking-toolbox"; then
    NODE_VERSION="22" setup_nodejs

    # Networking Toolbox is stateless (preferences live in the browser),
    # so there is no config or data to migrate across the swap. Build the
    # replacement in a staging directory first: the running deployment
    # (and service) stay untouched until the new build has been fetched,
    # built and validated. fetch_and_deploy_gh_release records the new
    # version in ~/.networking-toolbox as soon as it deploys into the
    # staging dir, so abort paths restore the previous version marker to
    # keep the next update attempt eligible.
    local stage_dir prev_dir prev_version
    stage_dir="$(mktemp -d /opt/.networking-toolbox-staging.XXXXXX)"
    prev_version=""
    if [[ -f "$HOME/.networking-toolbox" ]]; then
      prev_version="$(cat "$HOME/.networking-toolbox")"
    fi

    ntb_restore_version_file() {
      if [[ -n "${prev_version:-}" ]]; then
        printf '%s\n' "$prev_version" >"$HOME/.networking-toolbox"
      else
        rm -f "$HOME/.networking-toolbox"
      fi
    }

    ntb_abort_update() {
      msg_error "$1"
      rm -rf "${stage_dir:-}"
      ntb_restore_version_file
      exit 1
    }

    if ! fetch_and_deploy_gh_release "networking-toolbox" "lissy93/networking-toolbox" "tarball" "latest" "$stage_dir"; then
      ntb_abort_update "Failed to fetch ${APP} ${CHECK_UPDATE_RELEASE} into staging; existing installation untouched"
    fi

    msg_info "Building ${APP} (Patience)"
    cd "$stage_dir" || ntb_abort_update "Failed to enter staging directory; existing installation untouched"
    if ! $STD npm ci --no-audit --no-fund; then
      ntb_abort_update "npm ci failed in staging; existing installation untouched"
    fi
    if ! $STD npm run build:node; then
      ntb_abort_update "Node build failed in staging; existing installation untouched"
    fi
    if [[ ! -f "${stage_dir}/build/handler.js" ]]; then
      ntb_abort_update "Node build output missing (build/handler.js) in staging; existing installation untouched"
    fi
    if ! $STD npm prune --omit=dev --no-audit --no-fund; then
      ntb_abort_update "npm prune failed in staging; existing installation untouched"
    fi
    chown -R networking-toolbox:networking-toolbox "$stage_dir"
    msg_ok "Built ${APP} in staging"

    # The staged build validated; swap it into place, keeping the
    # previous deployment until the new service is confirmed running.
    msg_info "Stopping Service"
    systemctl stop networking-toolbox
    msg_ok "Stopped Service"

    prev_dir="$(mktemp -du /opt/.networking-toolbox-prev.XXXXXX)"
    if ! mv /opt/networking-toolbox "$prev_dir"; then
      msg_error "Failed to set aside current ${APP} deployment; attempting to restart it"
      rm -rf "$stage_dir"
      ntb_restore_version_file
      systemctl start networking-toolbox || true
      exit 1
    fi
    if ! mv "$stage_dir" /opt/networking-toolbox; then
      msg_error "Failed to install updated ${APP} deployment; restoring previous deployment"
      mv "$prev_dir" /opt/networking-toolbox || true
      ntb_restore_version_file
      systemctl start networking-toolbox || true
      exit 1
    fi

    msg_info "Starting Service"
    if ! systemctl start networking-toolbox || ! systemctl is-active --quiet networking-toolbox; then
      msg_error "Updated ${APP} failed to start; restoring previous deployment"
      rm -rf /opt/networking-toolbox
      mv "$prev_dir" /opt/networking-toolbox || true
      ntb_restore_version_file
      systemctl start networking-toolbox || true
      exit 1
    fi
    msg_ok "Started Service"

    rm -rf "$prev_dir"
    msg_ok "Updated ${APP}"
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
