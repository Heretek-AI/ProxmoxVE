#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chaitin/SafeLine

APP="SafeLine WAF"
var_tags="${var_tags:-security;waf;proxy}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# SafeLine's tengine container uses host networking and the nested Docker
# daemon must create bridges and iptables rules in this container's network
# namespace exactly as it would on the bare-metal Docker host upstream
# documents. Upstream therefore expects a privileged environment for the
# data plane, but this script defaults to an unprivileged LXC so nested
# Docker stays best-effort and least-privilege: the management console on
# 9443 (published by compose) works either way. If tengine cannot start
# with host networking inside the unprivileged container, recreate it
# privileged (var_unprivileged=0) — then treat the container as
# host-equivalent, give it a dedicated network segment, and firewall the
# management port (9443) to trusted sources only; only the WAF listeners
# (80/443) face untrusted clients.
var_unprivileged="${var_unprivileged:-1}"
# SafeLine CE (-g) images are published for linux/amd64 only; ARM64 needs
# upstream Pro images, which this script does not deploy.
var_arm64="${var_arm64:-no}"

# Only exported variables reach the install script through lxc-attach. The
# version exports empty on purpose: the install script supplies its pinned
# release default, and an empty var_safeline_waf_version inside the container
# means "latest" to update_script — a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script.
export var_safeline_waf_version="${var_safeline_waf_version:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("safelinewaf-install"); set them explicitly AFTER variables()
# so core always resolves install/safeline-waf-install.sh
# (cf. ct/bettershift.sh, ct/fluxer.sh).
NSAPP="safeline-waf"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/safeline-waf/compose.yaml || ! -x /usr/local/bin/safeline-waf-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # safeline-waf-update rewrites only IMAGE_TAG in /opt/safeline-waf/.env (the
  # PostgreSQL password and the rest of the operator config in that file
  # are never touched), pulls the new images, restarts the systemd unit
  # and polls the management API; the tag is rolled back if the new
  # release never becomes healthy.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/safeline-waf-update "${var_safeline_waf_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u safeline-waf -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Management console (HTTPS, complete first-run setup there):%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%shttps://%s:9443%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_waf '%s%s WAF listeners 80/443 belong to this container; point each protected domain at it and add the application in the console.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_waf}"
printf -v _cs_priv '%s%s Privileged container: firewall port 9443 to trusted sources only.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_priv}"
