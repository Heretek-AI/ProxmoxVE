#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/m3ue/m3u-editor

APP="M3U Editor"
var_tags="${var_tags:-media;iptv;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker runs nested in an unprivileged LXC (overlay2 needs nesting,
# keyctl for container runtime permissions).
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional overrides for the published editor listener and compose shape:
# empty keeps the tap package defaults 127.0.0.1:18154 and mode proxy.
export var_m3u_editor_host="${var_m3u_editor_host:-}"
export var_m3u_editor_port="${var_m3u_editor_port:-}"
export var_m3u_editor_mode="${var_m3u_editor_mode:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/m3u-editor-install.sh regardless of
# how variables() derives NSAPP/var_install from "M3U Editor".
NSAPP="m3u-editor"
var_install="${NSAPP}-install"
color
catch_errors

M3U_EDITOR_ENV_FILE="/opt/m3u-editor/m3u-editor.env"
M3U_EDITOR_DEFAULT_PORT="18154"
M3U_EDITOR_DEFAULT_HOST="127.0.0.1"

# Read one key from the per-service env file without printing secrets.
m3u_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$M3U_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

# Effective bind host from the env file (operator-editable), falling back
# to the tap default 127.0.0.1 when unset or malformed.
m3u_editor_env_host() {
  local host=""
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    host="$(m3u_editor_env_value M3U_EDITOR_BIND_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$M3U_EDITOR_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# Effective published port from the env file, falling back to 18154.
m3u_editor_env_port() {
  local port=""
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    port="$(m3u_editor_env_value APP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$M3U_EDITOR_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$M3U_EDITOR_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
m3u_editor_probe_host() {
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

# Bounded readiness probe: upstream GET /up answers HTTP 200 once nginx and
# the Laravel app boot (the same healthcheck route used by upstream's
# compose healthcheck and Dockerfile). The packaged service speaks plain
# HTTP with no TLS listener; scheme knob keeps clear-text literals
# out of variable interpolation.
m3u_editor_wait_for_health() {
  local host port probe_host deadline code probe_url probe_scheme
  host="$(m3u_editor_env_host)"
  port="$(m3u_editor_env_port)"
  probe_host="$(m3u_editor_probe_host "$host")"
  probe_scheme="${M3U_EDITOR_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid M3U_EDITOR_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/up"
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (restart or probe failure).
m3u_editor_rollback_and_probe() {
  if tap_pkg_rollback m3u-editor; then
    ln -sfn /opt/m3u-editor/current/bin/m3u-editor /usr/local/bin/m3u-editor
    systemctl restart m3u-editor || true
    if m3u_editor_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /up probe; check journalctl -u m3u-editor"
    fi
  else
    msg_error "Rollback failed; check journalctl -u m3u-editor"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/m3u-editor/current && ! -x /opt/m3u-editor/current/bin/m3u-editor ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$M3U_EDITOR_ENV_FILE" ]]; then
    msg_error "M3U Editor env file ${M3U_EDITOR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    msg_error "${APP} requires Docker Engine with the Compose v2 plugin (docker compose); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (m3u-editor-latest / m3u-editor-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE. The version is pinned
  # deliberately (0.14.9, the formula and packages.json pin) rather than
  # "latest": the published manifest uses the per-package releases schema
  # (schema_version/package/latest/releases), which tap-pkg latest
  # resolution (packages/artifacts[]) cannot resolve, so a "latest" update
  # would fail closed. Bump this pin with the tap package version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/m3u-editor-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  local version="0.14.9"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink /opt/m3u-editor/current 2>/dev/null || true)
  if ! tap_pkg_update m3u-editor "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/m3u-editor/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      m3u_editor_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sfn /opt/m3u-editor/current/bin/m3u-editor /usr/local/bin/m3u-editor
  msg_ok "Updated ${APP} package"

  msg_info "Pulling pinned container images for the updated package"
  if ! /usr/local/bin/m3u-editor pull; then
    msg_error "Pinned image pull failed on the updated package; rolling the tap package back before any restart"
    if tap_pkg_rollback m3u-editor; then
      ln -sfn /opt/m3u-editor/current/bin/m3u-editor /usr/local/bin/m3u-editor
      msg_error "Rolled back to the previous package; the running stack was not restarted"
    else
      msg_error "Rollback failed; check journalctl -u m3u-editor"
    fi
    exit 1
  fi
  msg_ok "Pulled pinned container images"

  msg_info "Restarting Service"
  if ! systemctl restart m3u-editor; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    m3u_editor_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (bad image pull state, failed DB migration inside the new editor image,
  # or a port conflict). Probe the upstream /up route before reporting
  # success; on failure roll back, restart the previous version, and probe
  # that too. The env file and persistent data/storage trees + named volumes
  # are preserved across updates and rollbacks.
  if m3u_editor_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /up probe on the updated package; rolling back"
  m3u_editor_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s M3U Editor (%s, mode: %s):%s\n%s%s Plain HTTP on the container address (the packaged service has no TLS listener):%s\n%s%s%s%s:18154%s\n%s%s First login: upstream defaults to admin / admin. Change the password immediately after first login before exposing the service beyond loopback.%s\n%s%s Runtime env file (mode 0600, generated secrets never printed; edit and restart with systemctl restart m3u-editor): /opt/m3u-editor/m3u-editor.env%s\n%s%s Docker is required inside this container (installed by the script) for the pinned images sparkison/m3u-editor:0.14.9, sparkison/m3u-proxy:0.5.3 and redis:alpine3.22; embedded PostgreSQL 17 and data/storage trees live under /opt/m3u-editor/var/m3u-editor plus Docker named volumes.%s\n%s%s For LAN or public use, front loopback 127.0.0.1:18154 with your own TLS reverse proxy and set APP_URL in the env file to your public HTTPS origin (upstream publishes 0.0.0.0:36400 for LAN players). Do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates use /usr/bin/update with tap_pkg_update, PINNED to 0.14.9 (the per-package m3u-editor-latest release ships a releases-shaped manifest, so latest resolves nothing and fails closed); bump the pin with homebrew-tap pkg/packages.json. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback m3u-editor && ln -sfn /opt/m3u-editor/current/bin/m3u-editor /usr/local/bin/m3u-editor && systemctl restart m3u-editor%s\n%s%s License: upstream LICENSE/README declare CC BY-NC-SA 4.0 while Dockerfile/composer.json say MIT; review upstream non-commercial terms before use.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${APP}" "${var_m3u_editor_mode:-proxy}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "$_cs_footer"
