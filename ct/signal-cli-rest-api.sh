#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bbernhard/signal-cli-rest-api

APP="Signal CLI REST API"
var_tags="${var_tags:-messaging;signal;chat;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("signalclirestapi-install"); set the slug explicitly AFTER
# variables() so core always resolves install/signal-cli-rest-api-install.sh
# (cf. ct/albyhub.sh pattern).
NSAPP="signal-cli-rest-api"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/signal-cli-rest-api/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Bounded readiness probe against the upstream health endpoint
  # (GET /v1/health). The Go HTTP frontend is the last part of the
  # upstream stack to come up (MODE=json-rpc first starts the
  # signal-cli daemon), so a 200 from the health endpoint is the
  # preferred signal and any other HTTP answer on the root path
  # also proves the frontend is serving. The loopback probe uses
  # a scheme variable (the upstream API is plain HTTP on a trusted
  # network) with explicit curl protocol limits. A container that
  # has already exited, or is stuck restarting, fails fast with
  # its log tail instead of burning the whole deadline.
  signal_wait_healthy() {
    local probe_scheme="${SIGNAL_CLI_REST_API_PROBE_SCHEME:-http}"
    case "${probe_scheme}" in
    http | https) ;;
    *) return 1 ;;
    esac
    local probe_url="${probe_scheme}://127.0.0.1:8080/v1/health"
    local root_url="${probe_scheme}://127.0.0.1:8080/"
    local deadline=$((SECONDS + 300))
    local code state
    while ((SECONDS < deadline)); do
      state="$(docker inspect -f '{{.State.Status}}' signal-cli-rest-api 2>/dev/null || true)"
      if [[ "${state}" == "exited" || "${state}" == "dead" || "${state}" == "restarting" ]]; then
        docker logs --tail 80 signal-cli-rest-api 2>/dev/null || true
        return 1
      fi
      code="$(curl --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
      case "${code}" in
      200) return 0 ;;
      *) ;;
      esac
      code="$(curl --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${root_url}" 2>/dev/null || true)"
      case "${code}" in
      000 | "") ;;
      *) return 0 ;;
      esac
      sleep 2
    done
    docker logs --tail 80 signal-cli-rest-api 2>/dev/null || true
    return 1
  }

  # Keep the previous Compose file for rollback: the candidate image is
  # pulled before anything running is touched, and a failed start
  # restores this copy (pinned to the previous image by rollback tag
  # below) instead of leaving the service offline. The env file (which holds AUTH_KEY)
  # and the bind-mounted data directory are never touched by an update.
  local backup_compose="/opt/signal-cli-rest-api/docker-compose.yml.bak"
  msg_info "Backing up Configuration"
  cp /opt/signal-cli-rest-api/docker-compose.yml "${backup_compose}"
  msg_ok "Backed up Configuration"

  # Pin the rollback backup to the running image's identity BEFORE any
  # pull: the backup otherwise preserves only the tag text, so after an
  # earlier update installed the floating ":latest" tag, a later failed
  # candidate pulled under that same tag would be reselected by a
  # rollback that restores the backup text. Capture the running
  # container's image ID (falling back to the configured local image
  # when the container is absent, e.g. the service is stopped), tag it
  # locally as rollback-<short-id>, and write that tag into the backup
  # so both restore branches start the previously working image. If the
  # previous image cannot be preserved, abort before pulling anything.
  local previous_image_id=""
  previous_image_id="$(docker inspect -f '{{.Image}}' signal-cli-rest-api 2>/dev/null || true)"
  if [[ ! "${previous_image_id}" =~ ^sha256:([0-9a-f]{12})[0-9a-f]{52}$ ]]; then
    local configured_image=""
    configured_image="$(sed -n 's/^[[:space:]]*image:[[:space:]]*//p' "${backup_compose}" | head -n 1 | awk '{print $1}')"
    if [[ -n "${configured_image}" ]]; then
      previous_image_id="$(docker image inspect -f '{{.Id}}' "${configured_image}" 2>/dev/null || true)"
    fi
  fi
  if [[ ! "${previous_image_id}" =~ ^sha256:([0-9a-f]{12})[0-9a-f]{52}$ ]]; then
    msg_error "Could not resolve the currently installed ${APP} image; aborting update before pulling."
    exit 1
  fi
  local rollback_tag="rollback-${previous_image_id:7:12}"
  if ! docker tag "${previous_image_id}" "bbernhard/signal-cli-rest-api:${rollback_tag}" 2>/dev/null; then
    msg_error "Failed to create a rollback tag for the current ${APP} image; aborting update before pulling."
    exit 1
  fi
  sed -i -E "s|(image:[[:space:]]*bbernhard/signal-cli-rest-api:)[A-Za-z0-9._-]+|\1${rollback_tag}|" "${backup_compose}"

  # Resolve the newest upstream release: GitHub tag "0.102" is also the
  # Docker Hub tag "0.102" (verified: both pointed at the same image
  # index on 2026-12-15). Fall back to the floating "latest" Docker tag
  # only when the release cannot be resolved.
  local release_tag=""
  release_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/bbernhard/signal-cli-rest-api/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${release_tag}" =~ ^[0-9]+\.[0-9]+$ ]]; then
    release_tag="latest"
  fi

  signal_restore_service() {
    if ! cp "${backup_compose}" /opt/signal-cli-rest-api/docker-compose.yml; then
      msg_error "Failed to restore the previous ${APP} configuration; check ${backup_compose}."
      return 1
    fi
    msg_info "Restarting Service"
    systemctl daemon-reload
    if ! systemctl restart signal-cli-rest-api; then
      msg_error "Failed to restart ${APP} with the previous image."
      return 1
    fi
    if ! signal_wait_healthy; then
      msg_error "${APP} did not become healthy after restart; check: journalctl -u signal-cli-rest-api"
      return 1
    fi
    msg_ok "Restarted Service"
  }

  msg_info "Updating ${APP} Image (bbernhard/signal-cli-rest-api:${release_tag})"
  sed -i -E "s|(image:[[:space:]]*bbernhard/signal-cli-rest-api:)[A-Za-z0-9._-]+|\1${release_tag}|" /opt/signal-cli-rest-api/docker-compose.yml
  cd /opt/signal-cli-rest-api || exit 1
  if ! $STD docker compose pull; then
    msg_error "Pulling the new ${APP} image failed; restoring the previous configuration."
    signal_restore_service
    exit 1
  fi
  msg_ok "Updated ${APP} Image"

  msg_info "Stopping Service"
  systemctl stop signal-cli-rest-api
  msg_ok "Stopped Service"

  msg_info "Starting Service"
  systemctl daemon-reload
  if ! systemctl restart signal-cli-rest-api; then
    msg_error "Failed to start ${APP} with the new image; restoring the previous configuration."
    systemctl stop signal-cli-rest-api 2>/dev/null || true
    signal_restore_service
    exit 1
  fi
  if ! signal_wait_healthy; then
    msg_error "${APP} did not become healthy with the new image; restoring the previous configuration."
    systemctl stop signal-cli-rest-api 2>/dev/null || true
    signal_restore_service
    exit 1
  fi
  msg_ok "Started Service"
  rm -f "${backup_compose}"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Link your Signal number (scan the QR code with Signal on your phone):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080/v1/qrcodelink?device_name=signal-cli-rest-api${CL}"
echo -e "${INFO}${YW} The API has no built-in authentication upstream (AUTH_KEY in /opt/signal-cli-rest-api/signal-cli-rest-api.env is generated 0600 but not enforced by the app) — keep port 8080 on a trusted network.${CL}"
