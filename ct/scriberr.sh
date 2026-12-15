#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rishikanthc/Scriberr

APP="Scriberr"
var_tags="${var_tags:-ai;transcription;whisper;audio}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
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

  if [[ ! -x /opt/scriberr/scriberr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local arch asset tag latest_version current_version work_dir expected
  case "$(uname -m)" in
  x86_64) arch="x86_64" ;;
  aarch64 | arm64) arch="arm64" ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    exit 1
    ;;
  esac
  asset="Scriberr_Linux_${arch}.tar.gz"

  tag="${SCRIBERR_VERSION:-}"
  if [[ -z "$tag" ]]; then
    tag=$(basename "$(curl -fsSLI --proto '=https' --proto-redir '=https' -o /dev/null -w '%{url_effective}' "https://github.com/rishikanthc/Scriberr/releases/latest")")
  fi
  latest_version="${tag#v}"
  current_version=$(/opt/scriberr/scriberr -version 2>/dev/null | awk 'NR==1{print $2}')
  if [[ "$current_version" == "$latest_version" ]]; then
    msg_ok "${APP} is already up to date (${tag})"
    exit
  fi

  msg_info "Stopping ${APP} Service"
  systemctl stop scriberr
  msg_ok "Stopped ${APP} Service"

  msg_info "Backing up ${APP} Data"
  rm -rf /opt/scriberr_data_backup
  cp -a /opt/scriberr/data /opt/scriberr_data_backup
  cp -a /opt/scriberr/scriberr.env /opt/scriberr_env_backup 2>/dev/null || true
  cp -a /opt/scriberr/scriberr /opt/scriberr/scriberr.bak
  msg_ok "Backed up ${APP} Data"

  msg_info "Updating ${APP} to ${tag}"
  work_dir=$(mktemp -d)
  if ! curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$work_dir/$asset" \
    "https://github.com/rishikanthc/Scriberr/releases/download/${tag}/${asset}"; then
    rm -rf "$work_dir"
    msg_error "Failed to download ${asset}"
    systemctl start scriberr
    exit 1
  fi
  if ! curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$work_dir/checksums.txt" \
    "https://github.com/rishikanthc/Scriberr/releases/download/${tag}/checksums.txt"; then
    rm -rf "$work_dir"
    msg_error "Failed to download checksums.txt"
    systemctl start scriberr
    exit 1
  fi
  expected=$(awk -v asset="$asset" '$2 == asset {print $1}' "$work_dir/checksums.txt")
  if [[ -z "$expected" ]] || ! echo "${expected}  ${work_dir}/${asset}" | sha256sum -c --quiet -; then
    rm -rf "$work_dir"
    msg_error "Checksum verification failed for ${asset}"
    systemctl start scriberr
    exit 1
  fi
  mkdir -p "$work_dir/extract"
  tar -xzf "$work_dir/$asset" -C "$work_dir/extract"
  install -m 0755 "$work_dir/extract/scriberr" /opt/scriberr/scriberr.new
  mv /opt/scriberr/scriberr.new /opt/scriberr/scriberr
  printf '%s\n' "$tag" >/opt/scriberr/.version
  rm -rf "$work_dir"
  msg_ok "Updated ${APP} to ${tag}"

  msg_info "Starting ${APP} Service"
  systemctl start scriberr
  msg_ok "Started ${APP} Service"

  rm -rf /opt/scriberr_data_backup /opt/scriberr_env_backup
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%shttp://%s:8080%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s The first start downloads the Python environments and models (several GB) and can take a while. Follow it with: journalctl -fu scriberr%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Configuration: /opt/scriberr/scriberr.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
