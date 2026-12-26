#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Snd-R/komf

APP="Komga & Kavita Metadata Fetcher"
var_tags="${var_tags:-media;books;comics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# These carry the operator's own Komga/Kavita connection settings (never
# defaults baked into this repository); the installer writes any that are
# set into the mode-0600 systemd EnvironmentFile /opt/komf/komf.env.
export var_komf_komga_base_uri="${var_komf_komga_base_uri:-}"
export var_komf_komga_user="${var_komf_komga_user:-}"
export var_komf_komga_password="${var_komf_komga_password:-}"
export var_komf_kavita_base_uri="${var_komf_kavita_base_uri:-}"
export var_komf_kavita_api_key="${var_komf_kavita_api_key:-}"

header_info "$APP"
variables
# Pin the slug after variables() so it cannot drift from the shipped
# installer path install/komga-kavita-metadata-fetcher-install.sh:
# variables() derives NSAPP/var_install from APP. The service, user
# and paths stay named after upstream's own "komf" (systemd unit
# komf.service, /opt/komf) regardless of this catalog slug.
NSAPP="komga-kavita-metadata-fetcher"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/komf/komf.jar ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/komf-update ]]; then
    msg_error "${APP} updater not found at /usr/local/bin/komf-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # komf-update resolves the latest Snd-R/komf release, downloads and
  # SHA-256-verifies the jar BEFORE stopping the service, swaps it into
  # /opt/komf/komf.jar, restarts, and only records the new version in
  # /opt/komf/version after the web UI answers on port 8085 (rolling
  # back to the previous jar otherwise). The config directory
  # (/opt/komf/config, application.yml + database.sqlite) and the
  # secrets env file (/opt/komf/komf.env) are never touched by an update.
  $STD /usr/local/bin/komf-update latest
  msg_ok "Updated ${APP}"

  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8085${CL}"
echo -e "${INFO}${YW} ${APP} (Komf) has no built-in login: anyone who can reach port 8085 can open the web UI and change the saved Komga/Kavita settings. Keep it on a trusted LAN/VPN and put it behind an authenticated reverse proxy before exposing it further.${CL}"
echo -e "${INFO}${YW} Before first use, set your Komga/Kavita connection in /opt/komf/config/application.yml or in /opt/komf/komf.env (mode 0600; KOMF_KOMGA_* / KOMF_KAVITA_* variables win over the YAML), then run: systemctl restart komf${CL}"
