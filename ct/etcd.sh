#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://etcd.io/

APP="etcd"
var_tags="${var_tags:-database;etcd;distributed-configuration}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/systemd/system/etcd.service ]]; then
    msg_error "[etcd] No Installation Found!"
    exit
  fi

  msg_info "Stopping etcd Service"
  systemctl stop etcd
  msg_ok "Stopped etcd Service"

  # Download and checksum-verify the pinned release (same versions and
  # SHA256 sums as install/etcd-install.sh), then swap the binaries in
  # place. The data directory is never touched by an update.
  local ETCD_VERSION="3.7.4"
  local ETCD_SHA256_AMD64="a0d47d07d081c12611fe69dc81a16ae8dd758401c0fe3a83d508823a1dac558e"
  local ETCD_SHA256_ARM64="3f5d12a3b4119141bd5bc80a0a895100d049d6c85a2c76b1bb767204a899024a"
  local ETCD_ARCH ETCD_SHA256
  case "$(uname -m)" in
  x86_64)
    ETCD_ARCH="amd64"
    ETCD_SHA256="$ETCD_SHA256_AMD64"
    ;;
  aarch64)
    ETCD_ARCH="arm64"
    ETCD_SHA256="$ETCD_SHA256_ARM64"
    ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"; exit 1
    ;;
  esac

  local ETCD_TARBALL="etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}.tar.gz"
  local ETCD_TMP
  ETCD_TMP="$(mktemp -d)"
  msg_info "Downloading etcd ${ETCD_VERSION}"
  curl -fsSL -o "${ETCD_TMP}/${ETCD_TARBALL}" \
    "https://github.com/etcd-io/etcd/releases/download/v${ETCD_VERSION}/${ETCD_TARBALL}"
  if ! echo "${ETCD_SHA256}  ${ETCD_TMP}/${ETCD_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${ETCD_TARBALL}. Restarting the previous version."
    rm -rf "$ETCD_TMP"
    systemctl start etcd
    exit 1
  fi
  tar -xzf "${ETCD_TMP}/${ETCD_TARBALL}" -C /opt/etcd --strip-components=1 \
    "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcd" \
    "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcdctl" \
    "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcdutl"
  rm -rf "$ETCD_TMP"
  msg_ok "Updated etcd to ${ETCD_VERSION}"

  msg_info "Starting etcd Service"
  systemctl start etcd
  msg_ok "Started etcd Service"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}etcd client endpoint (no authentication or TLS by default):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:2379${CL}"
echo -e "${INFO}${YW}Keep ports 2379/2380 on a trusted network only. Enable auth and TLS before exposing etcd beyond your LAN.${CL}"
