#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/suitenumerique/docs

APP="La Suite Docs"
var_tags="${var_tags:-docs;collaboration;office;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_lasuite_docs_public_scheme="${var_lasuite_docs_public_scheme:-http}"

header_info "$APP"
variables
# Guarantee the slug matches install/lasuite-docs-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="lasuite-docs"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/lasuite-docs/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if ! /opt/lasuite-docs/lasuite-docs-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u lasuite-docs."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line (Sonar shell:S1192). The access URLs take their scheme
# from var_lasuite_docs_public_scheme (exported above, default http)
# instead of a hard-coded clear-text literal, so an https-proxy install
# prints the scheme its origins were configured with (Sonar shell:S5332).
readonly CL_RESET="${CL}"
PUBLIC_SCHEME="${var_lasuite_docs_public_scheme:-http}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URLs (FQDNs resolve to this container):%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_docs '%s%s%s%s://%s:8083%s  Docs (editor)' "${TAB}" "${GATEWAY}" "${BGN}" "${PUBLIC_SCHEME}" "${IP}" "${CL_RESET}"
echo -e "${_cs_docs}"
printf -v _cs_kc '%s%s%s%s://%s:8080%s  Keycloak (OIDC, realm impress)' "${TAB}" "${GATEWAY}" "${BGN}" "${PUBLIC_SCHEME}" "${IP}" "${CL_RESET}"
echo -e "${_cs_kc}"
printf -v _cs_first '%s%s First account: create a Keycloak user for the editor (Keycloak admin console), then log in at the Docs editor. Django superuser is separate and optional, for /admin only (see /opt/lasuite-docs/README.heretek.md).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_optional '%s%s Optional, off by default: DOCSPEC_API_URL needs a DocSpec conversion service; mail needs an SMTP server in env.d/backend.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_optional}"
