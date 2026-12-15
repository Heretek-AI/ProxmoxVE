#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/keto | Docs: https://www.ory.com/docs/keto/reference/configuration

APP="Ory Keto"
var_tags="${var_tags:-auth;security;permissions}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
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

  if [[ ! -f /opt/keto/keto ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Checking for Updates"
  CURRENT_VERSION="$(/opt/keto/keto version | awk '/^Version:/ {print $2}')"
  LATEST_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/ory/keto/releases/latest | jq -r .tag_name)"

  if [[ -z "$LATEST_VERSION" || "$CURRENT_VERSION" == "$LATEST_VERSION" ]]; then
    msg_ok "No update required. Already at ${CURRENT_VERSION}."
    exit
  fi
  # Only the *_sqlite_* builds have sqlite compiled in; they are required
  # for the sqlite DSN in /etc/keto/keto.yml.
  case "$(dpkg --print-architecture)" in
  amd64) KETO_ASSET="keto_${LATEST_VERSION#v}-linux_sqlite_64bit.tar.gz" ;;
  arm64) KETO_ASSET="keto_${LATEST_VERSION#v}-linux_sqlite_arm64.tar.gz" ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture)"
    exit 1
    ;;
  esac

  msg_info "Stopping Service"
  systemctl stop keto
  msg_ok "Stopped Service"

  msg_info "Updating Ory Keto to ${LATEST_VERSION}"
  KETO_TMP="$(mktemp -d)"
  RELEASE_URL="https://github.com/ory/keto/releases/download/${LATEST_VERSION}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${KETO_TMP}/${KETO_ASSET}" "${RELEASE_URL}/${KETO_ASSET}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${KETO_TMP}/checksums.txt" "${RELEASE_URL}/checksums.txt"
  EXPECTED_SHA256="$(awk -v f="${KETO_ASSET}" '$2 == f {print $1}' "${KETO_TMP}/checksums.txt")"
  ACTUAL_SHA256="$(sha256sum "${KETO_TMP}/${KETO_ASSET}" | awk '{print $1}')"
  if [[ -z "$EXPECTED_SHA256" || "$EXPECTED_SHA256" != "$ACTUAL_SHA256" ]]; then
    rm -rf "${KETO_TMP}"
    msg_error "Checksum verification failed for ${KETO_ASSET}; aborting update."
    systemctl start keto
    exit 1
  fi
  tar -xzf "${KETO_TMP}/${KETO_ASSET}" -C "${KETO_TMP}" keto
  install -m 0755 "${KETO_TMP}/keto" /opt/keto/keto.new
  mv /opt/keto/keto.new /opt/keto/keto
  rm -rf "${KETO_TMP}"
  msg_ok "Updated Ory Keto"

  msg_info "Running Database Migrations"
  runuser -u keto -- /opt/keto/keto migrate up -y -c /etc/keto/keto.yml >/dev/null
  msg_ok "Ran Database Migrations"

  msg_info "Starting Service"
  systemctl start keto
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Read (check) API:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4466${CL}"
echo -e "${INFO}${YW} Write (admin) API:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4467${CL}"
