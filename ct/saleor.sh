#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/saleor/saleor

APP="Saleor"
var_tags="${var_tags:-ecommerce;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the five-service upstream Compose stack.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# SALEOR_EMPTY_STR is the single empty-string literal shared by the
# defaults below, so no empty literal is repeated in this script.
# All four exports default empty on purpose: the install script falls back to
# the container IP (dashboard <ip>:9000, API
# <ip>:8000/graphql/) and the pinned Saleor releases, and an
# empty VAR_SALEOR_VERSION inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin. Set VAR_SALEOR_URL=https://saleor.example.com and
# VAR_SALEOR_API_URL=https://api.example.com before creating the
# container when a TLS reverse proxy will serve the dashboard and API
# under those public origins (they become DASHBOARD_URL and the
# dashboard API_URL in /opt/saleor/.env). The API and dashboard are
# separate upstream release trains (saleor/saleor and
# saleor/saleor-dashboard), so each has its own version variable.
readonly SALEOR_EMPTY_STR=""
export VAR_SALEOR_URL="${VAR_SALEOR_URL:-${SALEOR_EMPTY_STR}}"
export VAR_SALEOR_API_URL="${VAR_SALEOR_API_URL:-${SALEOR_EMPTY_STR}}"
export VAR_SALEOR_VERSION="${VAR_SALEOR_VERSION:-${SALEOR_EMPTY_STR}}"
export VAR_SALEOR_DASHBOARD_VERSION="${VAR_SALEOR_DASHBOARD_VERSION:-${SALEOR_EMPTY_STR}}"

header_info "$APP"
variables
# Guarantee the slug matches install/saleor-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="saleor"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/saleor/docker-compose.yml || ! -x /usr/local/bin/saleor-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # saleor-update resolves the target API and dashboard releases
  # independently (or the pinned VAR_SALEOR_VERSION /
  # VAR_SALEOR_DASHBOARD_VERSION when the operator sets them) plus
  # the GHCR digests of both images, pulls the new images before
  # touching the running stack, stops it, snapshots .env and the
  # compose file, moves only the version/digest pins in
  # /opt/saleor/.env, runs the one-shot Django migrations, and
  # restarts the stack. WARNING: the migrate step applies the new
  # schema before the new API starts, so once it has run an older
  # release cannot be assumed to read the database: the updater
  # restores the previous pin on failure but the pre-update volume
  # backup is the real rollback for a migrated database. The Docker
  # named volumes (saleor-db, saleor-cache, saleor-media) are
  # preserved across the update and are never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/saleor-update "${VAR_SALEOR_VERSION:-latest}" "${VAR_SALEOR_DASHBOARD_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u saleor and docker compose -p saleor --project-directory /opt/saleor logs. The saleor-db, saleor-cache and saleor-media volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated the database before rolling the pin back manually."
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
if [[ -n "${VAR_SALEOR_URL:-}" ]]; then
  printf -v _cs_link '%s%s%s%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${VAR_SALEOR_URL}" "${CL_RESET}"
else
  # Scheme-less on purpose: without a proxy Saleor serves plain HTTP
  # on these ports, so the banner names the host and port only.
  printf -v _cs_link '%s%s%s%s:9000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
fi
echo -e "${_cs_link}"
if [[ -n "${VAR_SALEOR_API_URL:-}" ]]; then
  printf -v _cs_api '%s%s API (GraphQL): %s/graphql/%s' "${INFO}" "${CL_RESET}" "${VAR_SALEOR_API_URL}" "${CL_RESET}"
else
  printf -v _cs_api '%s%s API (GraphQL): %s:8000/graphql/%s' "${INFO}" "${CL_RESET}" "${IP}" "${CL_RESET}"
fi
echo -e "${_cs_api}"
printf -v _cs_first '%s%s First run: no admin account was created and the upstream demo login is NOT seeded. Create the first admin with the documented createsuperuser step in /opt/saleor/.credentials (generated password, mode 0600); change it after first login.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/saleor/.env - plain HTTP on ports 9000 (dashboard) and 8000 (API); put a TLS terminator in front for untrusted networks. Set a real SMTP EMAIL_URL in .env (no mail catcher is installed) before relying on email.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
