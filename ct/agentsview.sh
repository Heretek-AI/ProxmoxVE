#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://agentsview.io

APP="AgentsView"
var_tags="${var_tags:-ai;coding-agents;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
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

  if [[ ! -x /opt/agentsview/agentsview ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Installing Dependencies"
  $STD apt-get install -y ca-certificates curl jq
  msg_ok "Installed Dependencies"

  msg_info "Checking for the latest ${APP} release"
  LATEST_RELEASE=$(curl -fsSL --proto '=https' --tlsv1.2 https://api.github.com/repos/kenn-io/agentsview/releases/latest | jq -r .tag_name)
  if [[ -z "$LATEST_RELEASE" || "$LATEST_RELEASE" == "null" ]]; then
    msg_error "Could not determine the latest ${APP} release"
    exit 1
  fi
  CURRENT_RELEASE=$(cat /opt/agentsview/.version 2>/dev/null || true)
  if [[ "$CURRENT_RELEASE" == "$LATEST_RELEASE" ]]; then
    msg_ok "${APP} is already at ${LATEST_RELEASE}"
    exit
  fi
  msg_ok "Latest release is ${LATEST_RELEASE}"

  msg_info "Updating ${APP} ${LATEST_RELEASE}"
  systemctl stop agentsview
  AGENTS_ARCH="$(arch_resolve "amd64" "arm64")"
  AGENTS_ARCHIVE="agentsview_${LATEST_RELEASE#v}_linux_${AGENTS_ARCH}.tar.gz"
  AGENTS_TARBALL=$(mktemp)
  AGENTS_SUMS=$(mktemp)
  curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    "https://github.com/kenn-io/agentsview/releases/download/${LATEST_RELEASE}/${AGENTS_ARCHIVE}" -o "$AGENTS_TARBALL"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "https://github.com/kenn-io/agentsview/releases/download/${LATEST_RELEASE}/SHA256SUMS" -o "$AGENTS_SUMS"
  EXPECTED_SHA256=$(grep "  ${AGENTS_ARCHIVE}$" "$AGENTS_SUMS" | cut -d' ' -f1)
  if [[ -z "$EXPECTED_SHA256" ]]; then
    rm -f "$AGENTS_TARBALL" "$AGENTS_SUMS"
    msg_error "No SHA-256 entry for ${AGENTS_ARCHIVE} in the release SHA256SUMS"
    exit 1
  fi
  echo "${EXPECTED_SHA256}  ${AGENTS_TARBALL}" | sha256sum -c --quiet - || {
    rm -f "$AGENTS_TARBALL" "$AGENTS_SUMS"
    msg_error "The ${APP} tarball does not match its SHA-256"
    exit 1
  }
  tar -xzf "$AGENTS_TARBALL" -C /opt/agentsview
  rm -f "$AGENTS_TARBALL" "$AGENTS_SUMS"
  chmod +x /opt/agentsview/agentsview
  echo "$LATEST_RELEASE" >/opt/agentsview/.version
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  systemctl start agentsview
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
printf '%s%s%shttp://%s:8080%s\n' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL}"
echo -e "${INFO}${YW} Bearer token (login): ${TAB}grep auth_token /opt/agentsview/data/config.toml${CL}"
echo -e "${INFO}${YW} Sessions are read from the agent home dirs under /opt/agentsview/home (see the AgentsView notes).${CL}"
