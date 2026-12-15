#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rundeck/rundeck | Docs: https://docs.rundeck.com/docs/administration/install/system-requirements.html

APP="Rundeck"
var_tags="${var_tags:-automation;scheduling;runbooks}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Pin the slug after variables() so it cannot drift from the shipped
# installer path install/rundeck-install.sh (cf. ct/keto.sh,
# #662/#704 pattern): variables() derives NSAPP/var_install from APP.
NSAPP="rundeck"
var_install="${NSAPP}-install"
color
catch_errors

function rundeck_http_port() {
  # Prints RDECK_HTTP_PORT from /etc/default/rundeckd (the override
  # file /etc/rundeck/profile sources before its defaults), or the
  # upstream default 4440 when the file is absent or the value is
  # not a usable port.
  local _port=""
  # Strip an optional leading quote (RDECK_HTTP_PORT="5555" is a valid
  # shell assignment that /etc/rundeck/profile honours) as well as
  # trailing matter, without executing the file; `|| true` keeps a
  # missing file from tripping the ERR trap so the 4440 fallback runs.
  _port="$(awk '
    /^[[:space:]]*RDECK_HTTP_PORT[[:space:]]*=/ {
      line=$0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      sub(/^[^0-9]*/, "", line)
      sub(/[^0-9].*/, "", line)
      print line
      exit
    }' /etc/default/rundeckd 2>/dev/null || true)"
  if [[ "$_port" =~ ^[0-9]+$ ]] && ((_port >= 1 && _port <= 65535)); then
    printf '%s' "$_port"
  else
    printf '4440'
  fi
}

function rundeck_ready() {
  # $1 = HTTP port. The web root redirects (302) to the login page
  # once the JVM/Grails application is serving; a connection
  # refusal (000) means it is still booting.
  local _code=""
  _code="$(curl -s --max-time 2 --connect-timeout 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/" 2>/dev/null || true)"
  case "$_code" in
  200 | 301 | 302 | 303 | 307 | 308) return 0 ;;
  *) return 1 ;;
  esac
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' rundeck 2>/dev/null | grep -q 'install ok installed'; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Upstream GitHub releases publish no install assets; updates
  # come from the PackageCloud APT repository configured by the
  # installer (pagerduty/rundeck). --force-confdef/--force-confold
  # keeps operator-edited files under /etc/rundeck across the
  # upgrade instead of prompting, which would hang an unattended
  # update. The .deb only ships a SysV init.d script, which
  # systemd exposes as rundeckd.service via sysv-generator.
  msg_info "Updating ${APP}"
  apt_update_safe
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    --only-upgrade rundeck; then
    msg_error "${APP} update failed; check: journalctl -u rundeckd"
    exit 1
  fi
  msg_ok "Updated ${APP}"

  local _port=""
  _port="$(rundeck_http_port)"

  msg_info "Restarting Service"
  if ! systemctl restart rundeckd; then
    msg_error "Failed to restart ${APP}; check: journalctl -u rundeckd"
    exit 1
  fi
  # The init.d launcher (start-stop-daemon --background) returns
  # before the JVM serves HTTP, so readiness is proven by probing
  # the HTTP port under an overall deadline, not by exit codes.
  local _deadline=0
  _deadline=$(($(date +%s) + 180))
  while (($(date +%s) < _deadline)); do
    if rundeck_ready "$_port"; then
      msg_ok "Started Service"
      msg_ok "Updated successfully!"
      exit
    fi
    sleep 3
  done
  msg_error "${APP} did not become ready on port ${_port} after update; check: journalctl -u rundeckd"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4440${CL}"
