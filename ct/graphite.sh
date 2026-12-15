#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://graphiteapp.org/

APP="Graphite"
var_tags="${var_tags:-monitoring;metrics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="graphite"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' graphite-carbon 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if ! dpkg-query -W -f='${Status}' graphite-web 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -f /etc/carbon/carbon.conf || ! -f /etc/graphite/local_settings.py ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Record the pre-update state so intentionally stopped services stay
  # stopped; only running services are restarted and re-probed.
  local was_active_carbon=0
  if systemctl is-active --quiet carbon-cache; then
    was_active_carbon=1
  fi
  local was_active_apache=0
  if systemctl is-active --quiet apache2; then
    was_active_apache=1
  fi

  msg_info "Updating ${APP} Package Lists"
  $STD apt-get update
  msg_ok "Updated Package Lists"

  msg_info "Upgrading ${APP}"
  # Graphite comes from Debian's apt archive; --force-confold keeps the
  # operator's /etc/graphite/local_settings.py (seeded SECRET_KEY,
  # database/settings) and /etc/carbon configuration untouched.
  DEBIAN_FRONTEND=noninteractive $STD apt-get \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    install -y --only-upgrade graphite-web graphite-carbon apache2 libapache2-mod-wsgi-py3
  msg_ok "Upgraded ${APP}"

  # Stop the web tier around the Django migration so SQLite is not
  # written concurrently by mod_wsgi workers.
  if [[ "${was_active_apache}" -eq 1 ]]; then
    msg_info "Stopping Service"
    if ! $STD systemctl stop apache2; then
      msg_error "Failed to stop apache2 ${APP}. Check: journalctl -u apache2"
      exit 1
    fi
    msg_ok "Stopped Service"
  fi

  msg_info "Updating ${APP} Database"
  if ! su -s /bin/bash _graphite -c 'graphite-manage migrate --run-syncdb'; then
    msg_error "Django database migration failed. Re-run as _graphite: graphite-manage migrate --run-syncdb"
    exit 1
  fi
  msg_ok "Updated Database"

  if [[ "${was_active_carbon}" -eq 1 ]]; then
    msg_info "Restarting Carbon Service"
    if ! $STD systemctl restart carbon-cache; then
      msg_error "Failed to restart carbon-cache ${APP}. Check: journalctl -u carbon-cache"
      exit 1
    fi
    # Bounded TCP readiness probe on the line receiver.
    local carbon_deadline=$((SECONDS + 30))
    local carbon_ready=0
    while ((SECONDS < carbon_deadline)); do
      if (exec 3<>/dev/tcp/127.0.0.1/2003) 2>/dev/null; then
        carbon_ready=1
        break
      fi
      sleep 1
    done
    if [[ "${carbon_ready}" != "1" ]]; then
      msg_error "${APP} carbon-cache did not accept TCP on 127.0.0.1:2003 within 30 seconds after restart. Check: journalctl -u carbon-cache"
      exit 1
    fi
    msg_ok "Restarted Carbon Service"
  fi

  if [[ "${was_active_apache}" -eq 1 ]]; then
    msg_info "Restarting Web Service"
    if ! $STD systemctl restart apache2; then
      msg_error "Failed to restart apache2 ${APP}. Check: journalctl -u apache2"
      exit 1
    fi
    # Bounded HTTP readiness probe against the Graphite web UI.
    local http_deadline=$((SECONDS + 60))
    local http_ready=0
    while ((SECONDS < http_deadline)); do
      if curl -fsSL --max-time 5 -o /dev/null http://127.0.0.1/ 2>/dev/null; then
        http_ready=1
        break
      fi
      sleep 1
    done
    if [[ "${http_ready}" != "1" ]]; then
      msg_error "${APP} web UI did not answer http://127.0.0.1/ within 60 seconds after restart. Check: journalctl -u apache2"
      exit 1
    fi
    msg_ok "Restarted Web Service"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /etc/graphite, /etc/carbon and /var/lib/graphite before updating; see the Graphite catalogue entry."
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET (proven Sonar-clean pattern; cf.
# ct/bind9.sh).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _gr_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_gr_done}"
printf -v _gr_web '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_gr_web}"
printf -v _gr_url '%s%s%shttp://%s/%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_gr_url}"
printf -v _gr_carbon '%s%s Carbon line receiver: TCP %s (pickle TCP 2004). Send metrics as "name value timestamp".%s' "${INFO}" "${YW}" "2003" "${CL_RESET}"
echo -e "${_gr_carbon}"
printf -v _gr_paths '%s%s Config: /etc/graphite/local_settings.py, /etc/carbon/carbon.conf | Whisper data: /var/lib/graphite/whisper%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_gr_paths}"
