#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dirkhh/adsb-feeder-image

APP="ADS-B Feeder Image"
var_tags="${var_tags:-adsb;radio;feeder;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18103 (plain HTTP). Set var_adsb_feeder_image_host to a LAN
# address or 0.0.0.0 only behind a TLS reverse proxy.
export var_adsb_feeder_image_host="${var_adsb_feeder_image_host:-}"
export var_adsb_feeder_image_port="${var_adsb_feeder_image_port:-}"
export var_adsb_feeder_image_version="${var_adsb_feeder_image_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/adsb-feeder-image-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("ADS-B Feeder Image"
# would strip spaces only to miscase/miss the hyphenated slug).
NSAPP="adsb-feeder-image"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (mode 0600).
ADSB_FEEDER_IMAGE_ENV_FILE="/opt/adsb-feeder-image/adsb-feeder-image.env"

adsb_feeder_image_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ADSB_FEEDER_IMAGE_ENV_FILE" 2>/dev/null | tail -n 1
}

adsb_feeder_image_env_host() {
  local host=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    host="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

adsb_feeder_image_env_port() {
  local port=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    port="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18103" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18103"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
adsb_feeder_image_probe_host() {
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

# One bounded probe of the upstream liveness route. In upstream v3.0.16
# (adsb-setup/app.py route "running") GET /running answers HTTP 200 with
# plain body OK once the Flask setup UI is serving.
adsb_feeder_image_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  if [[ "$code" == "302" ]]; then
    return 0
  fi
  [[ "$code" == "200" && "$body" == "OK" ]]
}

adsb_feeder_image_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(adsb_feeder_image_probe_host "$(adsb_feeder_image_env_host)")"
  port="$(adsb_feeder_image_env_port)"
  probe_url="http://${probe_host}:${port}/running"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if adsb_feeder_image_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (restart or probe failure).
adsb_feeder_image_rollback_and_probe() {
  if tap_pkg_rollback adsb-feeder-image; then
    ln -sf /opt/adsb-feeder-image/current/bin/adsb-feeder-image /usr/local/bin/adsb-feeder-image
    systemctl restart adsb-feeder-image || true
    if adsb_feeder_image_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the ADSB Feeder Image /running probe; check journalctl -u adsb-feeder-image"
    fi
  else
    msg_error "Rollback failed; check journalctl -u adsb-feeder-image"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/adsb-feeder-image/current && ! -x /opt/adsb-feeder-image/current/bin/adsb-feeder-image ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    msg_error "ADS-B Feeder Image env file ${ADSB_FEEDER_IMAGE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheel closure is CPython 3.12 (the launcher refuses other
  # minors); fail before touching the tap package when the runtime no longer
  # matches. Reinstalling the LXC re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (adsb-feeder-image-latest / adsb-feeder-image-<version>, never
  # the repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE. The version is pinned (3.0.16, from
  # homebrew-tap pkg/packages.json) rather than "latest": the published
  # manifest uses the per-package "releases" schema, which tap-pkg latest
  # resolution cannot read, so a "latest" update would fail closed. Bump the
  # pin here when the tap publishes a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/adsb-feeder-image-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink /opt/adsb-feeder-image/current 2>/dev/null || true)
  if ! tap_pkg_update adsb-feeder-image 3.0.16 "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/adsb-feeder-image/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      adsb_feeder_image_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/adsb-feeder-image/current/bin/adsb-feeder-image /usr/local/bin/adsb-feeder-image
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart adsb-feeder-image; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    adsb_feeder_image_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example a broken wheel or app-tree sync); probe the upstream /running
  # route before reporting success. On failure roll back, restart the previous
  # version, and probe that too. The launcher re-syncs program files from the
  # swapped keg on restart while preserving /opt/adsb/config and state.
  if adsb_feeder_image_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /running probe on the updated package; rolling back"
  adsb_feeder_image_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no empty
# string literal is repeated per line (Sonar shell:S1192). The dashboard
# address is printed scheme-less; the preceding line tells clients it is
# plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s ADS-B Feeder Image setup UI (plain HTTP on the container address; the Flask setup UI has no TLS listener configured):%s\n%s%s%s%s:18103%s\n%s%s Service environment: /opt/adsb-feeder-image/adsb-feeder-image.env (mode 0600); editable app config: /opt/adsb/config/.env (mode 0600) and /opt/adsb/config/config.json. Both are preserved across updates.%s\n%s%s Upstream setup app: the Flask UI configures upstream Docker Compose feeder containers from ghcr.io (not bundled); Docker is installed in this container, but actual ADS-B reception needs USB/network SDR hardware passed through (LXC USB passthrough is not standard in Proxmox VE; upstream recommends a VM for USB SDRs). The setup app generates its own web-auth secret and login credentials on first use; no default credentials are installed.%s\n%s%s The service binds loopback 127.0.0.1:18103 by default (the tap formula service bind; upstream app mode listens on 0.0.0.0:1099). For LAN or public use change ADSB_FEEDER_IMAGE_HOST/PORT in the env file, front it with your own TLS reverse proxy, and restart: systemctl restart adsb-feeder-image. Never expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 3.0.16 (the per-package manifest is releases-shaped, so latest resolution fails closed), restart the service, and gate on the bounded /running probe, rolling back to the previous version on failure. /opt/adsb/config and run state survive package swaps.%s\n%s%s Licence: GPL-3.0-only (upstream dirkhh/adsb-feeder-image); the setup stack is provided as-is and feeder aggregator/feed services have their own terms.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback adsb-feeder-image && systemctl restart adsb-feeder-image%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
