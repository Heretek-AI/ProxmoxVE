#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://cyberpanel.net | Github: https://github.com/usmannasir/cyberpanel

APP="CyberPanel"
var_tags="${var_tags:-hosting;webserver}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-15}"
var_os="${var_os:-ubuntu}"
var_version="${var_version:-24.04}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /usr/local/CyberCP ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Upstream `cyberpanel upgrade` (cli/cyberPanel.py) and
  # /usr/bin/cyberpanel_utility both discard the upgrade result: the
  # utility ignores download/execution failures and exits zero via its
  # final `rm -f` + bare `exit`. Download and run upstream's
  # cyberpanel_upgrade.sh directly with checked results instead (the
  # installer itself refuses to run over an existing installation).
  # The CN mirror selection mirrors cyberpanel_utility.sh.
  msg_info "Updating ${APP}"
  local upgrade_url="https://raw.githubusercontent.com/usmannasir/cyberpanel/stable/cyberpanel_upgrade.sh"
  local server_country=""
  # shellcheck disable=SC2312 # helper failure is intentionally non-fatal here
  server_country="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 5 "https://cyberpanel.sh/?country" 2>/dev/null || true)"
  if [[ "$server_country" == "CN" ]]; then
    upgrade_url="https://gitee.com/qtwrk/cyberpanel/raw/stable/cyberpanel_upgrade.sh"
  fi
  local upgrade_tmpdir upgrade_script
  upgrade_tmpdir="$(mktemp -d)"
  upgrade_script="${upgrade_tmpdir}/cyberpanel_upgrade.sh"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --remove-on-error -o "$upgrade_script" "$upgrade_url"; then
    rm -rf "$upgrade_tmpdir"
    msg_error "Failed to download ${APP} upgrade script; no update ran. Re-run update to retry."
    exit 1
  fi
  if ! bash "$upgrade_script"; then
    rm -rf "$upgrade_tmpdir"
    msg_error "${APP} upgrade failed; see the upgrade output above and /var/log/cyberpanel_upgrade_debug.log. Re-run update to retry."
    exit 1
  fi
  rm -rf "$upgrade_tmpdir"
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:8090${CL}"
