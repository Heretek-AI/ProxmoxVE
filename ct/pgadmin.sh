#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.pgadmin.org

APP="pgAdmin 4"
var_tags="${var_tags:-database;postgres;postgresql;admin}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/pgadmin-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="pgadmin"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /usr/pgadmin4/web ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # The pgAdmin APT repo file is written by install/pgadmin-install.sh;
  # recreate it if it was removed, so apt can never silently fall back
  # to Debian's (non-existent) pgadmin4 package. Same signed-by pin.
  if [[ ! -f /etc/apt/sources.list.d/pgadmin4.sources ]]; then
    local pgadmin_codename=""
    pgadmin_codename="$(
      . /etc/os-release
      echo "${VERSION_CODENAME:-}"
    )"
    case "${pgadmin_codename}" in
    trixie | bookworm) ;;
    *)
      msg_error "Unsupported Debian codename: ${pgadmin_codename:-unknown} (pgAdmin publishes trixie/bookworm). Restore the pgAdmin APT repository manually."
      exit 1
      ;;
    esac
    $STD mkdir -p /etc/apt/keyrings
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://www.pgadmin.org/static/packages_pgadmin_org.pub" | gpg --batch --yes --dearmor -o /etc/apt/keyrings/packages-pgadmin-org.gpg; then
      msg_error "Failed to download the pgAdmin repository signing key; refusing to continue."
      exit 1
    fi
    chmod 644 /etc/apt/keyrings/packages-pgadmin-org.gpg
    cat <<EOF >/etc/apt/sources.list.d/pgadmin4.sources
Types: deb
URIs: https://ftp.postgresql.org/pub/pgadmin/pgadmin4/apt/${pgadmin_codename}
Suites: pgadmin4
Components: main
Signed-By: /etc/apt/keyrings/packages-pgadmin-org.gpg
EOF
    rm -f /etc/apt/sources.list.d/pgadmin4.list
  fi

  apt_update_safe

  local pgadmin_current=""
  pgadmin_current="$(dpkg-query -W -f='${Version}' pgadmin4-server 2>/dev/null || echo '')"
  local pgadmin_candidate=""
  pgadmin_candidate="$(apt-cache policy pgadmin4-server 2>/dev/null | awk '/Candidate:/ { print $2; exit }')"
  if [[ -z "${pgadmin_current}" ]]; then
    msg_error "pgadmin4-server is not installed via dpkg; refusing to update."
    exit 1
  fi
  if [[ -z "${pgadmin_candidate}" || "${pgadmin_candidate}" == "(none)" ]]; then
    msg_error "No pgadmin4-server candidate in the pgAdmin APT repository; refusing to update."
    exit 1
  fi
  if [[ "${pgadmin_current}" == "${pgadmin_candidate}" ]]; then
    msg_ok "${APP} is already at ${pgadmin_current} - no update required."
    exit
  fi

  # Back up the live state before apt replaces /usr/pgadmin4 (the
  # package preinst wipes the venv and web tree). The SQLite config DB
  # holds every registered server and the user accounts; the log and
  # session trees are expendable but cheap to keep. A backup directory
  # is created fresh per attempt, so a stale backup from a failed run
  # can never resurrect state the operator removed in the meantime.
  local pgadmin_backup_dir=""
  pgadmin_backup_dir="$(mktemp -d /var/lib/pgadmin/.update-backup.XXXXXX)"

  # Stop pgAdmin before taking either snapshot and keep it stopped
  # through package installation and restoration: a server saved while
  # the service is still up would be overwritten by the older snapshot
  # on restore and silently lost.
  if ! systemctl stop pgadmin4; then
    msg_error "Failed to stop pgadmin4 before backing up data; aborting update."
    rm -rf "${pgadmin_backup_dir}"
    exit 1
  fi

  msg_info "Backing Up pgAdmin Data"
  if [[ -f /var/lib/pgadmin/pgadmin4.db ]]; then
    if ! cp -a /var/lib/pgadmin/pgadmin4.db "${pgadmin_backup_dir}/pgadmin4.db"; then
      msg_error "Failed to back up /var/lib/pgadmin/pgadmin4.db; aborting update."
      rm -rf "${pgadmin_backup_dir}"
      systemctl restart pgadmin4 || true
      exit 1
    fi
  fi
  if [[ -d /var/lib/pgadmin/storage ]]; then
    if ! cp -a /var/lib/pgadmin/storage "${pgadmin_backup_dir}/storage"; then
      msg_error "Failed to back up /var/lib/pgadmin/storage; aborting update."
      rm -rf "${pgadmin_backup_dir}"
      systemctl restart pgadmin4 || true
      exit 1
    fi
  fi
  msg_ok "Backed Up pgAdmin Data"

  cleanup_pgadmin_update() {
    rm -rf "${pgadmin_backup_dir}" || true
  }

  recover_pgadmin_update() {
    local restore_failed=0
    msg_warn "Update failed; restoring pgAdmin data and restarting the service."
    if [[ -f "${pgadmin_backup_dir}/pgadmin4.db" ]]; then
      if ! install -m 0600 -o www-data -g www-data "${pgadmin_backup_dir}/pgadmin4.db" /var/lib/pgadmin/pgadmin4.db; then
        restore_failed=1
      fi
    fi
    if [[ -d "${pgadmin_backup_dir}/storage" ]]; then
      if ! cp -a "${pgadmin_backup_dir}/storage/." /var/lib/pgadmin/storage/ 2>/dev/null; then
        restore_failed=1
      fi
    fi
    chown -R www-data:www-data /var/lib/pgadmin "${pgadmin_backup_dir}" 2>/dev/null || true
    if [[ "${restore_failed}" == 1 ]]; then
      # Keep the intact backups for manual recovery instead of
      # deleting them: the live files cannot be trusted.
      msg_error "Failed to restore pgAdmin data; backups retained at ${pgadmin_backup_dir} - copy them back manually and restart pgadmin4."
    else
      cleanup_pgadmin_update
    fi
    systemctl restart pgadmin4 || true
  }

  msg_info "Updating ${APP}"
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "pgadmin4-server=${pgadmin_candidate}"; then
    msg_error "Failed to install pgadmin4-server ${pgadmin_candidate}."
    recover_pgadmin_update
    exit 1
  fi
  msg_ok "Updated ${APP} to ${pgadmin_candidate}"

  # The package only replaces /usr/pgadmin4; /var/lib/pgadmin survives.
  # Restore the pre-update copies anyway so a half-written DB from a
  # failed postinst/request during the upgrade window cannot stick.
  # Only files THIS attempt backed up are restored (a file deleted by
  # the operator between backup and restore stays deleted on failure,
  # and on success the live tree — already the new version's — is kept).
  msg_info "Restoring pgAdmin Data"
  if [[ -f "${pgadmin_backup_dir}/pgadmin4.db" ]]; then
    if ! install -m 0600 -o www-data -g www-data "${pgadmin_backup_dir}/pgadmin4.db" /var/lib/pgadmin/pgadmin4.db; then
      msg_error "Failed to restore /var/lib/pgadmin/pgadmin4.db."
      recover_pgadmin_update
      exit 1
    fi
  fi
  if [[ -d "${pgadmin_backup_dir}/storage" ]]; then
    if ! cp -a "${pgadmin_backup_dir}/storage/." /var/lib/pgadmin/storage/ 2>/dev/null; then
      msg_error "Failed to restore /var/lib/pgadmin/storage."
      recover_pgadmin_update
      exit 1
    fi
  fi
  chown -R www-data:www-data /var/lib/pgadmin /var/log/pgadmin 2>/dev/null || true
  cleanup_pgadmin_update
  msg_ok "Restored pgAdmin Data"

  msg_info "Restarting Service"
  if ! systemctl restart pgadmin4; then
    msg_error "Failed to restart pgadmin4 after the update. Check: journalctl -u pgadmin4"
    exit 1
  fi
  msg_ok "Restarted Service"

  # Bounded readiness probe on the real login route (only HTTP 200
  # counts; a 5xx answer means the login page is broken, not ready).
  local pgadmin_ready=0
  local pgadmin_deadline=$((SECONDS + 90))
  local pgadmin_code=""
  while ((SECONDS < pgadmin_deadline)); do
    pgadmin_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:5050/login 2>/dev/null || true)"
    if [[ "${pgadmin_code}" == "200" ]]; then
      pgadmin_ready=1
      break
    fi
    sleep 2
  done
  if [[ "${pgadmin_ready}" != 1 ]]; then
    msg_error "${APP} did not answer on http://127.0.0.1:5050/login within 90 seconds after the update. Check: journalctl -u pgadmin4"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5050${CL}"
echo -e "${INFO}${YW} Administrator credentials are in /root/.pgadmin-credentials inside the container (mode 600). Change the password after first login.${CL}"
echo -e "${INFO}${YW} Add your PostgreSQL servers in the UI (they can live on other hosts); pgAdmin needs no local PostgreSQL server.${CL}"
