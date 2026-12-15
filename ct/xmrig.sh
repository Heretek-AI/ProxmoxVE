#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/xmrig/xmrig

APP="XMRig"
var_tags="${var_tags:-crypto;mining;monero;benchmark}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-6}"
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

  if [[ ! -x /opt/xmrig/xmrig ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  XMRIG_RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/xmrig/xmrig/releases/latest | jq -r '.tag_name')"
  if [[ ! "${XMRIG_RELEASE}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not determine the latest ${APP} release."
    exit 1
  fi
  XMRIG_VERSION="${XMRIG_RELEASE#v}"
  CURRENT="$(cat /opt/xmrig/VERSION 2>/dev/null || true)"
  if [[ "${XMRIG_VERSION}" == "${CURRENT}" ]]; then
    msg_ok "No update required. ${APP} is already at ${CURRENT}"
    exit
  fi

  case "$(uname -m)" in
  x86_64) ;;
  *)
    msg_error "Unsupported architecture: $(uname -m) (supported: x86_64)"
    exit 1
    ;;
  esac
  XMRIG_ASSET="xmrig-${XMRIG_VERSION}-linux-static-x64.tar.gz"
  XMRIG_BASE="https://github.com/xmrig/xmrig/releases/download/${XMRIG_RELEASE}"
  # CR-class (daemon): fetch and checksum-verify the new release BEFORE
  # stopping the service, so a failed download leaves the running install
  # untouched.
  XMRIG_WORK="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 300 \
    -o "${XMRIG_WORK}/SHA256SUMS" "${XMRIG_BASE}/SHA256SUMS" || {
      msg_error "Failed to download ${APP} checksums."
      rm -rf "${XMRIG_WORK}"
      exit 1
    }
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 \
    -o "${XMRIG_WORK}/${XMRIG_ASSET}" "${XMRIG_BASE}/${XMRIG_ASSET}" || {
      msg_error "Failed to download ${APP} ${XMRIG_RELEASE}."
      rm -rf "${XMRIG_WORK}"
      exit 1
    }
  # Upstream SHA256SUMS marks the asset binary-mode ("*name" in
  # field 2), so accept the filename with or without the leading *.
  printf '%s  %s\n' "$(awk -v f="${XMRIG_ASSET}" '$2 == f || $2 == "*" f {print $1; exit}' "${XMRIG_WORK}/SHA256SUMS")" "${XMRIG_WORK}/${XMRIG_ASSET}" | sha256sum --check || {
    msg_error "${APP} checksum verification failed; keeping the current version."
    rm -rf "${XMRIG_WORK}"
    exit 1
  }
  XMRIG_STAGE="$(mktemp -d)"
  tar -xzf "${XMRIG_WORK}/${XMRIG_ASSET}" -C "${XMRIG_STAGE}" || {
    msg_error "Failed to extract the ${APP} release."
    rm -rf "${XMRIG_WORK}" "${XMRIG_STAGE}"
    exit 1
  }
  rm -rf "${XMRIG_WORK}"

  msg_info "Stopping Service"
  systemctl stop xmrig 2>/dev/null || true
  msg_ok "Stopped Service"

  install -m 0755 "${XMRIG_STAGE}/xmrig-${XMRIG_VERSION}/xmrig" /opt/xmrig/xmrig
  rm -rf "${XMRIG_STAGE}"
  printf '%s\n' "${XMRIG_VERSION}" >/opt/xmrig/VERSION
  chmod 0644 /opt/xmrig/VERSION
  msg_ok "Updated ${APP} to ${XMRIG_RELEASE}"

  # The service is intentionally NOT enabled by default (see installer):
  # only start it here when the operator already enabled it.
  if systemctl is-enabled --quiet xmrig 2>/dev/null; then
    msg_info "Starting Service"
    systemctl start xmrig
    msg_ok "Started Service"
  else
    msg_info "Service is not enabled; leaving it stopped (edit /etc/xmrig/config.json, then: systemctl enable --now xmrig)"
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Installed idle/benchmark-only: no pool is configured and the service is not enabled, so nothing mines unattended. Note: once the service is started, upstream's enforced 1% donation can connect after an idle delay even with the unchanged placeholder config (donate-level 0 is rejected by 6.27.0).${CL}"
echo -e "${INFO}${YW} Benchmark on demand:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}/opt/xmrig/xmrig --bench=1M -c /etc/xmrig/config.json${CL}"
echo -e "${INFO}${YW} To enable mining, edit /etc/xmrig/config.json (pool URL + wallet) yourself, then run: systemctl enable --now xmrig${CL}"
