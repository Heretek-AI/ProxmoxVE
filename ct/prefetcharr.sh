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

header_info "$APP"
variables
# Guarantee the slug matches install/prefetcharr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="prefetcharr"
var_install="${NSAPP}-install"
color
catch_errors

# prefetcharr binds no listening socket (outbound poller only; tap
# port 18045 is reserved in the registry only), so there is no HTTP
# endpoint to probe. The editable config seeded under the stable var
# tree is the process contract instead.
PREFETCHARR_CONFIG_FILE="/opt/prefetcharr/var/prefetcharr/config.toml"

# Bounded process probe: the config file exists, the service is
# active, and the same MainPID stays alive with a prefetcharr
# --config command line across two polls (or the journal shows the
# daemon reading its config). A daemon that exits at startup when
# Sonarr is unreachable or the keys are rejected changes PID or
# state between polls and keeps the loop going until the deadline.
prefetcharr_wait_for_running() {
  local deadline pid seen_pid=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$PREFETCHARR_CONFIG_FILE" ]] && systemctl is-active --quiet prefetcharr 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value prefetcharr 2>/dev/null || true)"
      case "$pid" in
      '' | *[!0-9]*)
        pid=""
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
        seen_pid=""
      fi
    else
      seen_pid=""
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/prefetcharr/current && ! -x /opt/prefetcharr/current/bin/prefetcharr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (prefetcharr-latest / prefetcharr-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. The version is pinned
  # (1.7.1, from homebrew-tap pkg/packages.json) rather than "latest":
  # the published manifest uses the per-package "releases" schema
  # (schema_version/package/latest/releases), which tap-pkg latest
  # resolution (packages//artifacts[]) cannot resolve, so a "latest"
  # update would fail closed. Bump the pin here when the tap publishes
  # a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/prefetcharr-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/prefetcharr/current 2>/dev/null || true)
  if ! tap_pkg_update prefetcharr 1.7.1 "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/prefetcharr/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback prefetcharr || msg_error "Rollback failed"
      ln -sf /opt/prefetcharr/current/bin/prefetcharr /usr/local/bin/prefetcharr 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/prefetcharr/current/bin/prefetcharr /usr/local/bin/prefetcharr
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart prefetcharr; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback prefetcharr; then
      ln -sf /opt/prefetcharr/current/bin/prefetcharr /usr/local/bin/prefetcharr
      systemctl restart prefetcharr || true
    else
      msg_error "Rollback failed; check journalctl -u prefetcharr"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet exit at
  # startup (for example when Sonarr becomes unreachable). prefetcharr
  # binds no socket, so probe the process (service active with the
  # config file present) before reporting success; on failure roll
  # back, restart the previous version, and probe that too. The seeded
  # config under var is never touched by an update or a rollback.
  if prefetcharr_wait_for_running; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the process probe on the updated package; rolling back"
  if tap_pkg_rollback prefetcharr; then
    ln -sf /opt/prefetcharr/current/bin/prefetcharr /usr/local/bin/prefetcharr
    systemctl restart prefetcharr || true
    if prefetcharr_wait_for_running; then
      msg_error "Rolled back to the previous ${APP} version (running again); the update itself failed"
    else
      msg_error "Rollback version also failed the process probe; check journalctl -u prefetcharr"
    fi
  else
    msg_error "Rollback failed; check journalctl -u prefetcharr"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} There is no web interface and no listening port: prefetcharr is an outbound-only poller (tap port 18045 is reserved in the registry only and binds nothing), so do not expect a local endpoint to open.${CL}"
echo -e "${INFO}${YW} Configuration: ${PREFETCHARR_CONFIG_FILE} (mode 0600, seeded once under var and preserved across updates). It holds the media-server type/URL/API key and the Sonarr URL/API key; the service runs prefetcharr --config on that file. Edit keys there only, keep the file owner-only, and restart with: systemctl restart prefetcharr. Check the daemon in: journalctl -u prefetcharr${CL}"
echo -e "${INFO}${YW} Both API keys are operator-supplied at creation time (preset var_prefetcharr_media_server_api_key / var_prefetcharr_sonarr_api_key, or PREFETCHARR_MEDIA_SERVER_API_KEY / PREFETCHARR_SONARR_API_KEY); the installer never prints them and fails closed naming any missing variable. The daemon probes Sonarr at startup and exits when Sonarr is unreachable or the keys are rejected.${CL}"
echo -e "${INFO}${YW} What it does: prefetcharr polls your media server (Jellyfin, Emby, Plex, or Tautulli) for active TV playback and asks Sonarr to monitor and search upcoming episodes or seasons. Sonarr, the media server, and their download clients are external components and are not bundled here.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback prefetcharr && systemctl restart prefetcharr${CL}"
