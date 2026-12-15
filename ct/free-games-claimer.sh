#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/vogler/free-games-claimer

APP="Free Games Claimer"
var_tags="${var_tags:-gaming;automation;games}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/free-games-claimer-install.sh regardless
# of how variables() derives NSAPP/var_install from APP (lowercase + remove
# spaces would give "freegamesclaimer" and 404). Same override as
# ct/cron-job.sh; verified by the dockur E2E run on this PR.
NSAPP="free-games-claimer"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local install_dir="/opt/free-games-claimer"
  local app_home="/var/lib/free-games-claimer"
  local updater="/usr/local/bin/free-games-claimer-update"

  if [[ ! -x "${updater}" || ! -d "${install_dir}/node_modules" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # The helper fetches the pinned upstream commit tarball, installs and
  # probes it in staging, then swaps it in while your data/ directory
  # (config.env with store credentials, browser profile/cookies and
  # claimed-games JSON) is preserved. If the helper fails, it restores
  # the previous tree itself; the timer is left as-is either way.
  msg_info "Updating ${APP}"
  if ! $STD "${updater}"; then
    msg_error "Updating ${APP} failed; check journalctl -u free-games-claimer-update"
    exit 1
  fi
  msg_ok "Updated ${APP}"

  # Re-enable the daily timer after an update so a claim run cannot be
  # silently missed because the timer was left stopped.
  msg_info "Enabling daily claim timer"
  if ! systemctl enable --now free-games-claimer.timer 2>/dev/null; then
    msg_warn "Could not enable free-games-claimer.timer - enable it with: systemctl enable --now free-games-claimer.timer"
  else
    msg_ok "Enabled daily claim timer"
  fi
  # app_home is the playwright cache HOME the helper and service share;
  # referenced here so a moved install tree is visible in one place.
  : "${app_home}"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}No web interface: this is a headless daily claim job (systemd timer).${CL}"
echo -e "${INFO}${YW}Before the first run, fill in your store logins in /opt/free-games-claimer/data/config.env (mode 600, never committed):${CL}"
echo -e "${INFO}${YW}  pct exec <CTID> -- nano /opt/free-games-claimer/data/config.env${CL}"
echo -e "${INFO}${YW}Then run one claim now:  pct exec <CTID> -- systemctl start free-games-claimer.service${CL}"
echo -e "${INFO}${YW}Logs: journalctl -u free-games-claimer.service -f   Timer: systemctl list-timers free-games-claimer.timer${CL}"
