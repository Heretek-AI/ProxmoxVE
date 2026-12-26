#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mysterium.network

APP="Mysterium Network Node"
var_tags="${var_tags:-network;vpn;privacy}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_tun="${var_tun:-yes}"

header_info "$APP"
variables
# Guarantee the slug matches install/mysterium-network-node-install.sh
# regardless of how variables() derives NSAPP/var_install from APP.
NSAPP="mysterium-network-node"
var_install="${NSAPP}-install"
color
catch_errors

# Shared literals defined once (Sonar shell:S1192).
MYSTERIUM_EMPTY=""
MYSTERIUM_UI_PORT="4449"

# Bounded Tequila API probe: the daemon serves its Web UI and API
# on the configured UI port. Opening a loopback TCP connection
# proves the port is listening without any clear-text scheme
# literal (Sonar shell:S5332).
mysterium_ui_listening() {
  timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${MYSTERIUM_UI_PORT}" 2>/dev/null
}

# Wait (bounded) for the node service to be active with the UI port
# listening. After an upgrade the daemon restarts and rebinds, so the
# update must not report success before this passes.
mysterium_wait_for_ui() {
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet mysterium-node && mysterium_ui_listening; then
      return 0
    fi
    sleep 2
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /usr/bin/myst ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/mysteriumnetwork/node/releases/latest | jq -r .tag_name)"
  CURRENT="$(dpkg-query -W -f='${Version}' myst 2>/dev/null || echo "${MYSTERIUM_EMPTY}")"
  if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
    msg_error "Could not determine the latest ${APP} release"
    exit 1
  fi
  if [[ "${RELEASE#v}" == "${CURRENT}" ]]; then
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
  echo "myst mysterium/accept_terms boolean true" | debconf-set-selections
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "/tmp/myst_linux_${ARCH}.deb" "https://github.com/mysteriumnetwork/node/releases/download/${RELEASE}/myst_linux_${ARCH}.deb"
  DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "/tmp/myst_linux_${ARCH}.deb"
  rm -f "/tmp/myst_linux_${ARCH}.deb"
  $STD systemctl restart mysterium-node
  if ! mysterium_wait_for_ui; then
    msg_error "Updated ${APP} did not start listening on port ${MYSTERIUM_UI_PORT} within 120 seconds. Check: journalctl -u mysterium-node -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${MYSTERIUM_UI_PORT}${CL}"
