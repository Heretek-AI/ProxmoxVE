#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bigbluebutton/docker

APP="BigBlueButton"
var_tags="${var_tags:-education;video;conferencing}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_bigbluebutton_domain and var_bigbluebutton_external_ipv4 before
# creating the container for a public classroom; empty seeds localhost and
# 127.0.0.1. Optional host/port overrides keep the loopback default
# 127.0.0.1:18112 when empty.
export var_bigbluebutton_domain="${var_bigbluebutton_domain:-}"
export var_bigbluebutton_external_ipv4="${var_bigbluebutton_external_ipv4:-}"
export var_bigbluebutton_host="${var_bigbluebutton_host:-}"
export var_bigbluebutton_port="${var_bigbluebutton_port:-}"
export var_bigbluebutton_version="${var_bigbluebutton_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/bigbluebutton-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="bigbluebutton"
var_install="${NSAPP}-install"
color
catch_errors

# Stable paths. The env file holds generated secrets and is symlinked as the
# runtime .env so compose interpolates it.
BIGBLUEBUTTON_DIR="/opt/bigbluebutton"
BIGBLUEBUTTON_UPSTREAM_DIR="/opt/bigbluebutton/upstream"
BIGBLUEBUTTON_VAR_DIR="/opt/bigbluebutton/var/bigbluebutton"
BIGBLUEBUTTON_ENV_FILE="/opt/bigbluebutton/bigbluebutton.env"
BIGBLUEBUTTON_COMPOSE_FILE="/opt/bigbluebutton/var/bigbluebutton/docker-compose.yml"
BIGBLUEBUTTON_VERSION_FILE="/opt/bigbluebutton/.version"
BIGBLUEBUTTON_BRANCH="bbb-4.0.3"

bigbluebutton_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BIGBLUEBUTTON_ENV_FILE" 2>/dev/null | tail -n 1
}

bigbluebutton_config_host() {
  local host=""
  if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    host="$(bigbluebutton_env_value BIGBLUEBUTTON_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

bigbluebutton_config_port() {
  local port=""
  if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    port="$(bigbluebutton_env_value BIGBLUEBUTTON_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18112"
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18112"
  fi
  printf '%s\n' "$port"
}

bigbluebutton_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

bigbluebutton_wait_for_health() {
  local probe_host port probe_scheme deadline probe_url code
  probe_host="$(bigbluebutton_probe_host "$(bigbluebutton_config_host)")"
  port="$(bigbluebutton_config_port)"
  probe_scheme="${BIGBLUEBUTTON_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid BIGBLUEBUTTON_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/bigbluebutton/api"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
    case "$code" in
    200 | 204 | 301 | 302 | 307 | 308)
      return 0
      ;;
    *) ;;
    esac
    sleep 5
  done
  return 1
}

bigbluebutton_rollback_and_probe() {
  local backup_dir="$1" rc=0
  if [[ -d "${backup_dir}/upstream" ]]; then
    if ! rm -rf "$BIGBLUEBUTTON_UPSTREAM_DIR"; then
      msg_error "Failed to remove current ${APP} assets before restore; backup retained at ${backup_dir}"
      return 1
    fi
    cp -a "${backup_dir}/upstream" "$BIGBLUEBUTTON_UPSTREAM_DIR" || rc=1
  fi
  if [[ -f "${backup_dir}/version" ]]; then
    cp -a "${backup_dir}/version" "$BIGBLUEBUTTON_VERSION_FILE" || rc=1
  fi
  if ((rc != 0)); then
    msg_error "Failed to restore ${APP} assets from backup; backup retained at ${backup_dir}"
    return 1
  fi
  /usr/local/bin/bigbluebutton render >/dev/null 2>&1 || true
  systemctl restart bigbluebutton || true
  if bigbluebutton_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    return 0
  fi
  msg_error "Rollback version also failed the /bigbluebutton/api probe; check journalctl -u bigbluebutton"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d "$BIGBLUEBUTTON_UPSTREAM_DIR" || ! -x /usr/local/bin/bigbluebutton ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    msg_error "BigBlueButton env file ${BIGBLUEBUTTON_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "Docker Engine with the Compose v2 plugin is required; reinstall Docker or ${APP}."
    exit 1
  fi

  local current_ref target_ref stage_dir backup_dir
  current_ref="$(cat "$BIGBLUEBUTTON_VERSION_FILE" 2>/dev/null || true)"
  msg_info "Checking for ${APP} updates on bigbluebutton/docker (${BIGBLUEBUTTON_BRANCH})"
  target_ref="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/bigbluebutton/docker/commits/${BIGBLUEBUTTON_BRANCH}" | jq -r '.sha // empty' || true)"
  if [[ -z "$target_ref" ]]; then
    msg_error "Failed to query latest commit for bigbluebutton/docker (${BIGBLUEBUTTON_BRANCH}); running installation untouched"
    exit 1
  fi
  if [[ "$current_ref" == "$target_ref" ]]; then
    msg_ok "${APP} is already up-to-date (${current_ref:0:12})"
    exit 0
  fi

  stage_dir="$(mktemp -d /opt/bigbluebutton/.stage.XXXXXX)"
  backup_dir="$(mktemp -d /opt/bigbluebutton/.backup.XXXXXX)"
  msg_info "Downloading bigbluebutton/docker (${target_ref:0:12})"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 120 \
    -o "${stage_dir}/bbb.tar.gz" "https://github.com/bigbluebutton/docker/archive/${target_ref}.tar.gz"; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Download of bigbluebutton/docker (${target_ref:0:12}) failed; running installation untouched"
    exit 1
  fi
  mkdir -p "${stage_dir}/upstream"
  if ! tar -xzf "${stage_dir}/bbb.tar.gz" --strip-components=1 -C "${stage_dir}/upstream"; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Failed to unpack bigbluebutton/docker archive; running installation untouched"
    exit 1
  fi
  if [[ ! -f "${stage_dir}/upstream/docker-compose.tmpl.yml" || ! -f "${stage_dir}/upstream/sample.env" ]]; then
    rm -rf "$stage_dir" "$backup_dir"
    msg_error "Downloaded bigbluebutton/docker archive is missing docker-compose.tmpl.yml or sample.env"
    exit 1
  fi

  msg_info "Creating Backup"
  [[ -d "$BIGBLUEBUTTON_UPSTREAM_DIR" ]] && cp -a "$BIGBLUEBUTTON_UPSTREAM_DIR" "${backup_dir}/upstream"
  [[ -f "$BIGBLUEBUTTON_VERSION_FILE" ]] && cp -a "$BIGBLUEBUTTON_VERSION_FILE" "${backup_dir}/version"
  msg_ok "Backup Created"

  rm -rf "$BIGBLUEBUTTON_UPSTREAM_DIR"
  mv "${stage_dir}/upstream" "$BIGBLUEBUTTON_UPSTREAM_DIR"
  rm -rf "$stage_dir"

  if ! /usr/local/bin/bigbluebutton render >/dev/null; then
    msg_error "Failed to render Compose stack from updated assets; rolling back"
    if ! bigbluebutton_rollback_and_probe "$backup_dir"; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi
  msg_ok "Updated ${APP} Compose assets"

  msg_info "Restarting Service"
  if ! systemctl restart bigbluebutton; then
    msg_error "Failed to restart ${APP}; rolling back"
    if ! bigbluebutton_rollback_and_probe "$backup_dir"; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if bigbluebutton_wait_for_health; then
    printf '%s\n' "$target_ref" >"$BIGBLUEBUTTON_VERSION_FILE"
    rm -rf "$backup_dir"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /bigbluebutton/api probe after update; rolling back"
  if ! bigbluebutton_rollback_and_probe "$backup_dir"; then
    msg_error "Backup retained at ${backup_dir} for recovery"
    exit 1
  fi
  rm -rf "$backup_dir"
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args, reset
# hoisted into CL_RESET) and printed with a single echo, so no empty string
# literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s BigBlueButton dashboard/API (plain HTTP on the container address; the Compose nginx mapping has no TLS listener configured):%s\n%s%s%s%s:18112%s\n%s%s Service env file (mode 0600): /opt/bigbluebutton/bigbluebutton.env; generated secrets live only there and are never printed.%s\n%s%s Docker Engine (Compose v2) runs the bigbluebutton/docker stack with bundled PostgreSQL, Redis, Greenlight and collabora containers in this container; runtime data lives under /opt/bigbluebutton/var/bigbluebutton and survives updates.%s\n%s%s The fresh seed binds loopback 127.0.0.1:18112 (BIGBLUEBUTTON_HOST/BIGBLUEBUTTON_PORT in the env file). For public classrooms set DOMAIN and EXTERNAL_IPv4, enable ENABLE_HTTPS_PROXY=true and ENABLE_COTURN=true, open 80/443 and the media UDP ports, and front with TLS; upstream does not support NAT and needs a public IPv4.%s\n%s%s No Greenlight admin account is seeded; create one with: docker compose -f /opt/bigbluebutton/var/bigbluebutton/docker-compose.yml exec greenlight bundle exec rake admin:create%s\n%s%s Updates via /usr/bin/update pull bigbluebutton/docker (bbb-4.0.3) natively, render docker-compose.yml, restart the service, and gate on the /bigbluebutton/api probe with backup-and-restore rollback on failure.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
