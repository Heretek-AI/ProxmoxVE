#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/airdcpp-web/airdcpp-webclient

readonly CURL_HTTPS_PROTO="=https"

APP="AirDC++"
var_tags="${var_tags:-file-sharing;direct-connect;adc}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/airdcpp-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="airdcpp"
var_install="${NSAPP}-install"
color
catch_errors

# Web-UI probe: the static index is served at the root only to clients
# sending an Accept header for HTML (browsers do; a bare curl does
# not and upstream answers 404), so send it explicitly. The probe URL
# is scheme-less: curl defaults to plain HTTP on the loopback port.
airdcpp_web_probe() {
  curl -fsSL -H "Accept: text/html" --max-time 3 "127.0.0.1:5600/" 2>/dev/null | grep -q "<title>AirDC++ Web Client</title>"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local app_dir="/opt/airdcpp"
  local pin_file="${HOME:-/root}/.airdcpp-pin"
  local installed_version=""
  local latest_version=""
  local pin_sha=""
  local tmpdir=""
  local stage=""
  local prevdir="${app_dir}.prev"
  local was_active=0
  local tarball_name=""
  local version_output=""

  if [[ ! -x "${app_dir}/airdcppd" || ! -f "${app_dir}/VERSION" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  installed_version="$(tr -d '[:space:]' <"${app_dir}/VERSION")"
  if [[ ! "${installed_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Recorded ${APP} version is invalid (${installed_version}) - aborting update, existing installation untouched"
    exit 1
  fi

  # Resolve the newest upstream release and download + verify the
  # portable tarball BEFORE stopping anything, so a network or
  # checksum failure leaves the running service untouched. Upstream
  # publishes no checksum file for the tarball, so the SHA256 is
  # pinned in install/airdcpp-install.sh and recorded next to the
  # version marker (/root/.airdcpp-pin). A release newer than the pin
  # has no known-good digest: refuse rather than silently accept an
  # unverified download. To move to a new release, bump the pin in
  # install/airdcpp-install.sh AND propagate the new pin to existing
  # containers: the installer writes /root/.airdcpp-pin only at
  # install time, so existing containers keep rejecting newer
  # archives until an operator runs, inside the container, a printf
  # of the new sha256 into /root/.airdcpp-pin after verifying the
  # digest from the repository commit that bumped the pin. The
  # download URL also assumes the Web UI version equals the core
  # version (true for 2.14.0); if a future release breaks that
  # pattern the download fails and this update aborts untouched.
  latest_version="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --connect-timeout 30 --max-time 60 "https://api.github.com/repos/airdcpp-web/airdcpp-webclient/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${latest_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the latest upstream ${APP} release - aborting update, existing installation untouched"
    exit 1
  fi
  if [[ "${latest_version}" == "${installed_version}" ]]; then
    msg_ok "${APP} is already at the latest upstream release (${latest_version})"
    exit 0
  fi

  if [[ ! -f "${pin_file}" ]]; then
    msg_error "No pinned AirDC++ SHA256 recorded - aborting update, existing installation untouched"
    exit 1
  fi
  pin_sha="$(tr -d '[:space:]' <"${pin_file}")"
  if [[ ! "${pin_sha}" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Recorded AirDC++ SHA256 pin is invalid - aborting update, existing installation untouched"
    exit 1
  fi

  if systemctl is-active --quiet airdcpp; then
    was_active=1
  fi

  tmpdir="$(mktemp -d)"
  stage="$(mktemp -d /opt/.airdcpp-stage.XXXXXX)"
  chmod 0755 "${stage}"
  tarball_name="airdcpp_${latest_version}_webui-${latest_version}_64-bit_portable.tar.gz"

  msg_info "Downloading AirDC++ ${latest_version}"
  if ! curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --retry 3 --connect-timeout 30 --max-time 900 -o "${tmpdir}/${tarball_name}" "https://web-builds.airdcpp.net/stable/${tarball_name}"; then
    msg_error "Download of AirDC++ ${latest_version} failed - aborting update, existing installation untouched"
    rm -rf "${tmpdir}" "${stage}"
    exit 1
  fi
  msg_ok "Downloaded AirDC++ ${latest_version}"

  msg_info "Verifying AirDC++ SHA256 checksum"
  if ! printf '%s  %s\n' "${pin_sha}" "${tmpdir}/${tarball_name}" | sha256sum -c --quiet -; then
    msg_error "SHA256 mismatch for AirDC++ ${latest_version} - aborting update, existing installation untouched"
    rm -rf "${tmpdir}" "${stage}"
    exit 1
  fi
  msg_ok "Verified AirDC++ SHA256 checksum"

  msg_info "Unpacking AirDC++ ${latest_version}"
  if ! tar -xzf "${tmpdir}/${tarball_name}" -C "${stage}" --strip-components=1; then
    msg_error "Failed to unpack AirDC++ ${latest_version} - aborting update, existing installation untouched"
    rm -rf "${tmpdir}" "${stage}"
    exit 1
  fi
  rm -rf "${tmpdir}"
  tmpdir=""
  # The Docker image links the favicon into the web root; do the same
  # for the staged tree (first hashed favicon file wins).
  local favicon=""
  for favicon in "${stage}/web-resources/images/"favicon.*.ico; do
    if [[ -f "${favicon}" ]]; then
      ln -sf "images/$(basename "${favicon}")" "${stage}/web-resources/favicon.ico"
    fi
    break
  done
  if [[ ! -x "${stage}/airdcppd" || ! -f "${stage}/web-resources/index.html" ]]; then
    msg_error "Staged AirDC++ tree is incomplete - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  version_output="$(runuser -u airdcpp -- "${stage}/airdcppd" -v 2>/dev/null || true)"
  if [[ "${version_output}" != *"${latest_version}"* ]]; then
    msg_error "Staged AirDC++ binary does not report version ${latest_version} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  msg_ok "Unpacked AirDC++ ${latest_version}"

  # From here the service may be stopped: every non-success exit
  # below restarts it, restoring the previous tree first when the
  # swap already happened. All state (DCPlusPlus.xml and the web
  # server config in /var/lib/airdcpp/config, downloads, shares,
  # certificates) lives outside /opt/airdcpp and is never touched.
  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    if ! systemctl stop airdcpp; then
      msg_error "Failed to stop ${APP} service - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    msg_ok "Stopped Service"
  fi

  rm -rf "${prevdir}"
  if ! mv "${app_dir}" "${prevdir}" || ! mv "${stage}" "${app_dir}"; then
    msg_error "Failed to swap in updated ${APP} tree - restoring previous tree"
    if [[ ! -d "${app_dir}" && -d "${prevdir}" ]]; then
      mv "${prevdir}" "${app_dir}" || true
    fi
    rm -rf "${stage}"
    if [[ "${was_active}" -eq 1 ]]; then
      systemctl start airdcpp || true
    fi
    exit 1
  fi
  printf '%s\n' "${latest_version}" >"${app_dir}/VERSION"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    if ! systemctl start airdcpp; then
      msg_error "Failed to start updated ${APP} service - restoring previous tree"
      rm -rf "${app_dir}"
      mv "${prevdir}" "${app_dir}" || true
      systemctl start airdcpp || true
      exit 1
    fi
    msg_ok "Started Service"
    # Bounded startup check: the web UI must answer and serve its
    # title, otherwise restore the previous tree.
    local healthy=0
    local attempt=""
    for attempt in $(seq 1 30); do
      if airdcpp_web_probe; then
        healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${healthy}" != "1" ]]; then
      msg_error "Updated ${APP} web UI did not answer - restoring previous tree (check journalctl -u airdcpp)"
      systemctl stop airdcpp >/dev/null 2>&1 || true
      rm -rf "${app_dir}"
      mv "${prevdir}" "${app_dir}" || true
      if [[ -x "${app_dir}/airdcppd" ]]; then
        systemctl start airdcpp || true
      fi
      exit 1
    fi
  else
    msg_ok "Service was not running and stays stopped"
  fi
  rm -rf "${prevdir}"
  if [[ -n "${tmpdir}" ]]; then
    rm -rf "${tmpdir}"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /var/lib/airdcpp/config (DCPlusPlus.xml settings, web-users.json password hashes, certificates and queue state) before updating; see the AirDC++ catalogue notes."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:5600${CL}"
echo -e "${INFO}${YW} Web login (admin): /root/airdcpp-credentials inside the container (mode 600). Logs: journalctl -u airdcpp -f${CL}"
