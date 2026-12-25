#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenAEV-Platform/openaev

APP="OpenAEV"
var_tags="${var_tags:-security;bas;validation}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-50}"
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

  if [[ ! -f /opt/openaev/docker-compose.yml || ! -f /opt/openaev/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "openaev" "OpenAEV-Platform/openaev"; then
    # Core exposes the release as CHECK_UPDATE_RELEASE. Validate it
    # before stopping the
    # service or touching .env, so an empty value can never be written.
    local new_version="${CHECK_UPDATE_RELEASE#v}"
    if [[ -z "${new_version}" ]]; then
      msg_error "No release version returned for ${APP}; aborting update."
      exit 1
    fi
    local previous_version
    previous_version="$(sed -n 's/^OPENAEV_VERSION=//p' /opt/openaev/.env | head -n 1)"

    msg_info "Stopping ${APP} Services"
    systemctl stop openaev
    msg_ok "Stopped ${APP} Services"

    msg_info "Updating ${APP} Release"
    sed -i "s/^OPENAEV_VERSION=.*/OPENAEV_VERSION=${new_version}/" /opt/openaev/.env
    msg_ok "Updated ${APP} Release"

    msg_info "Pulling ${APP} Images"
    cd /opt/openaev || exit
    if ! $STD docker compose pull; then
      msg_error "Image pull failed; restoring OPENAEV_VERSION=${previous_version:-unknown} and restarting ${APP} Services"
      if [[ -n "${previous_version}" ]]; then
        sed -i "s/^OPENAEV_VERSION=.*/OPENAEV_VERSION=${previous_version}/" /opt/openaev/.env
      fi
      systemctl start openaev
      exit 1
    fi
    msg_ok "Pulled ${APP} Images"

    msg_info "Starting ${APP} Services"
    systemctl start openaev
    msg_ok "Started ${APP} Services"

    # The unit is Type=simple and does not fork until Compose reports
    # the platform healthy, so `systemctl start` can succeed while the
    # platform then fails to come up (bad image config, dependency never
    # healthy, crash loop). Wait for the health endpoint — the same
    # /api/health probe the compose healthcheck uses, with the key read
    # from .env, on the published OPENAEV_PORT — before recording the
    # release; otherwise a failed start would still advance the marker
    # and the next check would report "no update" over a dead platform.
    # On timeout, restore the previous OPENAEV_VERSION (mirroring the
    # pull-failure branch) so the next run retries this release.
    local health_key health_port ready_timeout deadline code
    health_key="$(sed -n 's/^OPENAEV_HEALTHCHECK_KEY=//p' /opt/openaev/.env | head -n 1)"
    health_port="$(sed -n 's/^OPENAEV_PORT=//p' /opt/openaev/.env | head -n 1)"
    health_port="${health_port:-8081}"
    ready_timeout="${OPENAEV_UPDATE_READY_TIMEOUT:-600}"
    deadline=$((SECONDS + ready_timeout))
    until ((SECONDS >= deadline)); do
      code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 "http://127.0.0.1:${health_port}/api/health?health_access_key=${health_key}" 2>/dev/null || true)
      if [[ "$code" == "200" ]]; then
        break
      fi
      sleep "${OPENAEV_UPDATE_READY_SLEEP:-10}"
    done
    if [[ "$code" != "200" ]]; then
      msg_error "${APP} did not become ready (health endpoint ${code:-no-response}); restoring OPENAEV_VERSION=${previous_version:-unknown} and restarting ${APP} Services"
      if [[ -n "${previous_version}" ]]; then
        sed -i "s/^OPENAEV_VERSION=.*/OPENAEV_VERSION=${previous_version}/" /opt/openaev/.env
      fi
      systemctl restart openaev || true
      exit 1
    fi

    # Record the installed version where check_for_gh_release reads it
    # ($HOME/.openaev, stored without the leading v).
    printf '%s\n' "${new_version}" >"$HOME/.openaev"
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8081${CL}"
echo -e "${INFO}${YW} Credentials are stored in /opt/openaev/CREDENTIALS.txt${CL}"
