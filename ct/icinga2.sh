#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://icinga.com

APP="Icinga2"
var_tags="${var_tags:-monitoring;alerting;observability}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' icinga2 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"

  # IcingaDB database schema upgrades: the icingadb package ships SQL
  # migration files (/usr/share/icingadb/schema/mysql/upgrades/*.sql)
  # but its postinst does not apply them, and the upgraded daemon
  # refuses to start against a database whose icingadb_schema version
  # is behind the binary. `icinga2 daemon -C` does not detect that
  # mismatch. So: BEFORE changing any package, prove MariaDB is running
  # and read the current schema version (abort untouched if that cannot
  # be proven); stop IcingaDB; after the package upgrade, apply every
  # outstanding migration in schema-bump order and verify the database
  # reached the version the installed package expects before restarting
  # the daemon.
  local icingadb_db_pass=""
  if [[ -f /root/.icinga2-credentials ]]; then
    icingadb_db_pass="$(sed -n 's/^ICINGADB_DB_PASSWORD=//p' /root/.icinga2-credentials | head -n 1)"
  fi
  if [[ -z "${icingadb_db_pass}" ]]; then
    msg_error "ICINGADB_DB_PASSWORD not found in /root/.icinga2-credentials; cannot verify the IcingaDB schema. Aborting before any changes."
    exit 1
  fi

  # Run mysql with the password in a 0600 defaults file, never in argv.
  icingadb_mysql() {
    local cnf=""
    cnf="$(mktemp)"
    chmod 600 "${cnf}"
    printf '[client]\nuser=icingadb\npassword=%s\n' "${icingadb_db_pass}" >"${cnf}"
    mysql --defaults-extra-file="${cnf}" "$@"
    local rc=$?
    rm -f "${cnf}"
    return "${rc}"
  }

  icingadb_schema_version() {
    icingadb_mysql -N -B icingadb -e "SELECT COALESCE(MAX(version), 0) FROM icingadb_schema;" 2>/dev/null || true
  }

  # The schema-bump integer a migration/schema file declares in its
  # final INSERT INTO icingadb_schema ... VALUES (<n>, ...).
  icingadb_schema_bump_of() {
    tac "$1" 2>/dev/null | grep -m1 -oE 'VALUES[[:space:]]*\([0-9]+' | grep -oE '[0-9]+' || true
  }

  if ! systemctl is-active --quiet mariadb; then
    msg_error "MariaDB is not running; cannot verify the IcingaDB schema version. Aborting before any changes; check: journalctl -u mariadb"
    exit 1
  fi
  local current_schema_version=""
  current_schema_version="$(icingadb_schema_version)"
  if [[ ! "${current_schema_version}" =~ ^[0-9]+$ ]]; then
    msg_error "Could not read the IcingaDB schema version (icingadb_schema table) from the icingadb database; aborting before any changes. Apply the outstanding schema migrations manually, then re-run the update."
    exit 1
  fi

  $STD apt-get update
  msg_ok "Updated Package Lists"

  if systemctl is-active --quiet icingadb; then
    msg_info "Stopping IcingaDB for the package upgrade"
    $STD systemctl stop icingadb
    msg_ok "Stopped IcingaDB"
  fi

  msg_info "Upgrading ${APP} Packages"
  # The installer adds the official Icinga apt repository
  # (packages.icinga.com, signed-by the icinga-archive-keyring) — upgrades
  # keep flowing from there. apt-get upgrade covers icinga2, icingadb,
  # icingadb-redis, icingadb-web, icingaweb2 and icingacli together, so the
  # daemon and the web UI never drift apart. Config files under
  # /etc/icinga2, /etc/icingadb and /etc/icingaweb2 (including the generated
  # credentials in /root/.icinga2-credentials) are preserved by dpkg conffile
  # handling. The IcingaDB schema is migrated explicitly below, before
  # the daemon is restarted.
  DEBIAN_FRONTEND=noninteractive $STD apt-get install -y \
    icinga2 icingadb icingadb-redis icingadb-web icingaweb2 icingacli monitoring-plugins
  DEBIAN_FRONTEND=noninteractive $STD apt-get upgrade -y
  msg_ok "Upgraded ${APP} Packages"

  msg_info "Applying IcingaDB Schema Migrations"
  local schema_target=""
  if [[ -f /usr/share/icingadb/schema/mysql/schema.sql ]]; then
    schema_target="$(icingadb_schema_bump_of /usr/share/icingadb/schema/mysql/schema.sql)"
  fi
  if [[ ! "${schema_target}" =~ ^[0-9]+$ ]]; then
    msg_error "Could not determine the IcingaDB schema version expected by the installed package (/usr/share/icingadb/schema/mysql/schema.sql missing or unparseable); refusing to start IcingaDB. Apply the outstanding migrations manually per the IcingaDB upgrade docs, then start icingadb."
    exit 1
  fi
  local upgrades_dir="/usr/share/icingadb/schema/mysql/upgrades"
  local migration_list="" migration_file="" bump=""
  if [[ -d "${upgrades_dir}" ]]; then
    for migration_file in "${upgrades_dir}"/*.sql; do
      [[ -e "${migration_file}" ]] || continue
      bump="$(icingadb_schema_bump_of "${migration_file}")"
      if [[ ! "${bump}" =~ ^[0-9]+$ ]]; then
        msg_error "IcingaDB migration ${migration_file} does not declare a schema version; refusing to guess. Apply the outstanding migrations manually per the IcingaDB upgrade docs."
        exit 1
      fi
      migration_list+="${bump} ${migration_file}"$'\n'
    done
  fi
  # Apply migrations in schema-bump order (filename order is NOT bump
  # order: e.g. 1.0.0.sql bumps to 3 while 1.0.0-rc2.sql bumps to 2).
  while read -r bump migration_file; do
    [[ -n "${bump}" ]] || continue
    if [[ "${bump}" -gt "${current_schema_version}" ]]; then
      msg_info "Applying IcingaDB schema migration to version ${bump}: $(basename "${migration_file}")"
      if ! icingadb_mysql icingadb <"${migration_file}"; then
        msg_error "Failed to apply IcingaDB schema migration ${migration_file}; IcingaDB was left stopped. Fix the database manually (per the IcingaDB upgrade docs) and start it with: systemctl start icingadb"
        exit 1
      fi
      current_schema_version="${bump}"
    fi
  done <<<"$(printf '%s' "${migration_list}" | sort -n)"
  local final_schema_version=""
  final_schema_version="$(icingadb_schema_version)"
  if [[ ! "${final_schema_version}" =~ ^[0-9]+$ ]]; then
    msg_error "Could not re-read the IcingaDB schema version after applying migrations; refusing to start IcingaDB. Check: journalctl -u icingadb"
    exit 1
  fi
  if [[ "${final_schema_version}" -ne "${schema_target}" ]]; then
    msg_error "IcingaDB schema is at version ${final_schema_version} but the installed package expects version ${schema_target}; refusing to start the upgraded daemon. Apply the outstanding migrations manually per the IcingaDB upgrade docs, then start it with: systemctl start icingadb"
    exit 1
  fi
  msg_ok "IcingaDB Schema Migrations Applied (schema version ${final_schema_version})"

  msg_info "Validating Icinga2 Configuration"
  if ! icinga2 daemon -C >/dev/null 2>&1; then
    msg_error "Icinga2 configuration validation failed; check: icinga2 daemon -C"
    exit 1
  fi
  msg_ok "Validated Icinga2 Configuration"

  msg_info "Restarting Services"
  $STD systemctl restart icingadb-redis icingadb icinga2 apache2
  msg_ok "Restarted Services"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/icingaweb2${CL}"
echo -e "${INFO}${YW} Generated credentials (MariaDB, Icinga Web admin, Icinga2 API) are in /root/.icinga2-credentials (mode 600).${CL}"
echo -e "${INFO}${YW} The web UI is plain HTTP on port 80 — put it behind TLS/a reverse proxy before exposing it beyond a trusted LAN/VPN.${CL}"
