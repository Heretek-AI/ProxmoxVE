#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rr-/szurubooru

APP="szurubooru"
var_tags="${var_tags:-imageboard;media;danbooru}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/szurubooru/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Pinned upstream commit (no release assets are published). Bump together
  # with install/szurubooru-install.sh to move existing containers.
  local SZURUBOORU_COMMIT="2c4686b81c0787aa5bb6666e4fd3886a89af8705"

  # Completion marker: recorded only after dependencies, migrations, client
  # rebuild and service restarts succeed. A checkout alone must never count
  # as a completed update: if pip install or a migration fails after
  # checkout, HEAD already points at the pinned commit, so comparing HEAD
  # alone would make a retry wrongly report "No update required" and leave
  # the services stopped.
  local version_marker="/opt/szurubooru/.installed-commit"
  local services_stopped=0
  # Only a backup whose copy completed in this attempt may be restored from;
  # a failed copy must never overwrite the intact config/data.
  local backup_valid=0

  # On any failure after the services were stopped, restore the backed-up
  # configuration and restart the services (with whatever code is on disk) so
  # a failed update preserves availability. The marker is deliberately not
  # written on this path, so a retry re-runs the remaining steps below.
  restore_services_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${services_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restoring configuration and restarting services!"
      if [[ "${backup_valid}" -eq 1 ]]; then
        cp /opt/szurubooru_config_backup /opt/szurubooru/server/config.yaml 2>/dev/null || true
        cp /opt/szurubooru_env_backup /etc/szurubooru.env 2>/dev/null || true
        rm -rf /var/lib/szurubooru/data
        cp -r /opt/szurubooru_data_backup /var/lib/szurubooru/data 2>/dev/null || true
        chown -R szurubooru:szurubooru /var/lib/szurubooru/data 2>/dev/null || true
      fi
      systemctl start szurubooru 2>/dev/null || true
      systemctl restart nginx 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restore_services_on_failure EXIT

  msg_info "Checking for Updates"
  cd /opt/szurubooru || exit
  CURRENT_COMMIT=$(git rev-parse HEAD)
  INSTALLED_COMMIT="$(cat "${version_marker}" 2>/dev/null || true)"
  if [[ "${CURRENT_COMMIT}" == "${SZURUBOORU_COMMIT}" && "${INSTALLED_COMMIT}" == "${SZURUBOORU_COMMIT}" ]]; then
    trap - EXIT
    msg_ok "No update required. Already at ${SZURUBOORU_COMMIT}."
    exit
  fi

  msg_info "Ensuring Dependencies"
  ensure_dependencies ffmpeg nginx libavif-dev libheif-dev
  msg_ok "Ensured Dependencies"

  msg_info "Stopping Services"
  systemctl stop szurubooru
  services_stopped=1
  systemctl stop nginx
  msg_ok "Stopped Services"

  msg_info "Backing up Data"
  # secret in config.yaml salts password hashes and filenames for static
  # content, and /etc/szurubooru.env carries the database password. Both must
  # never change across an update.
  cp /opt/szurubooru/server/config.yaml /opt/szurubooru_config_backup && cp /etc/szurubooru.env /opt/szurubooru_env_backup && cp -r /var/lib/szurubooru/data /opt/szurubooru_data_backup && backup_valid=1
  msg_ok "Backed up Data"

  msg_info "Updating ${APP} to ${SZURUBOORU_COMMIT}"
  $STD git fetch --quiet origin "${SZURUBOORU_COMMIT}"
  $STD git checkout --quiet "${SZURUBOORU_COMMIT}"
  msg_ok "Updated ${APP} to ${SZURUBOORU_COMMIT}"

  msg_info "Restoring Data"
  if [[ "${backup_valid}" -eq 1 ]]; then
    cp /opt/szurubooru_config_backup /opt/szurubooru/server/config.yaml
    cp /opt/szurubooru_env_backup /etc/szurubooru.env
    chown root:szurubooru /opt/szurubooru/server/config.yaml
    chmod 0640 /opt/szurubooru/server/config.yaml
    chmod 0600 /etc/szurubooru.env
    rm -rf /var/lib/szurubooru/data
    cp -r /opt/szurubooru_data_backup /var/lib/szurubooru/data
    chown -R szurubooru:szurubooru /var/lib/szurubooru/data
  fi
  rm -rf /opt/szurubooru_data_backup /opt/szurubooru_config_backup /opt/szurubooru_env_backup
  msg_ok "Restored Data"

  msg_info "Installing Dependencies"
  PYTHON_VERSION="3.12" setup_uv
  export UV_PYTHON_INSTALL_DIR="/opt/uv-python"
  mkdir -p "$UV_PYTHON_INSTALL_DIR"
  chmod 0755 "$UV_PYTHON_INSTALL_DIR"
  $STD uv python install 3.12
  chown -R root:root /opt/uv-python
  chmod -R a+rX /opt/uv-python
  cd /opt/szurubooru/server || exit
  if [[ ! -x .venv/bin/python ]]; then
    $STD uv venv --clear --python 3.12 .venv
    $STD .venv/bin/python -m ensurepip --upgrade
  fi
  $STD .venv/bin/python -m pip install --upgrade pip
  $STD .venv/bin/python -m pip install -r requirements.txt waitress 'psycopg[binary]'
  NODE_VERSION="22" setup_nodejs
  msg_ok "Installed Dependencies"

  msg_info "Building szurubooru Client"
  cd /opt/szurubooru/client || exit
  $STD npm install --ignore-scripts --no-audit --no-fund
  $STD env BASE_URL="/" BUILD_INFO="latest" node build.js --gzip
  mkdir -p /var/lib/szurubooru/client
  rm -rf /var/lib/szurubooru/client/*
  cp -r public/. /var/lib/szurubooru/client/
  msg_ok "Building szurubooru Client"

  msg_info "Running Database Migrations"
  cd /opt/szurubooru/server || exit
  $STD .venv/bin/alembic upgrade head
  msg_ok "Ran Database Migrations"

  msg_info "Starting Services"
  systemctl start szurubooru
  systemctl restart nginx
  msg_ok "Started Services"

  # Record completion only now that every step above succeeded.
  printf '%s\n' "${SZURUBOORU_COMMIT}" >/opt/szurubooru/.installed-commit
  trap - EXIT
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Register the first account in the browser: it becomes the administrator. No default credentials exist.${CL}"
