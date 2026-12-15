#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rakshasa/rtorrent | https://github.com/Novik/ruTorrent

APP="rTorrent + ruTorrent"
var_tags="${var_tags:-torrent;download}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="rtorrent"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local install_dir="/var/www/rutorrent"
  local version_file="${HOME:-/root}/.rtorrent"
  local rc_file="/home/rtorrent/.rtorrent.rc"
  local previous_version="" had_previous_version=0 current_version=""
  local tmpdir stage prevdir expected actual pin_sha
  local stopped=0

  if [[ ! -f "${install_dir}/conf/config.php" || ! -f "${rc_file}" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if [[ -f "${version_file}" ]]; then
    had_previous_version=1
    previous_version=$(<"${version_file}")
  fi

  # Resolve the newest ruTorrent release and download + verify the tarball
  # BEFORE stopping anything, so a network or checksum failure leaves the
  # running services untouched. rTorrent itself comes from the Debian
  # package archive and is upgraded separately below.
  local release
  release="$(curl -fsSL --proto '=https' --proto-redir '=https' "https://api.github.com/repos/Novik/ruTorrent/releases/latest" | jq -r '.tag_name // empty')"

  if [[ -n "${release}" && "${release}" != "${previous_version}" ]]; then
    if [[ ! -x /usr/bin/rtorrent || ! -d "${install_dir}" ]]; then
      msg_error "No usable ${APP} installation found - aborting update"
      exit 1
    fi

    tmpdir="$(mktemp -d)"
    stage="$(mktemp -d /var/www/.rutorrent-new.XXXXXX)"
    prevdir="$(mktemp -d /var/www/.rutorrent-prev.XXXXXX)"

    msg_info "Downloading ruTorrent ${release}"
    if ! curl -fsSL --proto '=https' --proto-redir '=https' -o "${tmpdir}/ruTorrent-${release}.tar.gz" "https://github.com/Novik/ruTorrent/archive/refs/tags/${release}.tar.gz"; then
      msg_error "Download of ruTorrent ${release} failed - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Downloaded ruTorrent ${release}"

    # ruTorrent publishes no checksum asset for its source tarball, so the
    # digest is pinned in the install script and recorded next to the
    # version marker (~/.rtorrent-pin). A release newer than the pin has
    # no known-good digest: refuse rather than silently accept an
    # unverified tarball. Bump RUTORRENT_PIN_SHA256 in
    # install/rtorrent-install.sh to move to a new release.
    pin_sha=""
    if [[ -f "${HOME:-/root}/.rtorrent-pin" ]]; then
      pin_sha="$(<"${HOME:-/root}/.rtorrent-pin")"
    fi
    if [[ -z "${pin_sha}" ]]; then
      msg_error "No pinned ruTorrent SHA256 recorded - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_info "Verifying ruTorrent SHA256 checksum"
    expected="${pin_sha}"
    actual="$(sha256sum "${tmpdir}/ruTorrent-${release}.tar.gz" | awk '{print $1}')"
    if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
      msg_error "SHA256 mismatch for ruTorrent ${release} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Verified ruTorrent SHA256 checksum"

    msg_info "Unpacking ruTorrent ${release}"
    if ! tar -xzf "${tmpdir}/ruTorrent-${release}.tar.gz" -C "${stage}"; then
      msg_error "Failed to unpack ruTorrent ${release} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    rm -rf "${tmpdir}"
    msg_ok "Unpacked ruTorrent ${release}"

    # From here the services are stopped: every non-success exit below
    # restarts them (restart-on-failure). Each mutation is guarded (no
    # bare commands under the set -E from catch_errors, which would abort
    # via the ERR trap without restarting), and no trap is replaced -- the
    # core ERR/EXIT handlers installed by catch_errors stay untouched.
    msg_info "Stopping Services"
    if ! systemctl stop apache2 rtorrent; then
      msg_error "Failed to stop ${APP} services - aborting update, existing installation untouched"
      rm -rf "${stage}" "${prevdir}"
      systemctl start rtorrent apache2
      exit 1
    fi
    stopped=1
    msg_ok "Stopped Services"

    # Preserve operator edits (conf/config.local.php, share/ and the
    # htpasswd credentials) only AFTER the services have stopped. Copying
    # them while Apache was still running could lose a save made after
    # the copy but before the stop, when the staged tree replaced the
    # live one. cp -a also preserves live modes (0600 on config.local.php
    # and the password file).
    if [[ -f "${install_dir}/conf/config.local.php" ]]; then
      if ! mkdir -p "${stage}/ruTorrent-${release#v}/conf" ||
        ! cp -a "${install_dir}/conf/config.local.php" "${stage}/ruTorrent-${release#v}/conf/config.local.php"; then
        msg_error "Failed to preserve ruTorrent configuration - aborting update, existing installation untouched"
        rm -rf "${stage}" "${prevdir}"
        systemctl start rtorrent apache2
        exit 1
      fi
    fi
    if [[ -d "${install_dir}/share" ]]; then
      if ! cp -a "${install_dir}/share" "${stage}/ruTorrent-${release#v}/share"; then
        msg_error "Failed to preserve ruTorrent share data - aborting update, existing installation untouched"
        rm -rf "${stage}" "${prevdir}"
        systemctl start rtorrent apache2
        exit 1
      fi
    fi
    if [[ -f /etc/apache2/.htpasswd-rutorrent ]]; then
      if ! cp -a /etc/apache2/.htpasswd-rutorrent "${stage}/ruTorrent-${release#v}/.htpasswd-rutorrent"; then
        msg_error "Failed to preserve ruTorrent credentials - aborting update, existing installation untouched"
        rm -rf "${stage}" "${prevdir}"
        systemctl start rtorrent apache2
        exit 1
      fi
    fi

    if ! mv "${install_dir}" "${prevdir}/tree"; then
      msg_error "Failed to stage previous ruTorrent tree - aborting update, existing installation untouched"
      rm -rf "${stage}" "${prevdir}"
      systemctl start rtorrent apache2
      exit 1
    fi
    if ! mv "${stage}/ruTorrent-${release#v}" "${install_dir}"; then
      mv "${prevdir}/tree" "${install_dir}"
      msg_error "Failed to install updated ruTorrent - previous installation restored"
      rm -rf "${stage}" "${prevdir}"
      systemctl start rtorrent apache2
      exit 1
    fi
    rm -rf "${stage}"
    # The staged .htpasswd-rutorrent copy (if any) was preserved above as a
    # file inside the tree; ensure it lands where Apache expects it.
    if [[ -f "${install_dir}/.htpasswd-rutorrent" ]]; then
      install -m 0644 "${install_dir}/.htpasswd-rutorrent" /etc/apache2/.htpasswd-rutorrent || true
      rm -f "${install_dir}/.htpasswd-rutorrent"
    fi
    if ! chown -R www-data:rtorrent "${install_dir}" ||
      ! chown -R www-data:rtorrent /var/lib/rutorrent /downloads; then
      msg_error "Failed to fix ownership of updated ruTorrent - previous installation restored"
      rm -rf "${install_dir}"
      mv "${prevdir}/tree" "${install_dir}"
      rm -rf "${prevdir}"
      systemctl start rtorrent apache2
      exit 1
    fi
    if [[ "${had_previous_version}" -eq 1 ]]; then
      printf '%s\n' "${previous_version}" >"${version_file}"
    else
      rm -f "${version_file}"
    fi
    rm -rf "${prevdir}"

    msg_info "Starting Services"
    if ! systemctl start rtorrent apache2; then
      msg_error "Failed to start ${APP} services after update - check journalctl -u rtorrent -u apache2"
      exit 1
    fi
    stopped=0
    msg_ok "Started Services"
    if ! printf '%s\n' "${release}" >"${version_file}"; then
      msg_error "Failed to record updated ruTorrent version - services are running; the next update will offer ${release} again"
      exit 1
    fi
    current_version="${release}"
  else
    current_version="${previous_version}"
  fi

  # rTorrent itself is a Debian package: upgrade it from the archive. The
  # download happens before any restart; a failed apt run leaves the
  # ruTorrent tree and the running services as they were.
  msg_info "Updating rTorrent package"
  if ! apt_update_safe || ! $STD apt-get install -y --only-upgrade rtorrent; then
    msg_error "Failed to upgrade the rtorrent package - ruTorrent ${current_version:-unknown} remains installed"
    exit 1
  fi
  msg_ok "Updated rTorrent package"

  msg_info "Restarting Services"
  if ! systemctl restart rtorrent apache2; then
    msg_error "Failed to restart ${APP} services after update - check journalctl -u rtorrent -u apache2"
    exit 1
  fi
  msg_ok "Restarted Services"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} The ruTorrent web UI is protected by HTTP basic auth. The generated credentials are stored in /root/rtorrent.creds (mode 0600) inside the container.${CL}"
echo -e "${INFO}${YW} rTorrent downloads to /downloads; edit /home/rtorrent/.rtorrent.rc to change paths or ports, then run: systemctl restart rtorrent${CL}"
