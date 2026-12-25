#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chiefonboarding/ChiefOnboarding

APP="ChiefOnboarding"
var_tags="${var_tags:-hr;onboarding;employees}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Upstream publishes the chiefonboarding/chiefonboarding Docker image for
# linux/amd64 only (verified against the v2.5.3 manifest on Docker Hub);
# the app is deployed via Docker inside the LXC.
var_arm64="${var_arm64:-no}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_chiefonboarding_version="${var_chiefonboarding_version:-v2.5.3}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("chiefonboarding-install"); set them explicitly AFTER
# variables() so core always resolves install/chiefonboarding-install.sh
# (cf. ct/bettershift.sh, ct/freqtrade.sh).
NSAPP="chiefonboarding"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/chiefonboarding/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_chiefonboarding_version:-}" && "${var_chiefonboarding_version}" != "latest" ]]; then
    pinned="v${var_chiefonboarding_version#v}"
  fi

  if check_for_gh_release "chiefonboarding" "chiefonboarding/ChiefOnboarding" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/chiefonboarding-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u chiefonboarding -n 50"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line. ChiefOnboarding is served over plain HTTP on 8000
# (put a TLS reverse proxy in front beyond a trusted LAN, per the
# catalogue notes), so the address is printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:8000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_setup '%s%s First run: open the URL above and complete the /setup/ screen to create your organisation and admin account. No default credentials are created.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_setup}"
printf -v _cs_conf '%s%s Config (SECRET_KEY and database password inside, mode 0600): /opt/chiefonboarding/.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
