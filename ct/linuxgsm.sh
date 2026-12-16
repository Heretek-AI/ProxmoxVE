#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/GameServerManagers/LinuxGSM

APP="LinuxGSM"
var_tags="${var_tags:-gameserver;gaming;cli}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/linuxgsm-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="linuxgsm"
var_install="${NSAPP}-install"
color
catch_errors

# LinuxGSM is a command-line manager for dedicated game servers, not a
# daemon: this installer creates no systemd unit and binds no listening
# socket. Tap port 18124 is reserved only in the homebrew-tap registry;
# each game server chooses its own game/query/RCON ports in its
# per-instance config under the stable state directory below.
LINUXGSM_STATE_DIR="/opt/linuxgsm/var/linuxgsm"
LINUXGSM_PROBE_TIMEOUT=15

# Bounded local launcher probe (no network, no listening socket): the
# wrapper must print the pinned version and list the bundled serverlist.
linuxgsm_probe() {
  local launcher="$1" output
  [[ -x "$launcher" ]] || return 1
  output="$(timeout "$LINUXGSM_PROBE_TIMEOUT" "$launcher" --version 2>/dev/null || true)"
  case "$output" in
  linuxgsm\ *"upstream GameServerManagers/LinuxGSM"*) ;;
  *)
    return 1
    ;;
  esac
  timeout "$LINUXGSM_PROBE_TIMEOUT" "$launcher" list 2>/dev/null | grep -q 'cs2server' || return 1
  return 0
}

# Roll the tap package back and probe the restored version. Used when an
# update fails after the current swap (probe failure) or during rollback.
linuxgsm_rollback_and_probe() {
  if tap_pkg_rollback linuxgsm; then
    if linuxgsm_probe /usr/local/bin/linuxgsm; then
      msg_error "Rolled back to the previous ${APP} version (probe passed); the update itself failed"
    else
      msg_error "Rollback version also failed the local launcher probe; reinstall ${APP}"
    fi
  else
    msg_error "Rollback failed; reinstall ${APP}"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/linuxgsm/current && ! -x /opt/linuxgsm/current/bin/linuxgsm ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x /usr/local/bin/linuxgsm ]]; then
    msg_error "${APP} launcher /usr/local/bin/linuxgsm not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (linuxgsm-latest / linuxgsm-<version>, never the repository-
  # wide latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE. Until the linuxgsm standalone artifact is
  # published this fails closed and leaves the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/linuxgsm-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"26.6.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="26.6.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/linuxgsm/current 2>/dev/null || true)
  if ! tap_pkg_update linuxgsm "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/linuxgsm/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      linuxgsm_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  # A swapped-in package can pass checksum verification yet fail to run
  # (missing source tree, broken wrapper, missing host curl/bash). Probe
  # the offline wrapper commands before reporting success; on failure
  # roll back and probe the previous version. Instance state lives
  # outside the versioned keg under /opt/linuxgsm/var/linuxgsm, so
  # rollback never touches it.
  if linuxgsm_probe /usr/local/bin/linuxgsm; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the local launcher probe on the updated package; rolling back"
  linuxgsm_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} installed as a command-line tool (no systemd service, no listening socket).${CL}"
echo -e "${INFO}${YW} Tap port 18124 is reserved only in scripts/port_registry.json; nothing listens on it. Each game server chooses its own game/query/RCON ports in its per-instance config.${CL}"
echo -e "${INFO}${YW} Run LinuxGSM as the dedicated linuxgsm user (LinuxGSM refuses root except install/auto-install):${CL}"
echo -e "${TAB}${BGN}su -s /bin/bash linuxgsm${CL}"
echo -e "${INFO}${YW} Then manage servers from that shell:${CL}"
echo -e "${TAB}${BGN}linuxgsm list${CL}"
echo -e "${TAB}${BGN}linuxgsm create <servername>${CL}"
echo -e "${TAB}${BGN}linuxgsm <servername> install${CL}"
echo -e "${TAB}${BGN}linuxgsm <servername> start${CL}"
echo -e "${INFO}${YW} Game installs/updates use upstream SteamCMD/HTTP downloads and apt dependencies on request (network required). Game files, licenses, and per-game ports are operator-managed.${CL}"
echo -e "${INFO}${YW} Instance state and per-instance configs live under ${LINUXGSM_STATE_DIR} (owned by linuxgsm, mode 0700, outside the versioned tap keg). Per-instance secret templates are seeded mode 0600 by the wrapper on create and hold placeholders only; no credentials are generated or printed by the installer.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update pin the exact tap version 26.6.0 (the per-package linuxgsm-latest release ships a releases-shaped manifest, so latest fails closed), run a bounded local launcher probe, and roll back to the previous version on failure.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback linuxgsm${CL}"
