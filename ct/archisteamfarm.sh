#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/JustArchiNET/ArchiSteamFarm

APP="ArchiSteamFarm"
var_tags="${var_tags:-gaming;steam;bot}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/archisteamfarm/ArchiSteamFarm ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "archisteamfarm" "JustArchiNET/ArchiSteamFarm"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local asset="ASF-linux-$(arch_resolve "x64" "arm64").zip"
    local base_url="https://github.com/JustArchiNET/ArchiSteamFarm/releases/download/${release}"
    local tmpdir stage prevdir expected actual
    tmpdir="$(mktemp -d)"
    stage="$(mktemp -d /opt/.archisteamfarm-new.XXXXXX)"
    prevdir="$(mktemp -d /opt/.archisteamfarm-prev.XXXXXX)"

    msg_info "Stopping Service"
    systemctl stop archisteamfarm
    msg_ok "Stopped Service"

    msg_info "Downloading ${APP} ${release}"
    curl -fsSL -o "${tmpdir}/${asset}" "${base_url}/${asset}"
    curl -fsSL -o "${tmpdir}/SHA512SUMS" "${base_url}/SHA512SUMS"
    msg_ok "Downloaded ${APP} ${release}"

    msg_info "Verifying SHA512 checksum"
    expected="$(awk -v file="${asset}" '$2 == file {print $1}' "${tmpdir}/SHA512SUMS")"
    actual="$(sha512sum "${tmpdir}/${asset}" | awk '{print $1}')"
    if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
      msg_error "SHA512 mismatch for ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      systemctl start archisteamfarm
      exit 1
    fi
    msg_ok "Verified SHA512 checksum"

    msg_info "Updating ${APP}"
    if ! unzip -q "${tmpdir}/${asset}" -d "${stage}"; then
      msg_error "Failed to unpack ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      systemctl start archisteamfarm
      exit 1
    fi
    # Preserve user configuration (ASF.json, bot configs and databases)
    if [[ -d /opt/archisteamfarm/config ]]; then
      cp -a /opt/archisteamfarm/config/. "${stage}/config/"
    fi
    chmod +x "${stage}/ArchiSteamFarm"
    mv /opt/archisteamfarm "${prevdir}/tree"
    if ! mv "${stage}" /opt/archisteamfarm; then
      mv "${prevdir}/tree" /opt/archisteamfarm
      msg_error "Failed to install updated ${APP} - previous installation restored"
      rm -rf "${tmpdir}" "${prevdir}"
      exit 1
    fi
    chown -R archisteamfarm:archisteamfarm /opt/archisteamfarm
    printf '%s\n' "${release#v}" >"$HOME/.archisteamfarm"
    rm -rf "${tmpdir}" "${prevdir}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start archisteamfarm
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Configuration directory: /opt/archisteamfarm/config${CL}"
echo -e "${INFO}${YW}Edit config/ASF.json and add bot configs there. They contain your Steam credentials - keep them private.${CL}"
echo -e "${INFO}${YW}IPC/GUI is disabled by default. Set \"IPC\": true in config/ASF.json to enable it on port 1242, then restart the service.${CL}"
