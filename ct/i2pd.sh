#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://i2pd.website

APP="i2pd"
var_tags="${var_tags:-network;privacy;i2p}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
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

  if ! command -v i2pd &>/dev/null; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  I2PD_RELEASE_JSON="$(curl_with_retry "https://api.github.com/repos/PurpleI2P/i2pd/releases/latest" "-" | jq -c .)"
  I2PD_RELEASE="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r '.tag_name // empty')"
  if [[ ! "${I2PD_RELEASE}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not determine the latest i2pd release."
    exit 1
  fi
  I2PD_CURRENT="$(dpkg-query -W -f='${Version}' i2pd 2>/dev/null || echo '')"
  if [[ "${I2PD_CURRENT}" == "${I2PD_RELEASE}-"* ]]; then
    msg_ok "i2pd is already at ${I2PD_CURRENT} - no update required."
    exit
  fi

  I2PD_ARCH="$(dpkg --print-architecture)"
  I2PD_CODENAME="$(
    . /etc/os-release
    echo "${VERSION_CODENAME}"
  )"
  case "${I2PD_ARCH}" in
  amd64 | arm64 | armhf) ;;
  *)
    msg_error "Unsupported architecture: ${I2PD_ARCH}"
    exit 1
    ;;
  esac
  case "${I2PD_CODENAME}" in
  trixie | bookworm | forky) ;;
  *)
    msg_error "Unsupported Debian codename: ${I2PD_CODENAME}"
    exit 1
    ;;
  esac

  I2PD_ASSET="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r --arg codename "${I2PD_CODENAME}" --arg arch "${I2PD_ARCH}" '.assets[].browser_download_url | select(test("^https://github\\.com/PurpleI2P/i2pd/releases/download/[^/]+/i2pd_[0-9]+\\.[0-9]+\\.[0-9]+-1" + $codename + "1_" + $arch + "\\.deb$"))' | head -n 1)"
  I2PD_SUMS_URL="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r '.assets[].browser_download_url | select(test("/SHA512SUMS$"))' | head -n 1)"
  if [[ -z "${I2PD_ASSET}" || -z "${I2PD_SUMS_URL}" ]]; then
    msg_error "No suitable i2pd .deb asset for ${I2PD_CODENAME}/${I2PD_ARCH} in release ${I2PD_RELEASE}."
    exit 1
  fi
  I2PD_DEB_NAME="i2pd_${I2PD_RELEASE}-1${I2PD_CODENAME}1_${I2PD_ARCH}.deb"

  # Download and verify the package before stopping the router: a failed
  # download or checksum must never leave i2pd stopped. Backups live in a
  # per-attempt directory and are restored only when this attempt created
  # them, so a stale backup from a failed attempt can never resurrect a
  # configuration the operator intentionally removed.
  I2PD_TMPDIR="$(mktemp -d)"
  I2PD_DEB="${I2PD_TMPDIR}/${I2PD_DEB_NAME}"
  I2PD_SUMS="${I2PD_TMPDIR}/SHA512SUMS"
  I2PD_BACKUP_DIR="$(mktemp -d /etc/i2pd/.update-backup.XXXXXX)"
  I2PD_CONF_BAK="${I2PD_BACKUP_DIR}/i2pd.conf.bak"
  I2PD_TUNNELS_BAK="${I2PD_BACKUP_DIR}/tunnels.conf.bak"
  I2PD_CONF_BACKED_UP=0
  I2PD_TUNNELS_BACKED_UP=0
  I2PD_STOPPED=0

  # Refresh the installer-managed http.hostname from the current
  # container address. The installer set it to the address at install
  # time and recorded that exact value in
  # /etc/i2pd/.managed-console-hostname; DHCP (the default network
  # mode) can change the address, and under i2pd's strict Host
  # validation a stale hostname makes the console URL at the new IP
  # fail with HTTP 403. Refresh ONLY while the [http] hostname still
  # equals the installer-managed value: an operator override (e.g.
  # hostname = console.example) is tracked separately by differing
  # from that file and must be preserved. Legacy installs have no
  # tracking file; the installer only ever wrote IPv4 literals there,
  # so an IPv4 value is treated as managed and any other value is
  # preserved. Only the [http] section is touched, strict Host
  # validation stays enabled, and only an IPv4 result replaces it.
  refresh_i2pd_console_hostname() {
    local current_ip current_value managed_ip managed_file="/etc/i2pd/.managed-console-hostname"
    [[ -f /etc/i2pd/i2pd.conf ]] || return 0
    current_value="$(awk '/^\[http\]/ { in_http = 1; next } /^\[/ { in_http = 0 } in_http && /^[[:space:]]*hostname[[:space:]]*=/ { sub(/^[[:space:]]*hostname[[:space:]]*=[[:space:]]*/, ""); sub(/[[:space:]#;].*/, ""); print; exit }' /etc/i2pd/i2pd.conf)"
    [[ -n "${current_value}" ]] || return 0
    if [[ -f "${managed_file}" ]]; then
      managed_ip="$(head -n 1 "${managed_file}" 2>/dev/null | tr -d '[:space:]')"
      [[ "${current_value}" == "${managed_ip}" ]] || return 0
    else
      [[ "${current_value}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
      managed_ip="${current_value}"
    fi
    current_ip="$(hostname -I 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print $i; exit } }')"
    if [[ "${current_ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "${current_ip}" != "${current_value}" ]]; then
      # Keep the configured hostname and the ownership marker consistent:
      # commit the marker first (via a temp file + rename, so it is never
      # partial), then edit the config; if the edit fails, revert the
      # marker to the previous value. Neither write may advance alone —
      # a marker pointing at the new IP while the config still holds the
      # old one would look like an operator override on the next refresh
      # and block it forever (and vice versa).
      local marker_tmp
      marker_tmp="$(mktemp "${managed_file}.tmp.XXXXXX" 2>/dev/null)" || return 0
      if ! printf '%s\n' "${current_ip}" >"${marker_tmp}" ||
        ! mv -f "${marker_tmp}" "${managed_file}"; then
        rm -f "${marker_tmp}"
        return 0
      fi
      if ! sed -i "/^\\[http\\]/,/^\\[/ s|^[[:space:]]*hostname[[:space:]]*=.*|hostname = ${current_ip}|" /etc/i2pd/i2pd.conf; then
        marker_tmp="$(mktemp "${managed_file}.tmp.XXXXXX" 2>/dev/null)" || return 0
        if ! printf '%s\n' "${managed_ip}" >"${marker_tmp}" ||
          ! mv -f "${marker_tmp}" "${managed_file}"; then
          rm -f "${marker_tmp}"
        fi
        return 0
      fi
    fi
  }

  cleanup_i2pd_update() {
    rm -rf "${I2PD_TMPDIR}" || true
    rm -rf "${I2PD_BACKUP_DIR}" || true
  }

  recover_i2pd_update() {
    local restore_failed=0
    msg_warn "Update failed; restoring configuration and restarting i2pd."
    if [[ "${I2PD_CONF_BACKED_UP}" == 1 && -f "${I2PD_CONF_BAK}" ]]; then
      if ! cp "${I2PD_CONF_BAK}" /etc/i2pd/i2pd.conf; then
        restore_failed=1
      fi
    fi
    if [[ "${I2PD_TUNNELS_BACKED_UP}" == 1 && -f "${I2PD_TUNNELS_BAK}" ]]; then
      if ! cp "${I2PD_TUNNELS_BAK}" /etc/i2pd/tunnels.conf; then
        restore_failed=1
      fi
    fi
    if [[ "${restore_failed}" == 0 ]]; then
      refresh_i2pd_console_hostname
    fi
    if [[ "${I2PD_STOPPED}" == 1 ]]; then
      systemctl start i2pd || true
    fi
    if [[ "${restore_failed}" == 1 ]]; then
      # A restore copy failed, possibly after partially writing its
      # destination; the live files cannot be trusted. Keep the intact
      # backups for manual recovery instead of deleting them.
      msg_error "Failed to restore configuration; backups retained at ${I2PD_BACKUP_DIR} - copy them back manually (i2pd.conf.bak / tunnels.conf.bak) and restart i2pd."
      rm -rf "${I2PD_TMPDIR}" || true
    else
      cleanup_i2pd_update
    fi
  }

  msg_info "Downloading i2pd ${I2PD_RELEASE}"
  if ! curl_download "${I2PD_DEB}" "${I2PD_ASSET}"; then
    msg_error "Failed to download ${I2PD_DEB_NAME}."
    cleanup_i2pd_update
    exit 1
  fi
  if ! curl_download "${I2PD_SUMS}" "${I2PD_SUMS_URL}"; then
    msg_error "Failed to download SHA512SUMS for ${I2PD_RELEASE}."
    cleanup_i2pd_update
    exit 1
  fi
  if ! grep -E "[[:space:]]\*?${I2PD_DEB_NAME}$" "${I2PD_SUMS}" | (cd "${I2PD_TMPDIR}" && sha512sum -c -); then
    msg_error "Checksum verification failed for ${I2PD_DEB_NAME}."
    cleanup_i2pd_update
    exit 1
  fi
  msg_ok "Downloaded and Verified i2pd ${I2PD_RELEASE}"

  msg_info "Backing up Configuration"
  if [[ -f /etc/i2pd/i2pd.conf ]]; then
    if ! cp /etc/i2pd/i2pd.conf "${I2PD_CONF_BAK}"; then
      msg_error "Failed to back up /etc/i2pd/i2pd.conf; aborting update."
      cleanup_i2pd_update
      exit 1
    fi
    I2PD_CONF_BACKED_UP=1
  fi
  if [[ -f /etc/i2pd/tunnels.conf ]]; then
    if ! cp /etc/i2pd/tunnels.conf "${I2PD_TUNNELS_BAK}"; then
      msg_error "Failed to back up /etc/i2pd/tunnels.conf; aborting update."
      cleanup_i2pd_update
      exit 1
    fi
    I2PD_TUNNELS_BACKED_UP=1
  fi
  msg_ok "Backed up Configuration"

  msg_info "Stopping Service"
  if ! systemctl stop i2pd; then
    msg_error "Failed to stop i2pd; aborting update."
    cleanup_i2pd_update
    exit 1
  fi
  I2PD_STOPPED=1
  msg_ok "Stopped Service"

  msg_info "Updating i2pd"
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "${I2PD_DEB}"; then
    msg_error "Failed to install ${I2PD_DEB_NAME}."
    recover_i2pd_update
    exit 1
  fi
  msg_ok "Updated i2pd"

  msg_info "Restoring Configuration"
  if [[ "${I2PD_CONF_BACKED_UP}" == 1 ]]; then
    if ! cp "${I2PD_CONF_BAK}" /etc/i2pd/i2pd.conf; then
      msg_error "Failed to restore /etc/i2pd/i2pd.conf."
      recover_i2pd_update
      exit 1
    fi
  fi
  if [[ "${I2PD_TUNNELS_BACKED_UP}" == 1 ]]; then
    if ! cp "${I2PD_TUNNELS_BAK}" /etc/i2pd/tunnels.conf; then
      msg_error "Failed to restore /etc/i2pd/tunnels.conf."
      recover_i2pd_update
      exit 1
    fi
  fi
  refresh_i2pd_console_hostname
  msg_ok "Restored Configuration"
  cleanup_i2pd_update

  msg_info "Starting Service"
  if ! systemctl start i2pd; then
    msg_error "Failed to start i2pd after the update."
    exit 1
  fi
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web Console is available at:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:7070${CL}"
echo -e "${INFO}${YW} HTTP proxy: ${IP}:4444  SOCKS proxy: ${IP}:4447 (loopback by default; see /etc/i2pd/i2pd.conf).${CL}"
