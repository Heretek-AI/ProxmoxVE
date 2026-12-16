#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ItzCrazyKns/Vane

APP="Perplexica"
var_tags="${var_tags:-ai;search;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the single-container upstream Vane deployment.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_perplexica_version defaults empty on purpose: the install script
# always deploys its pinned Vane release, and an empty value inside the
# container means "latest" to update_script - a pinned default here
# would be re-exported every time /usr/bin/update re-sources this
# script and updates would never move past the pin.
export var_perplexica_version="${var_perplexica_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/perplexica-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="perplexica"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/perplexica/docker-compose.yml || ! -x /usr/local/bin/perplexica-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # perplexica-update resolves the target Vane release (or the pinned
  # var_perplexica_version when the operator sets one) plus the Docker
  # Hub digest of the full image, pulls the new image before touching
  # the running container, stops it, snapshots .env and the compose
  # file, moves only the version/digest pins in /opt/perplexica/.env,
  # and restarts it. Vane auto-runs its SQLite migrations on boot, so
  # once a new release has started an older release cannot be assumed
  # to read the migrated database: the updater restores the previous
  # pin on failure but your pre-update vane-data backup is the real
  # rollback for migrated data. The vane-data volume (chats, config
  # with provider keys, SQLite history and uploads) is preserved
  # across the update and is never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/perplexica-update "${var_perplexica_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u perplexica and docker compose -p perplexica --project-directory /opt/perplexica logs. The vane-data volume was preserved (never deleted); restore it from your own volume backup if the new release migrated the database before rolling the pin back manually."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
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
printf -v _cs_link '%s%s%shttp://%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run: open the URL and complete the setup screen to configure your LLM provider (upstream Perplexica is now Vane; there is no login - anyone who can reach port 3000 can configure it, so keep it on a trusted network).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secret inside, mode 0600): /opt/perplexica/.env - plain HTTP on port 3000; put a TLS terminator with access control in front for untrusted networks. State lives in the vane-data Docker volume.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_sx '%s%s SearXNG secret caution: upstream v1.12.2 ships a published hardcoded SearXNG secret_key and its entrypoint never propagates a custom SEARXNG_SECRET to the bundled SearXNG process, so the per-install value generated in .env does not take effect on that release (upstream limitation, documented in the frontend JSON) - SearXNG port 8080 stays container-internal and is never published.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_sx}"
