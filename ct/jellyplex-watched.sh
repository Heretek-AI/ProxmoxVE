#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/luigi311/JellyPlex-Watched

APP="JellyPlex-Watched"
var_tags="${var_tags:-media;plex;jellyfin;emby;sync}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/jellyplex-watched-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="jellyplex-watched"
var_install="${NSAPP}-install"
color
catch_errors

# JellyPlex-Watched binds no listening socket (outbound-only periodic sync
# client toward the configured Plex/Jellyfin/Emby hosts; tap port 18129 is
# reserved in the registry only), so there is no HTTP endpoint to probe and
# no host/port override. The editable YAML config under the stable var tree
# is the runtime contract instead; it holds operator-supplied media-server
# credentials and must stay owner-only.
JELLYPLEX_WATCHED_CONFIG_FILE="/opt/jellyplex-watched/var/jellyplex-watched/config.yaml"

# Bounded process probe: the seeded config exists, the service is active,
# and the MainPID stays alive with the staged app/main.py command line across
# two polls (or the journal shows the daemon's Dryrun pass started). A
# launcher that exits because Python or the config is broken changes PID or
# state between polls and keeps the loop going until the deadline.
jellyplex_watched_wait_for_running() {
  local deadline pid seen_pid=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]] && systemctl is-active --quiet jellyplex-watched 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value jellyplex-watched 2>/dev/null || true)"
      case "$pid" in
      '' | *[!0-9]*)
        pid=""
        ;;
      *)
        # All-digit PID passes through; the range check below applies.
        ;;
      esac
      if [[ -n "$pid" ]] && ((pid > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "libexec/app/main.py" "/proc/${pid}/cmdline"; then
        if [[ "$pid" == "$seen_pid" ]]; then
          return 0
        fi
        seen_pid="$pid"
        if journalctl -u jellyplex-watched --no-pager -n 100 2>/dev/null | grep -q "Dryrun:"; then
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

  if [[ ! -L /opt/jellyplex-watched/current && ! -x /opt/jellyplex-watched/current/bin/jellyplex-watched ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (jellyplex-watched-latest / jellyplex-watched-<version>, never
  # the repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE. The version is pinned (9.1.0, from
  # homebrew-tap pkg/packages.json) rather than "latest": the published
  # manifest uses the per-package "releases" schema
  # (schema_version/package/latest/releases), which tap-pkg latest
  # resolution (packages//artifacts[]) cannot resolve, so a "latest" update
  # would fail closed. Bump the pin here when the tap publishes a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/jellyplex-watched-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  local version="9.1.0"
  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional rollback
  # would silently downgrade to .previous on a transient fetch or checksum
  # failure.
  local current_before=""
  current_before=$(readlink /opt/jellyplex-watched/current 2>/dev/null || true)
  if ! tap_pkg_update jellyplex-watched "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/jellyplex-watched/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      if tap_pkg_rollback jellyplex-watched; then
        ln -sf /opt/jellyplex-watched/current/bin/jellyplex-watched /usr/local/bin/jellyplex-watched 2>/dev/null || true
        systemctl restart jellyplex-watched || true
      else
        msg_error "Rollback failed; check journalctl -u jellyplex-watched"
      fi
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/jellyplex-watched/current/bin/jellyplex-watched /usr/local/bin/jellyplex-watched
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart jellyplex-watched; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback jellyplex-watched; then
      ln -sf /opt/jellyplex-watched/current/bin/jellyplex-watched /usr/local/bin/jellyplex-watched
      systemctl restart jellyplex-watched || true
    else
      msg_error "Rollback failed; check journalctl -u jellyplex-watched"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet exit at startup
  # (for example a relocated launcher looking for a missing python3.13). The
  # daemon binds no socket, so probe the process (service active with the
  # config file present plus the stable staged app/main.py command line)
  # before reporting success; on failure roll back and restart the previous
  # version. The seeded config under var is never touched by an update or a
  # rollback.
  if jellyplex_watched_wait_for_running; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the process probe on the updated package; rolling back"
  if tap_pkg_rollback jellyplex-watched; then
    ln -sf /opt/jellyplex-watched/current/bin/jellyplex-watched /usr/local/bin/jellyplex-watched
    systemctl restart jellyplex-watched || true
    if jellyplex_watched_wait_for_running; then
      msg_error "Rolled back to the previous ${APP} version (running again); the update itself failed"
    else
      msg_error "Rollback version also failed the process probe; check journalctl -u jellyplex-watched"
    fi
  else
    msg_error "Rollback failed; check journalctl -u jellyplex-watched"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} There is no web interface and no listening port: JellyPlex-Watched is an outbound-only periodic sync client (tap port 18129 is reserved in the registry only and binds nothing), so do not expect a local endpoint to open.${CL}"
echo -e "${INFO}${YW} Configuration: ${JELLYPLEX_WATCHED_CONFIG_FILE} (mode 0600, seeded once from the packaged sample under the stable var tree and preserved across updates). Replace the placeholder media-server URLs and Plex/Jellyfin/Emby tokens or API keys, review the sync directions and mappings, then set dryrun: false to apply changes (upstream defaults to a safe dry run). Edit only that file, keep it owner-only, and restart with: systemctl restart jellyplex-watched. Check the daemon in: journalctl -u jellyplex-watched${CL}"
echo -e "${INFO}${YW} Plex, Jellyfin, Emby and their metadata are external and not bundled. Credentials are operator-supplied: the installer never seeds, prints, or regenerates them. Get a Plex token interactively with: jellyplex-watched login plex${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback jellyplex-watched && systemctl restart jellyplex-watched${CL}"
