#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/3proxy/3proxy

APP="3proxy"
var_tags="${var_tags:-network;proxy}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# and lowercasing, which for "3proxy" happens to yield the right slug;
# pin it explicitly AFTER variables() (ct/otel-collector.sh pattern)
# so core always resolves install/3proxy-install.sh.
NSAPP="3proxy"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/3proxy/3proxy.cfg ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Download and checksum-verify the pinned upstream .deb BEFORE
  # touching the running service, so a failed transfer or
  # verification leaves the running 3proxy untouched. dpkg
  # replaces the binaries while the old process keeps running;
  # only the restart below switches to them. The operator config
  # at /etc/3proxy/3proxy.cfg is never touched by the update:
  # dpkg is run with --force-confold so any conffile prompt is
  # answered with "keep the existing file".
  local PROXY3_VERSION="1.0.5"
  local PROXY3_SHA256_AMD64="40c7a0b1c96787585a87212ab9d3bd6903aae3cfb01b9522aec43d8e9dad2da9"
  local PROXY3_SHA256_ARM64="94185a8ca01d5536e3e569b64b51145dd3f4535f400b38e7b1bd85aa942c0ea2"
  local PROXY3_ARCH PROXY3_SHA256 PROXY3_DEB PROXY3_URL PROXY3_TMP
  case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
  amd64)
    PROXY3_ARCH="x86_64"
    PROXY3_SHA256="$PROXY3_SHA256_AMD64"
    ;;
  arm64)
    PROXY3_ARCH="arm64"
    PROXY3_SHA256="$PROXY3_SHA256_ARM64"
    ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"; exit 1
    ;;
  esac

  PROXY3_DEB="3proxy-${PROXY3_VERSION}.${PROXY3_ARCH}.deb"
  PROXY3_URL="https://github.com/3proxy/3proxy/releases/download/${PROXY3_VERSION}/${PROXY3_DEB}"
  PROXY3_TMP="$(mktemp -d)"
  msg_info "Downloading 3proxy ${PROXY3_VERSION} (${PROXY3_ARCH})"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${PROXY3_TMP}/${PROXY3_DEB}" "$PROXY3_URL"
  if ! echo "${PROXY3_SHA256}  ${PROXY3_TMP}/${PROXY3_DEB}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${PROXY3_DEB}; refusing to update."
    rm -rf "$PROXY3_TMP"
    exit 1
  fi
  msg_ok "Verified 3proxy package checksum"

  msg_info "Installing 3proxy ${PROXY3_VERSION}"
  if ! dpkg -i --force-confold "${PROXY3_TMP}/${PROXY3_DEB}"; then
    msg_error "dpkg failed to install ${PROXY3_DEB}; the running service was not restarted."
    rm -rf "$PROXY3_TMP"
    exit 1
  fi
  $STD apt-get install -f -y
  rm -rf "$PROXY3_TMP"
  msg_ok "Installed 3proxy ${PROXY3_VERSION}"

  msg_info "Restarting 3proxy Service"
  if ! systemctl restart 3proxy; then
    msg_error "Failed to restart 3proxy ${PROXY3_VERSION}. Check: journalctl -u 3proxy"
    exit 1
  fi
  msg_ok "Restarted 3proxy Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}HTTP proxy (unauthenticated by default):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3128${CL}"
echo -e "${INFO}${YW}SOCKS5 proxy (unauthenticated by default):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:1080${CL}"
echo -e "${INFO}${YW}Keep ports 3128/1080 on a trusted network only. Add users/auth strong in /etc/3proxy/3proxy.cfg before exposing 3proxy beyond your LAN.${CL}"
