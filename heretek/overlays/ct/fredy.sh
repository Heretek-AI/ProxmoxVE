#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/orangecoding/fredy

APP="Fredy"
var_tags="${var_tags:-real-estate;scraping;notifications}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export VAR_FREDY_VERSION="${VAR_FREDY_VERSION:-}"

header_info "$APP"
variables
color
catch_errors

# Fredy recovery for the update path: once we stop fredy, any failure
# must put it back. Core's on_exit ends with exit, so it must run last;
# prime $? with the captured code before calling it. Signal exits run
# this EXIT wrapper too (core's INT/TERM/HUP handlers exit the script),
# so a SIGTERM during the backup still attempts the restart instead of
# leaving Fredy stopped.
_fredy_stopped=0
fredy_restart_on_exit() {
  if [[ "$_fredy_stopped" == "1" ]]; then
    systemctl start fredy >/dev/null 2>&1 || true
    _fredy_stopped=0
  fi
}
fredy_update_exit_handler() {
  local ec=$?
  set +e
  fredy_restart_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/fredy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${VAR_FREDY_VERSION:-}" && "${VAR_FREDY_VERSION}" != "latest" ]]; then
    pinned="${VAR_FREDY_VERSION#v}"
  fi

  if check_for_gh_release "fredy" "orangecoding/fredy" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"

    # Node must be present before the rebuild. The running service is
    # untouched here, so a Node setup failure leaves it serving.
    msg_info "Ensuring Node.js 24"
    NODE_VERSION="24" setup_nodejs || {
      msg_error "Node.js setup failed; aborting ${APP} update, service left running"
      exit 1
    }
    msg_ok "Ensured Node.js 24"

    trap 'fredy_update_exit_handler' EXIT
    msg_info "Stopping Service"
    _fredy_stopped=1
    systemctl stop fredy
    msg_ok "Stopped Service"

    # Everything below the stop can leave the service down, so every
    # failure path restarts it before exiting. The EXIT wrapper above
    # is the backstop for exits that never reach abort_update (signals
    # handled by core, unexpected failures of unguarded commands).
    abort_update() {
      _fredy_stopped=0
      systemctl start fredy || true
      msg_error "${APP} update failed; previous version restart attempted (check: journalctl -u fredy)"
      exit 1
    }

    msg_info "Backing up Data"
    local backup_dir="/opt/fredy-backup-$$"
    rm -rf "${backup_dir}" || abort_update
    mkdir -p "${backup_dir}/db" "${backup_dir}/conf" || abort_update
    if [[ -d /var/lib/fredy/db ]]; then
      cp -a /var/lib/fredy/db/. "${backup_dir}/db/" || abort_update
    fi
    if [[ -d /var/lib/fredy/conf && -n "$(ls -A /var/lib/fredy/conf 2>/dev/null)" ]]; then
      cp -a /var/lib/fredy/conf/. "${backup_dir}/conf/" || abort_update
    fi
    if [[ -d /var/lib/fredy/.cache/clearcote ]]; then
      cp -a /var/lib/fredy/.cache/clearcote "${backup_dir}/clearcote" || abort_update
    fi
    msg_ok "Backed up Data"

    # CLEAN_INSTALL_KEEP carries conf/ and db/ through the clean install:
    # /opt/fredy/conf and /opt/fredy/db are symlinks into /var/lib/fredy, so
    # the target wipe prunes inside the link targets and the symlinks
    # themselves survive. The snapshot above is the fallback copy.
    msg_info "Fetching ${APP} ${CHECK_UPDATE_RELEASE}"
    if ! CLEAN_INSTALL=1 CLEAN_INSTALL_KEEP="conf db" fetch_and_deploy_gh_release "fredy" "orangecoding/fredy" "tarball" "${CHECK_UPDATE_RELEASE}" "/opt/fredy"; then
      abort_update
    fi
    msg_ok "Fetched ${APP}"

    msg_info "Ensuring Data Links"
    if [[ ! -e /opt/fredy/db && ! -L /opt/fredy/db ]]; then
      ln -s /var/lib/fredy/db /opt/fredy/db || abort_update
    fi
    if [[ ! -e /opt/fredy/conf && ! -L /opt/fredy/conf ]]; then
      ln -s /var/lib/fredy/conf /opt/fredy/conf || abort_update
    fi
    mkdir -p /var/lib/fredy/db /var/lib/fredy/conf /var/lib/fredy/.cache || abort_update
    if [[ ! -f /var/lib/fredy/conf/config.json ]]; then
      printf '%s\n' '{"sqlitepath":"/db"}' >/var/lib/fredy/conf/config.json || abort_update
    fi
    msg_ok "Ensured Data Links"

    # The clean install wiped node_modules, so native addons
    # (better-sqlite3, sharp) must rebuild: reinstall the build tools
    # the installer purged, then purge them again after the build.
    msg_info "Installing Build Tools"
    $STD apt-get install -y build-essential python3 || abort_update
    msg_ok "Installed Build Tools"

    msg_info "Building ${APP} (Patience)"
    cd /opt/fredy || abort_update
    $STD yarn install --frozen-lockfile --network-timeout 600000 || abort_update
    $STD yarn build:frontend || abort_update
    msg_ok "Built ${APP}"

    $STD apt-get purge -y python3 make g++ || true
    $STD apt-get autoremove -y || true

    msg_info "Restoring Data"
    if [[ -d "${backup_dir}/db" && -n "$(ls -A "${backup_dir}/db" 2>/dev/null)" ]]; then
      mkdir -p /var/lib/fredy/db || abort_update
      cp -a "${backup_dir}/db/." /var/lib/fredy/db/ || abort_update
    fi
    if [[ -d "${backup_dir}/conf" && -n "$(ls -A "${backup_dir}/conf" 2>/dev/null)" ]]; then
      mkdir -p /var/lib/fredy/conf || abort_update
      cp -a "${backup_dir}/conf/." /var/lib/fredy/conf/ || abort_update
    fi
    if [[ -d "${backup_dir}/clearcote" ]]; then
      rm -rf /var/lib/fredy/.cache/clearcote || abort_update
      cp -a "${backup_dir}/clearcote" /var/lib/fredy/.cache/clearcote || abort_update
    fi
    chown -R fredy:fredy /var/lib/fredy || abort_update
    rm -rf "${backup_dir}" || abort_update
    msg_ok "Restored Data"

    msg_info "Starting Service"
    systemctl start fredy || abort_update
    _fredy_stopped=0
    msg_ok "Started Service"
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
# Scheme-less on purpose: Fredy serves plain HTTP on 9998, and a bare
# host:port keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9998${CL}"
echo -e "${INFO}${YW} Administrator credentials are in /root/.fredy-credentials inside the container (mode 600). Sign in and change the password immediately.${CL}"
