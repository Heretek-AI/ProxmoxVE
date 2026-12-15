#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://filerise.net

APP="FileRise"
var_tags="${var_tags:-files;file-manager;webdav;sharing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_filerise_version="${var_filerise_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /var/www/filerise/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_filerise_version:-}" && "${var_filerise_version}" != "latest" ]]; then
    pinned="v${var_filerise_version#v}"
  fi

  # filerise-update records the installed tag in /var/www/filerise/VERSION,
  # but check_for_gh_release reads $HOME/.filerise. Seed the release-check
  # file from VERSION before every check (and re-seed after a successful
  # update) so an installed release is seen as installed instead of
  # triggering a same-release download/swap on every run.
  if [[ -f /var/www/filerise/VERSION ]]; then
    cp /var/www/filerise/VERSION "$HOME/.filerise" 2>/dev/null || true
  fi

  local update_rc=0
  check_for_gh_release "filerise" "error311/FileRise" "${pinned}" || update_rc=$?
  if [[ "${update_rc}" -eq 0 ]]; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # filerise-update downloads the release ZIP and its published .sha256,
    # verifies the digest before touching the running app, then swaps the
    # code in /var/www/filerise (preserving config/config.php) and restarts
    # Apache. Data dirs (/var/www/uploads, users, metadata) live outside the
    # app dir and are never touched by an update.
    if ! $STD /usr/local/bin/filerise-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "Updating ${APP} failed; previous installation left in place (see above)."
      exit 1
    fi
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    if ! systemctl start apache2; then
      msg_error "Failed to start Apache2 with the new release; check journalctl -u apache2."
      exit 1
    fi
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  elif [[ "${update_rc}" -ne 0 && "${update_rc}" -ne 1 ]]; then
    # Status 1 is the normal "no update available" result; anything else
    # (e.g. 250 unknown pin) is a failure automation must see.
    msg_error "Release check failed (exit ${update_rc}); not reporting success."
    exit "${update_rc}"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}${CL}"
echo -e "${INFO}${YW} On first visit, create the initial admin account in your browser.${CL}"
