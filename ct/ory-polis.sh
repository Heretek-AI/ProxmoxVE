#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/polis | Docs: https://www.ory.com/docs/polis

APP="Ory Polis"
var_tags="${var_tags:-sso;saml;oidc;authentication;ory;scim}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# ory-polis is the pinned upstream release tag (e.g. "26.2.0"); empty
# keeps the default pinned in install/ory-polis-install.sh.
EMPTY=""
export var_ory_polis_version="${var_ory_polis_version:-${EMPTY}}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP with spaces removed
# ("orypolis-install"), but the shipped installer is
# install/ory-polis-install.sh. Set the slug explicitly afterwards
# (cf. ct/ory-kratos.sh, ct/alby-hub.sh).
NSAPP="ory-polis"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/ory-polis/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # ory/polis publishes no Linux binary assets, so there is no release
  # tarball to verify here: an update re-pulls the pinned Compose
  # images (bump tag+digest in docker-compose.yml first; see the
  # frontend notes) and recreates the stack. Existing .env secrets
  # and the Postgres volume are preserved. On failure the existing
  # stack is restarted so a failed pull never leaves the service
  # stopped.
  msg_info "Updating ${APP}"
  if ! /opt/ory-polis/ory-polis-update.src; then
    msg_error "Update failed for ${APP}; restarting service with the existing installation. Check: journalctl -u ory-polis"
    systemctl start ory-polis 2>/dev/null || true
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no string literal is repeated per line. Jackson serves plain
# HTTP on 5225; the installer terminates TLS at nginx on 443 with a
# generated self-signed certificate and defaults ORY_POLIS_PUBLIC_URL
# to the https address, so the printed URL is the https one.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%shttps://%s%s\n%s%s Admin Portal credentials (generated at install): read NEXTAUTH_ADMIN_CREDENTIALS in /opt/ory-polis/.env inside the container.%s\n%s%s Config (contains the generated secrets, mode 600): /opt/ory-polis/.env%s\n%s%s HTTPS uses a self-signed certificate generated at install (/etc/nginx/ssl/ory-polis.crt); replace it with a CA-issued cert for production.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
