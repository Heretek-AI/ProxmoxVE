#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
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

  local install_dir="/opt/archisteamfarm"

  if [[ ! -x "${install_dir}/ArchiSteamFarm" ]]; then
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

    # Fetch, verify and stage the new tree BEFORE stopping the service, so a
    # network/checksum failure leaves the running service untouched (and
    # downtime is just the tree swap). catch_errors enables set -E, so a
    # bare curl failure here aborts via the ERR trap without ever stopping.
    msg_info "Downloading ${APP} ${release}"
    if ! curl -fsSL --proto '=https' --proto-redir '=https' -o "${tmpdir}/${asset}" "${base_url}/${asset}" ||
      ! curl -fsSL --proto '=https' --proto-redir '=https' -o "${tmpdir}/SHA512SUMS" "${base_url}/SHA512SUMS"; then
      msg_error "Download of ${APP} ${release} failed - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Downloaded ${APP} ${release}"

    msg_info "Verifying SHA512 checksum"
    expected="$(awk -v file="${asset}" '$2 == file {print $1}' "${tmpdir}/SHA512SUMS")"
    actual="$(sha512sum "${tmpdir}/${asset}" | awk '{print $1}')"
    if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
      msg_error "SHA512 mismatch for ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Verified SHA512 checksum"

    msg_info "Updating ${APP}"
    if ! unzip -q "${tmpdir}/${asset}" -d "${stage}"; then
      msg_error "Failed to unpack ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    chmod +x "${stage}/ArchiSteamFarm"
    msg_ok "Updated ${APP}"

    # From here the service is stopped: every non-success exit must start it
    # again. Each mutation below is guarded (no bare commands under the
    # set -E from catch_errors, which would abort via the ERR trap without
    # restarting), and no trap is replaced -- the core ERR/EXIT handlers
    # installed by catch_errors stay untouched on every path.
    msg_info "Stopping Service"
    if ! systemctl stop archisteamfarm; then
      msg_error "Failed to stop ${APP} service - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Stopped Service"

    # Preserve user configuration (ASF.json, bot configs and databases) only
    # AFTER the service has stopped. Copying it while ASF was still running
    # lost any operator save made after that copy but before the stop, when
    # the staged tree replaced the live one (and the previous tree holding
    # the save was deleted).
    # ASF is stopped now, so this copy sees the final on-disk config; cp -a
    # also preserves the live config file modes (e.g. 600 on ASF.json).
    if [[ -d "${install_dir}/config" ]]; then
      if ! mkdir -p "${stage}/config" || ! cp -a "${install_dir}/config/." "${stage}/config/"; then
        msg_error "Failed to preserve config - aborting update, existing installation untouched"
        rm -rf "${tmpdir}" "${stage}" "${prevdir}"
        systemctl start archisteamfarm
        exit 1
      fi
    fi

    if ! mv "${install_dir}" "${prevdir}/tree"; then
      msg_error "Failed to stage previous ${APP} tree - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      systemctl start archisteamfarm
      exit 1
    fi
    if ! mv "${stage}" "${install_dir}"; then
      mv "${prevdir}/tree" "${install_dir}"
      msg_error "Failed to install updated ${APP} - previous installation restored"
      rm -rf "${tmpdir}" "${prevdir}"
      systemctl start archisteamfarm
      exit 1
    fi
    if ! chown -R archisteamfarm:archisteamfarm "${install_dir}"; then
      msg_error "Failed to fix ownership of updated ${APP} - previous installation restored"
      rm -rf "${install_dir}"
      mv "${prevdir}/tree" "${install_dir}"
      rm -rf "${tmpdir}" "${prevdir}"
      systemctl start archisteamfarm
      exit 1
    fi
    if ! printf '%s\n' "${release#v}" >"$HOME/.archisteamfarm"; then
      msg_error "Failed to record updated ${APP} version - previous installation restored"
      rm -rf "${install_dir}"
      mv "${prevdir}/tree" "${install_dir}"
      rm -rf "${tmpdir}" "${prevdir}"
      systemctl start archisteamfarm
      exit 1
    fi
    rm -rf "${tmpdir}" "${prevdir}"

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
echo -e "${INFO}${YW}IPC/GUI is enabled by default (installer seeds \"IPC\": true) on localhost:1242 only, so reach it inside the container or over SSH port forwarding (ssh -L 1242:127.0.0.1:1242).${CL}"
echo -e "${INFO}${YW}For network access, set IPCPassword and add config/IPC.config with a Kestrel endpoint; otherwise keep using SSH port forwarding.${CL}"
