#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/grafana/alloy

APP="Grafana Alloy"
var_tags="${var_tags:-monitoring;telemetry;observability}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/grafana-alloy-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="grafana-alloy"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' alloy 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/grafana/alloy/releases/latest | jq -r .tag_name)"
  CURRENT="$(dpkg-query -W -f='${Version}' alloy 2>/dev/null || echo '')"
  if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
    msg_error "Could not determine the latest ${APP} release"
    exit 1
  fi
  if [[ "${CURRENT%%-*}" == "${RELEASE#v}" ]]; then
    msg_ok "No update required. ${APP} is already at ${CURRENT}"
    exit
  fi

  ARCH="$(dpkg --print-architecture)"
  case "$ARCH" in
  amd64 | arm64) ;;
  *)
    msg_error "Unsupported architecture: ${ARCH} (supported: amd64, arm64)"
    exit 1
    ;;
  esac

  msg_info "Updating ${APP} to ${RELEASE}"
  DEB_NAME="alloy-${RELEASE#v}-1.${ARCH}.deb"
  DEB="/tmp/${DEB_NAME}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$DEB" "https://github.com/grafana/alloy/releases/download/${RELEASE}/${DEB_NAME}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /tmp/alloy-SHA256SUMS "https://github.com/grafana/alloy/releases/download/${RELEASE}/SHA256SUMS"
  EXPECTED_SHA="$(grep " ${DEB_NAME}\$" /tmp/alloy-SHA256SUMS | awk '{print $1}')"
  ACTUAL_SHA="$(sha256sum "$DEB" | awk '{print $1}')"
  if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
    msg_error "Checksum mismatch for ${APP} package; aborting update"
    rm -f "$DEB" /tmp/alloy-SHA256SUMS
    exit 1
  fi
  rm -f /tmp/alloy-SHA256SUMS
  DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "$DEB"
  rm -f "$DEB"
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:12345${CL}"
echo -e "${INFO}${YW} Config: /etc/alloy/config.alloy (ships the upstream sample — it collects host metrics but forwards nowhere until you add a destination such as prometheus.remote_write or loki).${CL}"
echo -e "${INFO}${YW} The web UI/debug server has no authentication — keep port 12345 on a trusted LAN/VPN only.${CL}"
