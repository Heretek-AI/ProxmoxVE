#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/chr0nzz/traefik-manager

APP="Traefik Manager"
var_tags="${var_tags:-proxy;traefik;dashboard}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/traefik-manager-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="traefik-manager"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/traefik-manager/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "traefik-manager" "chr0nzz/traefik-manager"; then
    runuser -u traefik-manager -- git -C /opt/traefik-manager fetch --tags --quiet origin
    # CHECK_UPDATE_RELEASE is already the raw release tag (e.g. v1.2.4);
    # prefixing another v would check out vv1.2.4, which does not exist.
    runuser -u traefik-manager -- git -C /opt/traefik-manager checkout --quiet "$CHECK_UPDATE_RELEASE"

    msg_info "Reinstalling Dependencies and Assets"
    runuser -u traefik-manager -- /opt/traefik-manager/venv/bin/pip install --quiet --upgrade -r /opt/traefik-manager/requirements.txt gunicorn
    runuser -u traefik-manager -- bash /opt/traefik-manager/scripts/setup-assets.sh >/dev/null 2>&1
    msg_ok "Reinstalled Dependencies and Assets"

    msg_info "Restarting Service"
    systemctl restart traefik-manager
    msg_ok "Restarted Service"

    msg_info "Removing Python Cache"
    find /opt/traefik-manager -type d -name __pycache__ -prune -exec rm -rf {} +
    msg_ok "Removed Python Cache"
    # Record the new version only now that checkout, dependencies, assets
    # and the service restart have all succeeded. Recording it earlier
    # would make a failed step look like a completed update to the next
    # release check, which would then skip the unfinished update.
    printf '%s\n' "${CHECK_UPDATE_RELEASE#v}" >"${HOME:-/root}/.traefik-manager"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5000${CL}"
echo -e "${INFO}${YW} Point TRAEFIK_API_URL at your Traefik API and CONFIG_PATH at its dynamic.yml in /etc/systemd/system/traefik-manager.service, then run systemctl daemon-reload && systemctl restart traefik-manager${CL}"
