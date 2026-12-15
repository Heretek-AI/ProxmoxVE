#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cloudpanel-io/cloudpanel-ce

APP="CloudPanel CE"
var_tags="${var_tags:-hosting;webserver;panel}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/cloudpanel-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="cloudpanel"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /home/clp/htdocs/app || ! -x /usr/bin/clp-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Upstream ships CloudPanel as a signed Debian package from its apt
  # repository (packages.cloudpanel.io.list, pinned at priority 1000 by
  # the installer), and documents `clp-update` as the update command.
  # /usr/bin/clp-update itself is however a floating `curl … | bash`
  # of https://update.cloudpanel.io/v2 with no checksum verification,
  # and it exits 0 even when not run as root, so it cannot report
  # failure reliably. This update path performs the same apt upgrade
  # clp-update performs (refresh the apt sources, then upgrade the
  # cloudpanel package and its dependencies from the already-configured
  # signed CloudPanel repository) with checked results instead of
  # piping unpinned remote code into bash.
  local current_version latest_version
  current_version="$(dpkg-query -W -f '${Version}' cloudpanel 2>/dev/null || true)"
  [[ -n "$current_version" ]] || {
    msg_error "Cannot read the installed ${APP} package version; refusing to update blind."
    exit 1
  }

  msg_info "Refreshing ${APP} Package Sources"
  if ! $STD apt-get update; then
    msg_error "apt-get update failed; ${APP} ${current_version} left unchanged. Re-run update to retry."
    exit 1
  fi
  msg_ok "Refreshed ${APP} Package Sources"

  latest_version="$(apt-cache policy cloudpanel 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
  [[ -n "$latest_version" && "$latest_version" != "(none)" ]] || {
    msg_error "Could not resolve the candidate ${APP} package version from the CloudPanel apt repository; leaving ${current_version} unchanged."
    exit 1
  }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # Never move to an older package than the one installed (e.g. after a
  # manual pin). Compare the upstream version part (before the first
  # `-`) with dpkg semantics via sort -V on the full strings.
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Candidate ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  msg_info "Updating ${APP} to ${latest_version}"
  if ! $STD apt-get install -y --only-upgrade cloudpanel; then
    msg_error "${APP} upgrade to ${latest_version} failed; see the apt output above. The previous package may be partially upgraded - check: systemctl status clp-agent clp-nginx clp-php-fpm. Re-run update to retry."
    exit 1
  fi
  msg_ok "Updated ${APP} to ${latest_version}"

  # The package postinst restarts clp-agent/clp-nginx/clp-php-fpm, but
  # is-active alone proves little for the panel: wait (bounded) until
  # the management listener answers on 8443 before claiming success.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -kfsS --max-time 3 https://127.0.0.1:8443/ >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready on port 8443 (check: systemctl status clp-agent clp-nginx clp-php-fpm and journalctl -u clp-agent -n 50)."
    exit 1
  fi

  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:8443${CL}"
echo -e "${INFO}${YW} Create the admin user immediately on first access - upstream warns bots race to claim the empty panel. Ignore the self-signed certificate warning.${CL}"
