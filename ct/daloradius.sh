#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lirantal/daloradius

APP="daloRADIUS"
var_tags="${var_tags:-network;radius;authentication;hotspot}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# FreeRADIUS's Debian unit sets ProtectKernelTunables=yes; upstream's own
# installer (setup/install.sh) refuses to run in an LXC without it and
# tells the operator to enable nesting. Enable nesting up front so the
# service namespace can be created instead of failing at first start.
var_nesting="${var_nesting:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by lowercasing it, so
# APP="daloRADIUS" would yield nsapp "daloradius" only by luck of the
# existing casing; pin it explicitly AFTER variables() so core always
# resolves install/daloradius-install.sh.
NSAPP="daloradius"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /var/www/daloradius/app/common/includes/daloradius.conf.php ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Pinned upstream release, identical to install/daloradius-install.sh.
  # The update re-downloads and checksum-verifies the tarball BEFORE
  # touching the running services, then swaps only the app tree at
  # /var/www/daloradius. The database (MariaDB datadir), the operator
  # config (app/common/includes/daloradius.conf.php inside the tree),
  # FreeRADIUS config, Apache site configs and credentials are never
  # touched by an update; new schema migrations are NOT auto-applied
  # (upstream ships them as one-off SQL files under contrib/db/migrations/,
  # and applying them unattended to a live radius database is unsafe).
  local DALO_VERSION="2.4"
  local DALO_COMMIT="c66615d130db0545a490e8fb63e7f9c5bb9d756a"
  local DALO_SHA256="1b2047577b633086aa964e46157339f7a679113d3978c95d99d5f01f546d8811"
  local DALO_ROOT="/var/www/daloradius"

  local tmp
  tmp="$(mktemp -d)"
  msg_info "Downloading daloRADIUS ${DALO_VERSION}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    "https://github.com/lirantal/daloradius/archive/refs/tags/${DALO_VERSION}.tar.gz" -o "${tmp}/daloradius.tar.gz"; then
    msg_error "Download of daloRADIUS ${DALO_VERSION} failed; refusing to update, existing installation untouched"
    rm -rf "$tmp"
    exit 1
  fi
  if ! echo "${DALO_SHA256}  ${tmp}/daloradius.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for daloRADIUS ${DALO_VERSION}; refusing to update, existing installation untouched"
    rm -rf "$tmp"
    exit 1
  fi
  msg_ok "Verified daloRADIUS ${DALO_VERSION} checksum"

  msg_info "Staging daloRADIUS ${DALO_VERSION}"
  mkdir -p "${tmp}/new"
  if ! tar xzf "${tmp}/daloradius.tar.gz" -C "${tmp}/new" --strip-components=1 ||
    [[ ! -f "${tmp}/new/app/common/includes/daloradius.conf.php.sample" ]] ||
    [[ ! -f "${tmp}/new/contrib/db/mariadb-daloradius.sql" ]]; then
    msg_error "Failed to extract daloRADIUS ${DALO_VERSION} (unexpected tarball layout); refusing to update, existing installation untouched"
    rm -rf "$tmp"
    exit 1
  fi
  msg_ok "Staged daloRADIUS ${DALO_VERSION}"

  # Preserve the live operator config across the tree swap: it lives
  # inside the app tree and holds the DB credentials and per-instance
  # secrets generated at install time. Copy it into the staged tree
  # (mode 0660 www-data, as the installer writes it) BEFORE the swap.
  if ! install -m 0660 -o www-data -g www-data \
    "${DALO_ROOT}/app/common/includes/daloradius.conf.php" \
    "${tmp}/new/app/common/includes/daloradius.conf.php"; then
    msg_error "Failed to preserve daloRADIUS config; refusing to update, existing installation untouched"
    rm -rf "$tmp"
    exit 1
  fi
  # The release tarball ships no var/ directory; recreate the layout
  # the installer created and carry over any existing var contents
  # (logs/backups) so the swap loses no application state.
  mkdir -p "${tmp}/new/var/log" "${tmp}/new/var/backup"
  if [[ -d "${DALO_ROOT}/var" ]]; then
    cp -a "${DALO_ROOT}/var/." "${tmp}/new/var/" 2>/dev/null || true
  fi
  chown -R www-data:www-data "${tmp}/new/var"
  chmod -R 0775 "${tmp}/new/var"

  msg_info "Stopping Services"
  systemctl stop apache2 >/dev/null 2>&1 || true
  msg_ok "Stopped Services"

  # Swap the app tree as a rename (staged tree sits next to the live
  # one on the same filesystem). On any move failure, restore the
  # previous tree so the running config is never lost.
  local stage_dir="${DALO_ROOT}.stage-$$"
  local prev_dir="${DALO_ROOT}.prev"
  rm -rf "${stage_dir}"
  if ! mv "${tmp}/new" "${stage_dir}"; then
    msg_error "Failed to stage updated tree - aborting update, existing installation untouched"
    systemctl start apache2 >/dev/null 2>&1 || true
    rm -rf "$tmp"
    exit 1
  fi
  rm -rf "$prev_dir"
  if ! mv "${DALO_ROOT}" "${prev_dir}" || ! mv "${stage_dir}" "${DALO_ROOT}"; then
    msg_error "Failed to swap in updated ${APP} tree - restoring previous tree"
    if [[ ! -d "${DALO_ROOT}" && -d "${prev_dir}" ]]; then
      mv "${prev_dir}" "${DALO_ROOT}" || true
    fi
    systemctl start apache2 >/dev/null 2>&1 || true
    rm -rf "$tmp" "${stage_dir}"
    exit 1
  fi
  printf '%s\n' "${DALO_COMMIT}" >"${DALO_ROOT}/VERSION"
  rm -rf "$tmp"
  msg_ok "Updated ${APP} tree to ${DALO_VERSION}"

  msg_info "Starting Services"
  if ! systemctl start apache2; then
    msg_error "Apache failed to start after update; restoring previous ${APP} tree (check: journalctl -u apache2)"
    systemctl stop apache2 >/dev/null 2>&1 || true
    rm -rf "${DALO_ROOT}"
    mv "${prev_dir}" "${DALO_ROOT}" || true
    systemctl start apache2 >/dev/null 2>&1 || true
    exit 1
  fi
  msg_ok "Started Services"

  # Bounded readiness check: both vhost ports must answer. Ports 80
  # (user portal) and 8000 (operator management) are the upstream
  # defaults this installer writes into /etc/apache2/ports.conf.
  local operators_ok=0
  local users_ok=0
  local attempt
  for attempt in $(seq 1 30); do
    if curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:8000/ 2>/dev/null; then
      operators_ok=1
    fi
    if curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:80/ 2>/dev/null; then
      users_ok=1
    fi
    if [[ "${operators_ok}" == "1" && "${users_ok}" == "1" ]]; then
      break
    fi
    sleep 2
  done
  if [[ "${operators_ok}" != "1" || "${users_ok}" != "1" ]]; then
    msg_error "Updated ${APP} web UI did not answer on ports 80/8000 - restoring previous tree (check: journalctl -u apache2)"
    systemctl stop apache2 >/dev/null 2>&1 || true
    rm -rf "${DALO_ROOT}"
    mv "${prev_dir}" "${DALO_ROOT}" || true
    systemctl start apache2 >/dev/null 2>&1 || true
    exit 1
  fi
  rm -rf "${prev_dir}"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up the MariaDB radius database before relying on this update; new upstream SQL migrations under contrib/db/migrations/ are NOT auto-applied - review and apply them manually after backing up."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Operator management interface:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8000${CL}"
echo -e "${INFO}${YW}User portal:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:80${CL}"
echo -e "${INFO}${YW}RADIUS authentication/accounting (UDP):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:1812${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:1813${CL}"
echo -e "${INFO}${YW}First operator login: administrator - see /root/daloradius-credentials inside the container (mode 0600).${CL}"
