#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/metabrainz/musicbrainz-server

APP="MusicBrainz Server"
var_tags="${var_tags:-music;metadata;api;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-50}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl;
# same requirement as the other Docker Compose installers in this repo.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18125 (plain HTTP). Set var_musicbrainz_server_public_host to
# the public hostname (for example musicbrainz.example.com) when canonical
# URLs must use it behind a TLS reverse proxy.
export var_musicbrainz_server_host="${var_musicbrainz_server_host:-}"
export var_musicbrainz_server_port="${var_musicbrainz_server_port:-}"
export var_musicbrainz_server_public_host="${var_musicbrainz_server_public_host:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/musicbrainz-server-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("MusicBrainz Server"
# would strip the space to musicbrainzserver and miss the hyphenated slug).
NSAPP="musicbrainz-server"
var_install="${NSAPP}-install"
color
catch_errors

# Stable mode-0600 env file outside the versioned tap keg. It holds the
# generated PostgreSQL password read by the Docker Compose --env-file.
MUSICBRAINZ_SERVER_ENV_FILE="/opt/musicbrainz-server/musicbrainz-server.env"

# Bind/port from the env file (operator-editable after install), falling
# back to the tap formula loopback bind 127.0.0.1:18125 when unset or
# malformed.
musicbrainz_server_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MUSICBRAINZ_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

musicbrainz_server_config_host() {
  local host=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    host="$(musicbrainz_server_env_value MUSICBRAINZ_BIND_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

musicbrainz_server_config_port() {
  local port=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    port="$(musicbrainz_server_env_value MUSICBRAINZ_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18125"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18125"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
musicbrainz_server_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the MusicBrainz root page. Upstream serves the
# site at http://<host>:<port> (container port 5000 mapped to the tap
# host port); the rendered HTML title includes "MusicBrainz" once the
# sample database and server are up. The probe checks both HTTP 200 and
# the MusicBrainz body token.
musicbrainz_server_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 10 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *MusicBrainz* ]]
}

musicbrainz_server_wait_for_health() {
  local bind port host deadline probe_url
  bind="$(musicbrainz_server_config_host)"
  port="$(musicbrainz_server_config_port)"
  host="$(musicbrainz_server_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to plain
    # HTTP); never build an http:// literal with a variable remote host.
    probe_url="${host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    if musicbrainz_server_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (bootstrap, restart, or probe failure).
musicbrainz_server_rollback_and_probe() {
  if tap_pkg_rollback musicbrainz-server; then
    ln -sf /opt/musicbrainz-server/current/bin/musicbrainz-server /usr/local/bin/musicbrainz-server
    systemctl restart musicbrainz-server || true
    if musicbrainz_server_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the root page probe; check journalctl -u musicbrainz-server"
    fi
  else
    msg_error "Rollback failed; check journalctl -u musicbrainz-server"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/musicbrainz-server/current && ! -x /opt/musicbrainz-server/current/bin/musicbrainz-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    msg_error "MusicBrainz Server env file ${MUSICBRAINZ_SERVER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "${APP} requires Docker Engine with the Compose v2 plugin on PATH; reinstall Docker and retry."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (musicbrainz-server-latest / musicbrainz-server-<version>,
  # never the repository-wide latest), so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/musicbrainz-server-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"2026-12-03.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="2026-12-03.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/musicbrainz-server/current 2>/dev/null || true)
  if ! tap_pkg_update musicbrainz-server "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/musicbrainz-server/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      musicbrainz_server_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/musicbrainz-server/current/bin/musicbrainz-server /usr/local/bin/musicbrainz-server
  msg_ok "Updated ${APP} package"

  msg_info "Rebuilding pinned MusicBrainz Server stack images"
  # New package versions can ship updated compose files/build contexts for
  # their pinned upstream image tags. Rebuild before restarting the
  # service so the running containers match the activated package; the
  # mode-0600 env file and Docker named volumes are untouched.
  if ! MUSICBRAINZ_SERVER_VAR=/opt/musicbrainz-server/var MUSICBRAINZ_SERVER_ENV_FILE="$MUSICBRAINZ_SERVER_ENV_FILE" /usr/local/bin/musicbrainz-server bootstrap; then
    msg_error "Failed to build the updated MusicBrainz Server stack images; rolling back"
    musicbrainz_server_rollback_and_probe
    exit 1
  fi
  msg_ok "Rebuilt pinned stack images"

  msg_info "Restarting Service"
  if ! systemctl restart musicbrainz-server; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    musicbrainz_server_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a broken compose file or unstartable container).
  # Probe the root page before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if musicbrainz_server_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the root page probe on the updated package; rolling back"
  musicbrainz_server_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is printed line by line; the dashboard address is scheme-less
# after the preceding plain-HTTP notice, so no clear-text scheme literal is
# attached to a variable remote host (Sonar shell:S5332).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf '%s%s%s setup has been successfully initialized!%s\n' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
printf '%s%s MusicBrainz Server dashboard (plain HTTP on the container address; Docker publishes loopback 127.0.0.1:18125 by default and there is no TLS listener):%s\n' "${INFO}" "${YW}" "${CL_RESET}"
printf '%s%s%s%s:18125%s\n' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
printf '%s%s Service secrets and settings: /opt/musicbrainz-server/musicbrainz-server.env (mode 0600); operator copy: /root/musicbrainz-server-credentials.txt (mode 0600, root only, never printed here).%s\n' "${INFO}" "${YW}" "${CL_RESET}"
printf '%s%s Docker Engine with Compose v2 is required on this host; the standalone package is published by homebrew-tap workflow_dispatch Build Standalone Packages package=musicbrainz-server.%s\n' "${INFO}" "${YW}" "${CL_RESET}"
printf '%s%s Standalone sample mode is seeded at install (PostgreSQL 18, Valkey 9, mb-solr 4.1.0 and the indexer run as pinned upstream containers); full mirror dumps, replication tokens and search reindexing are operator-managed upstream.%s\n' "${INFO}" "${YW}" "${CL_RESET}"
printf '%s%s Front the loopback port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet. Set MUSICBRAINZ_PUBLIC_HOST in the env file to the public hostname for canonical URLs.%s\n' "${INFO}" "${YW}" "${CL_RESET}"
printf '%s%s Updates pin exact version 2026-12-03.0 via tap_pkg_update from musicbrainz-server-latest (the releases-shaped manifest fails closed on latest); schema/data upgrades follow upstream. Licence: GPL-2.0-or-later; MetaBrainz data terms apply.%s\n' "${INFO}" "${YW}" "${CL_RESET}"
printf '%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback musicbrainz-server && systemctl restart musicbrainz-server%s\n' "${INFO}" "${YW}" "${CL_RESET}"
