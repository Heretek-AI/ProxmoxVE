#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.gnuhealth.org

APP="GNU Health"
var_tags="${var_tags:-health;hospital;medical}"
# Honest sizing: GNU Health HIS is a full hospital information system,
# not a web leaf. The pinned stack builds psycopg2 from source (system
# gcc + libpq headers), installs LibreOffice headless for report
# conversion (upstream's documented Debian server requirement),
# runs PostgreSQL 17, gunicorn and nginx, and keeps patient
# attachments on disk under /opt/gnuhealth/his-50/attach. 2 CPU /
# 4 GB RAM / 20 GB disk is the floor this script provisions so the
# build does not OOM and the disk does not fill with the venv,
# LibreOffice and PostgreSQL data. Real clinics will want more disk
# for attachments and backups.
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_gnu_health_fqdn: hostname or IP literal the self-signed nginx
# certificate is issued for (empty = the container IP, for a first
# look). var_gnu_health_admin_email: email recorded on the Tryton
# admin user at instance creation (empty = admin@example.com).
# var_gnu_health_version is only a hint for /usr/bin/update: empty
# means latest, which the guest updater resolves inside the 5.0
# series; the installer default pin is recorded in the guest.
export var_gnu_health_fqdn="${var_gnu_health_fqdn:-}"
export var_gnu_health_admin_email="${var_gnu_health_admin_email:-}"
export var_gnu_health_version="${var_gnu_health_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/gnu-health-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="gnu-health"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/gnuhealth/his-50/venv/bin/trytond-admin || ! -f /opt/gnuhealth/his-50/etc/trytond.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/gnu-health-update ]]; then
    msg_error "GNU Health updater not found at /usr/local/bin/gnu-health-update; reinstall ${APP}."
    exit 1
  fi

  # gnu-health-update snapshots the database, the etc tree and the
  # pip freeze first, then upgrades gnuhealth inside the existing
  # venv from the recorded pip constraints, refreshes the instance
  # with trytond-admin --all (the same refresh ghcontrol runs),
  # restarts the gunicorn service and gates on the HTTPS probe. On
  # failure it reinstalls the previous pin, refreshes again and
  # re-probes; database migrations may not be reversible by a
  # downgrade, in which case the snapshot dump is the restore point.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/gnu-health-update "${var_gnu_health_version:-latest}"; then
    msg_error "Updating ${APP} failed (see output above; snapshots are under /var/backups/gnu-health). Check: journalctl -u gnuhealth -u nginx -n 50"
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
echo -e "${INFO}${YW} Web service (self-signed certificate until you install a real one):${CL}"
if [[ -n "${var_gnu_health_fqdn:-}" ]]; then
  echo -e "${TAB}${GATEWAY}${BGN}https://${var_gnu_health_fqdn}${CL}"
else
  echo -e "${TAB}${GATEWAY}${BGN}https://${IP}${CL}"
fi
echo -e "${INFO}${YW} The database password and the Tryton admin password were generated at install time into /root/gnu-health.creds (mode 0600, never printed). Log in as user admin, then change the password after first login.${CL}"
echo -e "${INFO}${YW} This container is the SERVER only. Staff workstations run the separate GTK gnuhealth-client (its own venv plus system GTK packages); without a client there is no user interface. Install the client on workstations, point it at this container, create your company (health centre) in the first-login wizard, and only then add users.${CL}"
echo -e "${INFO}${YW} Allow 443/tcp to this container in the Proxmox host firewall. PostgreSQL deliberately stays on loopback inside the container and is not exposed. Patient data needs encrypted storage and NTP sync on the host/container: this script cannot provide LUKS or time sync for you beyond what the host already gives the container.${CL}"
