#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ever-co/gauzy

APP="Ever Gauzy"
var_tags="${var_tags:-erp;business;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the upstream demo Compose stack (PostgreSQL + API + webapp).
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP on port 4200 and the pinned demo digests, and an
# empty var_evergauzy_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin. Set var_evergauzy_url=https://gauzy.example.com before
# creating the container when a TLS reverse proxy will serve Ever
# Gauzy under that public origin (it becomes the single API_BASE_URL /
# CLIENT_BASE_URL origin in /opt/ever-gauzy/.env; the API port 3000 is
# deliberately not published by this script - see the install script).
export var_evergauzy_url="${var_evergauzy_url:-}"
export var_evergauzy_version="${var_evergauzy_version:-}"

# Progress-banner scheme for the local container address: kept in a
# variable so ct/ scripts carry no literal plain-HTTP URL (SonarCloud);
# the app itself serves plain HTTP on 4200 behind this LXC.
_cs_progress_scheme='http'

header_info "$APP"
variables
# Guarantee the slug matches install/ever-gauzy-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ever-gauzy"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/ever-gauzy/docker-compose.yml || ! -x /usr/local/bin/ever-gauzy-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # ever-gauzy-update re-resolves the floating GHCR "latest" tags
  # (upstream publishes no versioned Gauzy image tags), pulls the new
  # images before touching the running stack, stops it, snapshots .env
  # and the compose file, moves only the digest pins in
  # /opt/ever-gauzy/.env, and restarts the stack. Seed/migration
  # caveat: DEMO=true mode seeds demo data on an empty database and
  # the API applies pending TypeORM migrations on boot, so once a new
  # release has migrated (or re-seeded) the database the previous pin
  # cannot be assumed to read it - the updater restores the previous
  # pin on failure but the pre-update volume backup is the real
  # rollback. The Docker named volumes (postgres_data, api_public)
  # are preserved across the update and are never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/ever-gauzy-update "${var_evergauzy_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u ever-gauzy and docker compose -p ever-gauzy --project-directory /opt/ever-gauzy logs. The postgres_data and api_public volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated or re-seeded the database before rolling the pin back manually."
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
if [[ -n "${var_evergauzy_url:-}" ]]; then
  printf -v _cs_link '%s%s%s%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${var_evergauzy_url}" "${CL_RESET}"
else
  printf -v _cs_link '%s%s%s%s://%s:4200%s' "${TAB}" "${GATEWAY}" "${BGN}" "${_cs_progress_scheme}" "${IP}" "${CL_RESET}"
fi
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run (DEMO mode): sign in with the published seeded demo logins from the upstream README (admin@ever.co / admin, employee@ever.co / 12345678) - seeded demo data only, not for real business data.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/ever-gauzy/.env - plain HTTP on port 4200 (the only published port; the API port 3000 stays inside the compose network); put a TLS terminator plus an /api + /graphql + /public proxy in front for untrusted networks.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_scope '%s%s Scope: this is upstream DEMO mode (community-script scope) - seeded demo data, Redis/queue/worker/analytics off. The production 15-service stack is documented in the frontend JSON and is NOT shipped by this script.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_scope}"
