#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DartSteven/Nutify

APP="Nutify"
var_tags="${var_tags:-monitoring;ups;network-ups-tools}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/nutify-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="nutify"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service env file (operator-editable, mode 0600), holding the
# generated SECRET_KEY and the stable NUTIFY_VAR path. The probe port
# is read back from the seeded app config with the tap registry port
# 18039 as the fallback when a value is unset or malformed.
NUTIFY_APP_SETTINGS="/opt/nutify/var/nutify/app/config/settings.txt"

nutify_settings_port() {
  local port=""
  if [[ -s "$NUTIFY_APP_SETTINGS" ]]; then
    port="$(sed -n 's/^[[:space:]]*SERVER_PORT[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$NUTIFY_APP_SETTINGS" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18039"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18039"
  fi
  printf '%s\n' "$port"
}

# Bounded web probe: Nutify answers GET / with an HTTP 2xx/3xx once it
# is serving (the setup wizard may answer with a redirect to the
# first-run flow). Any other result keeps the loop going until the
# deadline.
nutify_wait_for_web() {
  local port deadline code
  port="$(nutify_settings_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or the service failed).
      ;;
    esac
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/nutify/current && ! -x /opt/nutify/current/bin/nutify ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.13 builds (upstream's pin); the
  # launcher refuses any other minor, and the standalone launcher
  # resolves python3.13 from PATH. Fail before touching the tap
  # package when the runtime no longer matches; reinstalling the LXC
  # re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.13 >/dev/null 2>&1; then
    python_minor="$(python3.13 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.13" ]]; then
    msg_error "${APP} requires CPython 3.13 on PATH as python3.13 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (nutify-latest / nutify-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the nutify
  # standalone artifact is published this fails closed and leaves the
  # running version alone. The version is pinned (0.3.0) rather than
  # "latest": the published manifest uses the per-package "releases"
  # schema (schema_version/package/latest/releases), which tap-pkg's
  # latest resolution (packages//artifacts[]) cannot resolve, so a
  # "latest" update would fail closed after the service is already
  # stopped. Bump the pin here when the tap publishes a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/nutify-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps 'current' after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed 'current'; an unconditional
  # rollback would silently downgrade to '.previous' on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/nutify/current 2>/dev/null || true)
  if ! tap_pkg_update nutify 0.3.0 "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/nutify/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback nutify || msg_error "Rollback failed"
      ln -sf /opt/nutify/current/bin/nutify /usr/local/bin/nutify 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/nutify/current/bin/nutify /usr/local/bin/nutify
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart nutify; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback nutify; then
      ln -sf /opt/nutify/current/bin/nutify /usr/local/bin/nutify
      systemctl restart nutify || true
    else
      msg_error "Rollback failed; check journalctl -u nutify"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example the CPython minor no longer matching the
  # packaged wheels). Probe the web UI before reporting success; on
  # failure roll back, restart the previous version, and probe that
  # too. The seeded var tree (SQLite database and config under
  # /opt/nutify/var/nutify/app) is never touched by an update or a
  # rollback: only the versioned tap keg 'current' symlink moves.
  if nutify_wait_for_web; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the web probe on the updated package; rolling back"
  if tap_pkg_rollback nutify; then
    ln -sf /opt/nutify/current/bin/nutify /usr/local/bin/nutify
    systemctl restart nutify || true
    if nutify_wait_for_web; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the web probe; check journalctl -u nutify"
    fi
  else
    msg_error "Rollback failed; check journalctl -u nutify"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Nutify web UI (Flask, plain HTTP on loopback inside the container):${CL}"
# Scheme-less on purpose: the app binds loopback 127.0.0.1:18039 in
# this install behind your own TLS reverse proxy, and a bare host
# keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18039/${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18039 by default (the tap registry port; upstream's Docker default is all interfaces on 5050). For LAN use, change SERVER_HOST/SERVER_PORT in /opt/nutify/var/nutify/app/config/settings.txt, put a TLS reverse proxy in front (SSL_ENABLED stays false upstream-side), and restart: systemctl restart nutify.${CL}"
echo -e "${INFO}${YW} No default password is seeded: open the setup wizard on first start and create the admin account there. SECRET_KEY was generated once into /opt/nutify/nutify.env (mode 0600, root only) and is never regenerated or printed; changing it later invalidates stored provider credentials.${CL}"
echo -e "${INFO}${YW} Data: /opt/nutify/var/nutify/app (seeded once on first start: SQLite database instance/nutify.db.sqlite, logs, generated NUT config). Updates never overwrite this tree; back it up together with /opt/nutify/nutify.env.${CL}"
echo -e "${INFO}${YW} NUT scope (honest limitation): remote monitoring and netclient mode against a NUT server you operate (another host's upsd on port 3493, a NAS, ...). Local-driver mode is not claimed: there is no nut-scanner auto-detection and no SNMP driver here, and attached-device/driver management is unverified without hardware -- use upstream's Docker image, which compiles its own full NUT, for a UPS physically attached to this host. Chart PNG export and graphic notification cards are excluded (no kaleido/Pillow) and degrade with a clean upstream error.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback nutify && systemctl restart nutify${CL}"
