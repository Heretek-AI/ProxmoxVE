#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/p-hueber/prefetcharr

APP="prefetcharr"
var_tags="${var_tags:-media;sonarr;jellyfin;polling}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Preset these before creating the container: the media-server type
# (Jellyfin, Emby, Plex, or Tautulli), its URL, both API keys, and the
# Sonarr URL. The API keys are operator-supplied secrets; the
# installer writes them only into the mode-0600 config file and never
# prints them. Empty keys fail the install closed, naming the missing
# variables, unless an existing config file is being preserved.
export var_prefetcharr_media_server_type="${var_prefetcharr_media_server_type:-}"
export var_prefetcharr_media_server_url="${var_prefetcharr_media_server_url:-}"
export var_prefetcharr_media_server_api_key="${var_prefetcharr_media_server_api_key:-}"
export var_prefetcharr_sonarr_url="${var_prefetcharr_sonarr_url:-}"
export var_prefetcharr_sonarr_api_key="${var_prefetcharr_sonarr_api_key:-}"
# Optional pinned upstream release for the native build/update (empty
# keeps the installer's pinned default; "latest" resolves the newest
# official GitHub release tag).
export var_prefetcharr_version="${var_prefetcharr_version:-}"

PREFETCHARR_VERSION="${PREFETCHARR_VERSION:-1.7.1}"
header_info "$APP"
variables
# Guarantee the slug matches install/prefetcharr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="prefetcharr"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
PREFETCHARR_EMPTY=""
# prefetcharr binds no listening socket (outbound poller only; port
# 18045 is reserved in the registry only), so there is no HTTP
# endpoint to probe. The editable config seeded under the stable var
# tree is the process contract instead.
PREFETCHARR_CONFIG_FILE="/opt/prefetcharr/var/prefetcharr/config.toml"
PREFETCHARR_BIN="/usr/local/bin/prefetcharr"
PREFETCHARR_UPDATER="/usr/local/bin/prefetcharr-update"

# Bounded process probe: the config file exists, the service is
# active, and the same MainPID stays alive with a prefetcharr
# --config command line across two polls (or the journal shows the
# daemon reading its config). A daemon that exits at startup when
# Sonarr is unreachable or the keys are rejected changes PID or
# state between polls and keeps the loop going until the deadline.
prefetcharr_wait_for_running() {
  local deadline pid seen_pid
  seen_pid="$PREFETCHARR_EMPTY"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$PREFETCHARR_CONFIG_FILE" ]] && systemctl is-active --quiet prefetcharr 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value prefetcharr 2>/dev/null || true)"
      case "$pid" in
      "$PREFETCHARR_EMPTY" | *[!0-9]*)
        pid="$PREFETCHARR_EMPTY"
        ;;
      *)
        # All-digit PID passes through; the range check below applies.
        ;;
      esac
      if [[ -n "$pid" ]] && ((pid > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "prefetcharr" "/proc/${pid}/cmdline" &&
        grep -aq "config.toml" "/proc/${pid}/cmdline"; then
        if [[ "$pid" == "$seen_pid" ]]; then
          return 0
        fi
        seen_pid="$pid"
        if journalctl -u prefetcharr --no-pager -n 100 2>/dev/null | grep -q "reading config from"; then
          return 0
        fi
      else
        seen_pid="$PREFETCHARR_EMPTY"
      fi
    else
      seen_pid="$PREFETCHARR_EMPTY"
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "$PREFETCHARR_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$PREFETCHARR_CONFIG_FILE" ]]; then
    msg_error "prefetcharr config ${PREFETCHARR_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "$PREFETCHARR_UPDATER" ]]; then
    msg_error "prefetcharr updater ${PREFETCHARR_UPDATER} not found; reinstall ${APP}."
    exit 1
  fi

  local requested="${var_prefetcharr_version:-latest}"
  if [[ -z "${requested}" ]]; then
    requested="latest"
  fi

  local version="${PREFETCHARR_VERSION:-1.7.1}"
  case "$requested" in
  latest)
    version="latest"
    ;;
  *)
    version="${requested#v}"
    ;;
  esac

  # The updater rebuilds the requested official upstream release
  # off to the side (tagged source tarball over HTTPS, crates.io
  # fallback), proves the staged binary runs and the process probe
  # passes after the swap, and on restart/probe failure restores
  # the previous binary and re-probes it. The operator config is
  # never touched.
  msg_info "Updating ${APP} from the official upstream release"
  if ! $STD "$PREFETCHARR_UPDATER" "$version" </dev/null; then
    msg_error "${APP} update to ${version} failed; the previous version was left running (see above) or restored by the updater rollback. Check journalctl -u prefetcharr"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart prefetcharr; then
    msg_error "Failed to restart ${APP} after the update; check journalctl -u prefetcharr"
    exit 1
  fi
  msg_ok "Restarted Service"

  if prefetcharr_wait_for_running; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the process probe after the update; check journalctl -u prefetcharr"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} There is no web interface and no listening port: prefetcharr is an outbound-only poller (port 18045 is reserved in the registry only and binds nothing), so do not expect a local endpoint to open.${CL}"
echo -e "${INFO}${YW} Configuration: ${PREFETCHARR_CONFIG_FILE} (mode 0600, seeded once under var and preserved across updates). It holds the media-server type/URL/API key and the Sonarr URL/API key; the service runs prefetcharr --config on that file. Edit keys there only, keep the file owner-only, and restart with: systemctl restart prefetcharr. Check the daemon in: journalctl -u prefetcharr${CL}"
echo -e "${INFO}${YW} Both API keys are operator-supplied at creation time (preset var_prefetcharr_media_server_api_key / var_prefetcharr_sonarr_api_key, or PREFETCHARR_MEDIA_SERVER_API_KEY / PREFETCHARR_SONARR_API_KEY); the installer never prints them and fails closed naming any missing variable. The daemon probes Sonarr at startup and exits when Sonarr is unreachable or the keys are rejected.${CL}"
echo -e "${INFO}${YW} What it does: prefetcharr polls your media server (Jellyfin, Emby, Plex, or Tautulli) for active TV playback and asks Sonarr to monitor and search upcoming episodes or seasons. Sonarr, the media server, and their download clients are external components and are not bundled here.${CL}"
echo -e "${INFO}${YW} Updates rebuild the requested upstream release natively off to the side and roll back to the previous binary if the run probe, restart, or process probe fails (manual rollback: install the previous binary back to ${PREFETCHARR_BIN} and run systemctl restart prefetcharr).${CL}"
