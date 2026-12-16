#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Schaka/janitorr

APP="Janitorr"
var_tags="${var_tags:-media;arr;cleanup}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/janitorr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="janitorr"
var_install="${NSAPP}-install"
color
catch_errors

# Stable paths outside the versioned tap keg (mirrors the formula
# var/janitorr layout while surviving 'current' swaps). The env file
# pins JANITORR_VAR at this tree and carries optional JVM tuning; the
# editable application.yml holds the client URLs/API keys (mode 0600).
JANITORR_VAR_DIR="/opt/janitorr/var/janitorr"
JANITORR_CONFIG_FILE="${JANITORR_VAR_DIR}/application.yml"
JANITORR_ENV_FILE="/opt/janitorr/janitorr.env"

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1". The
# standalone package bundles no JRE (the launcher resolves java from
# PATH, overridable via JANITORR_JAVA), so the host runtime is part of
# the install contract on both first install and update.
janitorr_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Bounded process probe. Janitorr binds no listening socket (upstream
# Spring Boot app without an embedded servlet container; tap port 18139
# is reserved in the port registry only), so there is no HTTP endpoint to
# curl. Success is: the editable config and service env file exist, the
# systemd service is active, and the same MainPID stays alive with a
# janitorr.jar command line across two polls (or the journal shows the
# Spring startup line). A daemon that exits at startup changes PID or
# state between polls and keeps the loop going until the deadline.
janitorr_wait_for_running() {
  local deadline pid seen_pid=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$JANITORR_CONFIG_FILE" && -s "$JANITORR_ENV_FILE" ]] && systemctl is-active --quiet janitorr 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value janitorr 2>/dev/null || true)"
      case "$pid" in
      '' | *[!0-9]*)
        pid=""
        ;;
      *)
        # All-digit PID passes through; the range check below applies.
        ;;
      esac
      if [[ -n "$pid" ]] && ((pid > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "janitorr.jar" "/proc/${pid}/cmdline"; then
        if [[ "$pid" == "$seen_pid" ]]; then
          return 0
        fi
        seen_pid="$pid"
        if journalctl -u janitorr --no-pager -n 100 2>/dev/null | grep -q "Started JanitorrApplicationKt"; then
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

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (restart or process probe failure).
janitorr_rollback_and_probe() {
  if tap_pkg_rollback janitorr; then
    ln -sf /opt/janitorr/current/bin/janitorr /usr/local/bin/janitorr
    systemctl restart janitorr || true
    if janitorr_wait_for_running; then
      msg_error "Rolled back to the previous ${APP} version (running again); the update itself failed"
    else
      msg_error "Rollback version also failed the process probe; check journalctl -u janitorr"
    fi
  else
    msg_error "Rollback failed; check journalctl -u janitorr"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/janitorr/current && ! -x /opt/janitorr/current/bin/janitorr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$JANITORR_ENV_FILE" ]]; then
    msg_error "Janitorr env file ${JANITORR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$JANITORR_CONFIG_FILE" ]]; then
    msg_error "Janitorr config ${JANITORR_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone package is the fat jar plus launcher; it bundles no
  # JRE and the launcher resolves java from PATH. The jar is built with
  # Java 25 (upstream jvmToolchain(25)), so fail before touching the tap
  # package when the runtime no longer matches.
  local java_major=""
  java_major="$(janitorr_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < 25)); then
    msg_error "${APP} requires Java 25 or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (janitorr-latest / janitorr-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/janitorr-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"2.2.2":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="2.2.2"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/janitorr/current 2>/dev/null || true)
  if ! tap_pkg_update janitorr "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/janitorr/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      janitorr_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/janitorr/current/bin/janitorr /usr/local/bin/janitorr
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart janitorr; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    janitorr_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet exit at
  # startup (for example a Java runtime edge the version check does not
  # catch). Janitorr binds no socket, so probe the process before
  # reporting success; on failure roll back, restart the previous
  # version, and probe that too. The seeded config/env live outside the
  # versioned tap keg and are never touched by an update or rollback.
  if janitorr_wait_for_running; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the process probe on the updated package; rolling back"
  janitorr_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} There is no web interface and no listening port: Janitorr is a background media-cleanup scheduler (the tap port 18139 is reserved in the registry only and binds nothing), so do not expect a local endpoint to open.${CL}"
echo -e "${INFO}${YW} Configuration: ${JANITORR_CONFIG_FILE} (mode 0600, seeded once under the stable state tree and preserved across updates). All clients are disabled and dry-run is true in the seeded sample; enable Sonarr/Radarr/Jellyfin/Emby/Jellyseerr/stats clients, replace the placeholder URLs and API keys, and restart with: systemctl restart janitorr.${CL}"
echo -e "${INFO}${YW} Service environment: ${JANITORR_ENV_FILE} (mode 0600, holds JANITORR_VAR and optional JAVA_TOOL_OPTIONS). No daemon secret is generated; API keys live only in the config file. Keep both files root-only.${CL}"
echo -e "${INFO}${YW} Filesystem access: for Leaving Soon symlinks, seeding validation and disk thresholds Janitorr needs the same media/leaving-soon paths as your *arrs and Jellyfin; edit file-system.* in ${JANITORR_CONFIG_FILE} and mount the same media layout into this container. Java 25 (Temurin) is provisioned by the installer; the tap package bundles no JRE.${CL}"
echo -e "${INFO}${YW} Upstream services (Radarr, Sonarr, Jellyseerr, Jellyfin/Emby, Jellystat/Streamystats/janitorr-stats) are external and not bundled; no database is used. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback janitorr && systemctl restart janitorr${CL}"
