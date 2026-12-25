#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ddev/ddev

APP="DDEV"
var_tags="${var_tags:-development;docker;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# DDEV runs its projects in Docker. Docker-in-LXC works unprivileged with
# nesting enabled (the upstream Docker CT defaults the same way), so the
# container stays unprivileged: privileged mode would map container root to
# host root for no functional gain. Set var_unprivileged=0 before creation
# only as a fallback if the Docker daemon fails to start on an old kernel.
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! command -v ddev >/dev/null 2>&1; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  RELEASE=$(get_latest_github_release "ddev/ddev")
  case "$(dpkg --print-architecture)" in
  amd64 | arm64) DEB_ARCH=$(dpkg --print-architecture) ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture)"
    exit 1
    ;;
  esac
  DDEV_DEB="ddev_${RELEASE}_linux_${DEB_ARCH}.deb"
  TMP_DIR=$(mktemp -d)
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$TMP_DIR/$DDEV_DEB" "https://github.com/ddev/ddev/releases/download/v${RELEASE}/$DDEV_DEB"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$TMP_DIR/checksums.txt" "https://github.com/ddev/ddev/releases/download/v${RELEASE}/checksums.txt"
  EXPECTED=$(awk -v f="$DDEV_DEB" '$2 == f {print $1}' "$TMP_DIR/checksums.txt")
  ACTUAL=$(sha256sum "$TMP_DIR/$DDEV_DEB" | awk '{print $1}')
  if [[ -z "$EXPECTED" || "$EXPECTED" != "$ACTUAL" ]]; then
    msg_error "Checksum verification failed for $DDEV_DEB"
    rm -rf "$TMP_DIR"
    exit 1
  fi
  $STD apt-get install -y "$TMP_DIR/$DDEV_DEB"
  rm -rf "$TMP_DIR"
  msg_ok "Updated ${APP} to ${RELEASE}"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Enter the container and switch to the ${CL}${BGN}ddev${CL}${YW} user (never run ddev as root or with sudo):${CL}"
echo -e "${TAB}${BGN}pct enter ${CTID}${CL}"
echo -e "${TAB}${BGN}su - ddev${CL}"
echo -e "${INFO}${YW} Docker is installed and running. Start a project with:${CL}"
echo -e "${TAB}${BGN}mkdir -p ~/my-site && cd ~/my-site && ddev config${CL}"
