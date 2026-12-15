#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.mailpiler.org

APP="Piler"
var_tags="${var_tags:-mail;archive;compliance}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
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

  if [[ ! -f /etc/piler/piler.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  arch=$(uname -m)
  case "$arch" in
  x86_64) deb_arch="amd64" ;;
  aarch64) deb_arch="arm64" ;;
  *)
    msg_error "Unsupported architecture: ${arch}"
    exit
    ;;
  esac

  release_json=$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/jsuto/piler/releases/latest")
  latest_version=$(printf '%s' "$release_json" | jq -r '.tag_name | sub("^piler-"; "")')
  current_version=$(piler -v 2>/dev/null | cut -d- -f1)

  if [[ -z "$latest_version" || -z "$current_version" ]]; then
    msg_error "Could not determine current/latest ${APP} version"
    exit
  fi

  if [[ "$current_version" == "$latest_version" ]]; then
    msg_ok "${APP} is already up to date (${current_version})"
    exit
  fi

  deb_url=$(printf '%s' "$release_json" | jq -r --arg a "${deb_arch}" '.assets[] | select(.name | test($a + "\\.deb$")) | .browser_download_url')
  deb_sha256=$(printf '%s' "$release_json" | jq -r --arg a "${deb_arch}" '.assets[] | select(.name | test($a + "\\.deb$")) | .digest | sub("^sha256:"; "")')
  deb_file="/tmp/$(basename "${deb_url}")"

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${deb_file}" "${deb_url}"
  echo "${deb_sha256}  ${deb_file}" | sha256sum -c -

  msg_info "Stopping ${APP} Services"
  systemctl stop piler piler-smtp
  msg_ok "Stopped ${APP} Services"

  dpkg -i "${deb_file}"
  rm -f "${deb_file}"

  msg_info "Starting ${APP} Services"
  systemctl start pilersearch
  systemctl start piler
  systemctl start piler-smtp
  msg_ok "Started ${APP} Services"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/${CL}"
echo -e "${INFO}${YW} Point your mail server at ${IP}:25 (submission) to archive a copy of every message.${CL}"
echo -e "${INFO}${YW} Database credentials and default admin info inside the container: cat ~/piler.creds${CL}"
