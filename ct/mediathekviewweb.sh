#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mediathekviewweb.de | https://github.com/mediathekview/mediathekviewweb

APP="MediathekViewWeb"
var_tags="${var_tags:-media;search;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-12}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/mediathekviewweb ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Preserve the installation-owned files that live inside the source
  # tree across the clean source replacement below: .env (operator
  # config), data/ (film-list state) and compose.yaml (the generated
  # backend definitions — upstream ships docker-compose.yaml, never
  # compose.yaml, so a source re-fetch cannot restore it).
  # create_backup is idempotent, so an interrupted earlier attempt
  # keeps its last-known-good snapshot on retry.
  local backup_dir="/opt/mediathekviewweb.backup"
  if ! (BACKUP_DIR="${backup_dir}" create_backup \
    /opt/mediathekviewweb/.env \
    /opt/mediathekviewweb/data \
    /opt/mediathekviewweb/compose.yaml); then
    msg_error "Backup of ${APP} configuration failed; aborting update"
    exit 1
  fi

  msg_info "Stopping ${APP} Service"
  systemctl stop mediathekviewweb
  msg_ok "Stopped ${APP} Service"

  msg_info "Updating ${APP} Backends (Docker)"
  $STD docker compose -f /opt/mediathekviewweb/compose.yaml pull
  $STD docker compose -f /opt/mediathekviewweb/compose.yaml up -d opensearch valkey
  msg_ok "Updated ${APP} Backends"

  msg_info "Updating ${APP} (Patience)"
  local version_file="$HOME/.mediathekviewweb"
  local had_version_file=0
  local old_version=""
  if [[ -f "$version_file" ]]; then
    had_version_file=1
    old_version="$(cat "$version_file")"
  fi
  # Force source re-fetch: upstream publishes no GitHub releases or
  # tags (both API lists are empty; default branch master), so a
  # version-gated release check would never see an update — and the
  # release-metadata helper fails outright on the empty list. Resolve
  # the default-branch HEAD commit, download that explicit commit
  # archive, and deploy it with the core source-tarball tail; the
  # backed-up installation-owned files are restored over the fresh
  # tree immediately afterwards. Record the fetched commit only after
  # the build succeeds, so a failed update retries.
  local fetched_commit=""
  if ! fetched_commit="$(git ls-remote https://github.com/mediathekview/mediathekviewweb.git HEAD 2>/dev/null | awk '{print $1}')"; then
    fetched_commit=""
  fi
  local mvw_tmpdir=""
  mvw_tmpdir="$(mktemp -d)" || {
    msg_error "${APP} source fetch failed; check network connectivity and journalctl"
    systemctl start mediathekviewweb || true
    exit 1
  }
  if [[ -z "${fetched_commit}" ]] ||
    ! _download_source_tarball \
      "https://github.com/mediathekview/mediathekviewweb/archive/${fetched_commit}.tar.gz" \
      "${mvw_tmpdir}/mediathekviewweb-${fetched_commit}.tar.gz" ||
    ! (CLEAN_INSTALL=1 _deploy_source_tarball \
      "${mvw_tmpdir}/mediathekviewweb-${fetched_commit}.tar.gz" \
      "/opt/mediathekviewweb" "${mvw_tmpdir}"); then
    msg_error "${APP} source fetch failed; check network connectivity and journalctl"
    (BACKUP_DIR="${backup_dir}" restore_backup) || true
    rm -rf "${mvw_tmpdir}"
    systemctl start mediathekviewweb || true
    exit 1
  fi
  rm -rf "${mvw_tmpdir}"
  if ! (BACKUP_DIR="${backup_dir}" restore_backup); then
    msg_error "Restoring the preserved ${APP} configuration failed; service left stopped"
    exit 1
  fi
  cd /opt/mediathekviewweb || exit 1
  if ! $STD npm ci --prefix server ||
    ! $STD npm ci --prefix client ||
    ! $STD npm run build --prefix server ||
    ! $STD npm ci --omit=dev --prefix server ||
    ! $STD npm run build --prefix client; then
    msg_error "${APP} rebuild failed; service left stopped (fix the build, then run /usr/bin/update again)"
    exit 1
  fi
  rm -rf /opt/mediathekviewweb-runtime
  mkdir -p /opt/mediathekviewweb-runtime/client /opt/mediathekviewweb-runtime/data
  cp -R /opt/mediathekviewweb/server/dist/. /opt/mediathekviewweb-runtime/
  cp -R /opt/mediathekviewweb/client/dist/. /opt/mediathekviewweb-runtime/client/
  rm -rf /opt/mediathekviewweb-runtime/data
  ln -sfn /opt/mediathekviewweb/data /opt/mediathekviewweb-runtime/data
  chown -R mediathekviewweb:mediathekviewweb /opt/mediathekviewweb-runtime /opt/mediathekviewweb/data
  msg_ok "Updated ${APP}"

  # The rebuild succeeded: record the deployed commit now (not at fetch
  # time), so a failed build leaves the previous marker untouched.
  if [[ -n "${fetched_commit}" ]]; then
    printf '%s\n' "${fetched_commit}" >"${version_file}"
  elif [[ "${had_version_file}" == "1" ]]; then
    printf '%s\n' "${old_version}" >"${version_file}"
  fi

  msg_info "Starting ${APP} Service"
  systemctl start mediathekviewweb
  msg_ok "Started ${APP} Service"

  msg_info "Waiting for ${APP} readiness"
  # Probe the configured web port (WEBSERVER_PORT in .env, default
  # 8000), not a hardcoded one, so an operator-changed port verifies.
  local web_port="8000"
  local configured_port=""
  if [[ -f /opt/mediathekviewweb/.env ]]; then
    configured_port="$(awk -F= '/^WEBSERVER_PORT=/{print $2; exit}' /opt/mediathekviewweb/.env)"
    if [[ "${configured_port}" =~ ^[0-9]+$ ]]; then
      web_port="${configured_port}"
    fi
  fi
  local ready_ok=0
  local attempt
  for attempt in $(seq 1 90); do
    if curl -fsS --max-time 2 "http://127.0.0.1:${web_port}/stats" >/dev/null 2>&1; then
      ready_ok=1
      break
    fi
    if ! systemctl is-active --quiet mediathekviewweb; then
      break
    fi
    sleep 2
  done
  if [[ "$ready_ok" != "1" ]]; then
    msg_error "${APP} did not become ready within 180s (check: journalctl -u mediathekviewweb)"
    exit 1
  fi
  msg_ok "Verified ${APP} readiness"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8000${CL}"
echo -e "${INFO}${YW} First indexing of the film list runs after install; search becomes available once it finishes (check: journalctl -u mediathekviewweb -f).${CL}"
