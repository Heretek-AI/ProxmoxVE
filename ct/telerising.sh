#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sunsettrack4/telerising-api

APP="Telerising"
var_tags="${var_tags:-media;iptv;streaming;zattoo}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-5}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# Resolve the upstream release asset and its expected SHA256 for the given
# version/arch. Upstream (sunsettrack4/telerising-api) publishes no checksum
# file, so known-good hashes are pinned here (and in the installer) per
# version+asset; a version without a pin is refused unless the operator
# supplies TELERISING_SHA256. Prints "<asset> <sha256>" on stdout.
telerising_asset() {
  local version="$1" asset expected=""
  case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
  amd64 | x86_64) asset="telerising-v${version}_x86-64_linux.zip" ;;
  arm64 | aarch64) asset="telerising-v${version}_arm64_raspbian.zip" ;;
  *)
    return 1
    ;;
  esac
  case "${version}:${asset}" in
  "0.14.9:telerising-v0.14.9_x86-64_linux.zip") expected="4c11ca3392ff6182f413322628c4b01209dc92e84cdb444488e268cfdc2681ea" ;;
  "0.14.9:telerising-v0.14.9_arm64_raspbian.zip") expected="3a716403694b75e80953dedcd4770ef5859e3f173e1dff4e01ee752302d429d1" ;;
  *)
    # Unpinned combination (Sonar shell:S131): expected stays empty
    # and the guard below takes TELERISING_SHA256 or refuses.
    ;;
  esac
  if [[ -z "${expected}" ]]; then
    if [[ -n "${TELERISING_SHA256:-}" ]]; then
      expected="${TELERISING_SHA256}"
    else
      return 1
    fi
  fi
  [[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s %s\n' "${asset}" "${expected}"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local install_dir="/opt/telerising"
  local version_file="$HOME/.telerising"

  # Shared update failure steps (Sonar shell:S1192 hoisted the repeated
  # literals): pre-stop failures only clean the staging dirs; post-stop
  # failures restore the previous tree, restart the service and exit 1.
  # Both helpers read update_script's locals via dynamic scope and are
  # only called from inside the release-check block below.
  telerising_cleanup_tmp() {
    rm -rf "${tmpdir}" "${stage}" "${prevdir}"
  }
  telerising_restore_previous() {
    rm -rf "${install_dir}"
    mv "${prevdir}/tree" "${install_dir}"
    rm -rf "${tmpdir}" "${prevdir}"
    systemctl start telerising
    exit 1
  }

  if [[ ! -x "${install_dir}/api" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "telerising" "sunsettrack4/telerising-api"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local version="${release#v}"
    local resolved tmpdir stage prevdir asset expected actual state_file prev_version="" telerising_ready telerising_deadline
    tmpdir="$(mktemp -d)"
    stage="$(mktemp -d /opt/.telerising-new.XXXXXX)"
    prevdir="$(mktemp -d /opt/.telerising-prev.XXXXXX)"

    resolved="$(telerising_asset "${version}")" || {
      msg_error "No pinned SHA256 for Telerising API ${release} on this architecture - refusing to update unverified. Set TELERISING_SHA256 to the release zip hash after verifying it yourself; it must match the upstream release ${release} zip for this architecture."
      telerising_cleanup_tmp
      exit 1
    }
    asset="${resolved%% *}"
    expected="${resolved#* }"
    local base_url="https://github.com/sunsettrack4/telerising-api/releases/download/${release}"

    # Fetch, verify and stage the new tree BEFORE stopping the service, so a
    # network/checksum failure leaves the running service untouched (and
    # downtime is just the tree swap). catch_errors enables set -E, so a
    # bare curl failure here aborts via the ERR trap without ever stopping.
    msg_info "Downloading ${APP} ${release}"
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 -o "${tmpdir}/${asset}" "${base_url}/${asset}"; then
      msg_error "Download of ${APP} ${release} failed - aborting update, existing installation untouched"
      telerising_cleanup_tmp
      exit 1
    fi
    msg_ok "Downloaded ${APP} ${release}"

    msg_info "Verifying SHA256 checksum"
    actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
    if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
      msg_error "SHA256 mismatch for ${asset} - aborting update, existing installation untouched"
      telerising_cleanup_tmp
      exit 1
    fi
    msg_ok "Verified SHA256 checksum"

    msg_info "Updating ${APP}"
    if ! unzip -q "${tmpdir}/${asset}" -d "${stage}"; then
      msg_error "Failed to unpack ${asset} - aborting update, existing installation untouched"
      telerising_cleanup_tmp
      exit 1
    fi
    if [[ ! -x "${stage}/telerising/api" ]]; then
      msg_error "Release zip has no telerising/api binary - aborting update, existing installation untouched"
      telerising_cleanup_tmp
      exit 1
    fi
    chmod +x "${stage}/telerising/api"
    msg_ok "Updated ${APP}"

    # From here the service is stopped: every non-success exit must start it
    # again. Each mutation below is guarded (no bare commands under the
    # set -E from catch_errors, which would abort via the ERR trap without
    # restarting), and no trap is replaced -- the core ERR/EXIT handlers
    # installed by catch_errors stay untouched on every path.
    msg_info "Stopping Service"
    if ! systemctl stop telerising; then
      msg_error "Failed to stop ${APP} service - aborting update, existing installation untouched"
      telerising_cleanup_tmp
      exit 1
    fi
    msg_ok "Stopped Service"

    # Preserve operator state (settings, provider token and provider
    # cookies) only AFTER the service has stopped. Copying it while
    # Telerising was still running lost any operator save made after that
    # copy but before the stop, when the staged tree replaced the live one
    # (and the previous tree holding the save was deleted).
    if [[ -d "${install_dir}/cookie_files" ]]; then
      if ! mkdir -p "${stage}/telerising/cookie_files" || ! cp -a "${install_dir}/cookie_files/." "${stage}/telerising/cookie_files/"; then
        msg_error "Failed to preserve cookie_files - aborting update, existing installation untouched"
        telerising_cleanup_tmp
        systemctl start telerising
        exit 1
      fi
    fi
    for state_file in "${install_dir}"/settings.json "${install_dir}"/token.json "${install_dir}"/*.sqlite3; do
      [[ -e "${state_file}" ]] || continue
      if ! cp -a "${state_file}" "${stage}/telerising/"; then
        msg_error "Failed to preserve ${state_file##*/} - aborting update, existing installation untouched"
        telerising_cleanup_tmp
        systemctl start telerising
        exit 1
      fi
    done

    if ! mv "${install_dir}" "${prevdir}/tree"; then
      msg_error "Failed to stage previous ${APP} tree - aborting update, existing installation untouched"
      telerising_cleanup_tmp
      systemctl start telerising
      exit 1
    fi
    if ! mv "${stage}/telerising" "${install_dir}"; then
      msg_error "Failed to install updated ${APP} - previous installation restored"
      telerising_restore_previous
    fi
    rm -rf "${stage}"
    if ! chown -R telerising:telerising "${install_dir}"; then
      msg_error "Failed to fix ownership of updated ${APP} - previous installation restored"
      telerising_restore_previous
    fi
    if [[ -f "${version_file}" ]]; then
      prev_version="$(cat "${version_file}")"
    fi
    if ! printf '%s\n' "${version}" >"${version_file}"; then
      msg_error "Failed to record updated ${APP} version - previous installation restored"
      telerising_restore_previous
    fi

    # Retain the previous tree (and its version marker) until the new
    # service is confirmed running: Type=simple can let `systemctl
    # start` succeed before a broken new binary exits, so poll
    # is-active on a bounded deadline and restore on failure instead
    # of deleting the only fallback and recording a broken update.
    msg_info "Starting Service"
    telerising_ready=0
    if systemctl start telerising; then
      telerising_deadline=$((SECONDS + 30))
      while ((SECONDS < telerising_deadline)); do
        if systemctl is-active --quiet telerising; then
          telerising_ready=1
          break
        fi
        sleep 1
      done
    fi
    if [[ "${telerising_ready}" -ne 1 ]]; then
      msg_error "Updated ${APP} service did not start - restoring previous installation"
      systemctl stop telerising 2>/dev/null || true
      rm -rf "${install_dir}"
      mv "${prevdir}/tree" "${install_dir}"
      if [[ -n "${prev_version}" ]]; then
        printf '%s\n' "${prev_version}" >"${version_file}"
      else
        rm -f "${version_file}"
      fi
      rm -rf "${tmpdir}" "${prevdir}"
      if ! systemctl start telerising; then
        msg_error "Failed to restart previous ${APP} service - check: journalctl -u telerising"
      fi
      exit 1
    fi
    msg_ok "Started Service"
    rm -rf "${tmpdir}" "${prevdir}"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less on purpose: Telerising serves plain HTTP on 5000, and a
# bare host:port keeps this banner free of any clear-text scheme
# literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:5000${CL}"
echo -e "${INFO}${YW} On first visit you are redirected to /signup - create the admin account there, then add your provider (Zattoo / Blue TV / Sky CH) credentials in the web UI.${CL}"
