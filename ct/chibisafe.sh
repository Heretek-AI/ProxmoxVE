#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chibisafe/chibisafe

APP="Chibisafe"
var_tags="${var_tags:-files;sharing;uploads}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
EMPTY=""
export var_chibisafe_version="${var_chibisafe_version:-${EMPTY}}"
export var_chibisafe_public_origin="${var_chibisafe_public_origin:-${EMPTY}}"
export var_chibisafe_admin_username="${var_chibisafe_admin_username:-${EMPTY}}"

header_info "$APP"
variables
# Guarantee the slug matches install/chibisafe-install.sh regardless of
# how variables() derives NSAPP/var_install from APP (pin it explicitly
# like ct/bettershift.sh does).
NSAPP="chibisafe"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/chibisafe/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned="${EMPTY}"
  if [[ -n "${var_chibisafe_version:-}" && "${var_chibisafe_version}" != "latest" ]]; then
    pinned="v${var_chibisafe_version#v}"
  fi

  # check_for_gh_release compares the upstream release against the
  # core marker $HOME/.chibisafe, while the installer and updater
  # record the deployed release in /opt/chibisafe/.env
  # (CHIBISAFE_VERSION) and /opt/chibisafe/VERSION. Seed the marker
  # from the installed pin before the check so an existing install
  # is not reported as not installed (and redeployed
  # release-for-release) on every update run.
  local installed_version="${EMPTY}"
  if [[ -f /opt/chibisafe/.env ]]; then
    installed_version="$(grep -E '^[[:space:]]*CHIBISAFE_VERSION=' /opt/chibisafe/.env | head -n 1 | cut -d= -f2- | tr -d '[:space:]' || true)"
  fi
  if [[ -z "${installed_version}" && -r /opt/chibisafe/VERSION ]]; then
    IFS= read -r installed_version </opt/chibisafe/VERSION || true
  fi
  installed_version="${installed_version#v}"
  if [[ "${installed_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s\n' "${installed_version}" >"${HOME:-/root}/.chibisafe"
  fi

  # check_for_gh_release returns 0 when a newer release exists, 1
  # when already current, and any other nonzero when the check
  # itself failed. Only 1 is a successful no-update; a failed check
  # must exit nonzero instead of masquerading as up to date.
  local update_rc=0
  check_for_gh_release "chibisafe" "chibisafe/chibisafe" "${pinned}" || update_rc=$?
  if [[ "${update_rc}" -ne 0 && "${update_rc}" -ne 1 ]]; then
    msg_error "Could not check for ${APP} updates (check_for_gh_release exit ${update_rc}); leaving ${APP} untouched."
    exit "${update_rc}"
  fi

  if [[ "${update_rc}" -eq 0 ]]; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/chibisafe-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u chibisafe -n 50"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

readonly CL_RESET="${CL}"
cs_line() {
  local text="$1" link="${2:-}"
  if [[ -n "${link}" ]]; then
    printf -v _cs_out '%s%s%s%s%s%s' "${INFO}" "${YW}" "${text}" "${TAB}" "${link}" "${CL_RESET}"
  else
    printf -v _cs_out '%s%s%s%s' "${INFO}" "${YW}" "${text}" "${CL_RESET}"
  fi
  echo -e "${_cs_out}"
}
msg_ok "Completed Successfully!\n"
cs_line "${CREATING}${GN}${APP} setup has been successfully initialized!"
cs_line "Access it through your HTTPS reverse proxy (PUBLIC_ORIGIN in /opt/chibisafe/.env), which must forward to this container on port 24424:" "${GATEWAY}${BGN}${IP}:24424"
cs_line "Sign in with the initial administrator credentials generated at install (~/chibisafe.creds); change the password after first login."
cs_line "Config (JWT_SECRET and image pin inside, mode 0600): /opt/chibisafe/.env"
