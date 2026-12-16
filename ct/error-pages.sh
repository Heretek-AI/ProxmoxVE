#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tarampampam/error-pages

APP="Error Pages"
var_tags="${var_tags:-web;http;utilities}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-256}"
var_disk="${var_disk:-2}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_error_pages_addr / var_error_pages_port before creating the
# container to change the bind the launcher renders; empty keeps the tap
# formula bind (loopback 127.0.0.1:18043, plain HTTP).
export var_error_pages_addr="${var_error_pages_addr:-}"
export var_error_pages_port="${var_error_pages_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/error-pages-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="error-pages"
var_install="${NSAPP}-install"
color
catch_errors

# HTTP_ADDR/HTTP_PORT from the per-service env file (operator-editable),
# falling back to the tap formula bind 127.0.0.1:18043 when unset or
# malformed.
ERROR_PAGES_ENV_FILE="/opt/error-pages/error-pages.env"

error_pages_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ERROR_PAGES_ENV_FILE" 2>/dev/null | tail -n 1
}

error_pages_config_addr() {
  local addr=""
  if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
    addr="$(error_pages_env_value HTTP_ADDR)"
  fi
  case "$addr" in
  '' | *[!0-9A-Fa-f:.]*)
    addr="127.0.0.1"
    ;;
  *)
    # A bare IPv4/IPv6 literal passes through unchanged.
    ;;
  esac
  printf '%s\n' "$addr"
}

error_pages_config_port() {
  local port=""
  if [[ -s "$ERROR_PAGES_ENV_FILE" ]]; then
    port="$(error_pages_env_value HTTP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18043"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18043"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
error_pages_probe_host() {
  local addr="$1"
  case "$addr" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$addr"
    ;;
  esac
}

# Bounded health probe: GET /healthz answers HTTP 200 with the body "OK"
# once the server is serving. That is exactly what the tap formula's own
# test asserts -- assert_equal "OK", health.strip -- so the probe checks
# both the status and the body instead of assuming a bare 200. GET /
# deliberately renders the 404 error page, so / is never the probe here,
# and nothing pretends it returned 200.
error_pages_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == "OK" ]]
}

error_pages_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(error_pages_probe_host "$(error_pages_config_addr)")"
  port="$(error_pages_config_port)"
  probe_url="http://${probe_host}:${port}/healthz"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if error_pages_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/error-pages/current && ! -x /opt/error-pages/current/bin/error-pages ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates a per-package rolling release
  # (error-pages-latest, never the repository-wide latest), so point
  # tap-pkg at that tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/error-pages-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"4.2.8":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="4.2.8"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/error-pages/current 2>/dev/null || true)
  if ! tap_pkg_update error-pages "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/error-pages/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback error-pages || msg_error "Rollback failed"
      ln -sf /opt/error-pages/current/bin/error-pages /usr/local/bin/error-pages 2>/dev/null || true
      ln -sf /opt/error-pages/current/bin/error-pages-builder /usr/local/bin/error-pages-builder 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/error-pages/current/bin/error-pages /usr/local/bin/error-pages
  ln -sf /opt/error-pages/current/bin/error-pages-builder /usr/local/bin/error-pages-builder
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart error-pages; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback error-pages; then
      ln -sf /opt/error-pages/current/bin/error-pages /usr/local/bin/error-pages
      ln -sf /opt/error-pages/current/bin/error-pages-builder /usr/local/bin/error-pages-builder
      systemctl restart error-pages || true
    else
      msg_error "Rollback failed; check journalctl -u error-pages"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (a bad build, a bind conflict, a rejected template flag). Probe
  # /healthz before reporting success; on failure roll back, restart the
  # previous version, and probe that too.
  if error_pages_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /healthz probe on the updated package; rolling back"
  if tap_pkg_rollback error-pages; then
    ln -sf /opt/error-pages/current/bin/error-pages /usr/local/bin/error-pages
    ln -sf /opt/error-pages/current/bin/error-pages-builder /usr/local/bin/error-pages-builder
    systemctl restart error-pages || true
    if error_pages_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check journalctl -u error-pages"
    fi
  else
    msg_error "Rollback failed; check journalctl -u error-pages"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Error-page backend (plain HTTP on the container's tap port; the server binds loopback, so reach it through your own TLS reverse proxy):${CL}"
# Scheme-less on purpose: error-pages serves plain HTTP here and the
# loopback bind is fronted by the operator's own TLS reverse proxy, so a
# bare host keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18043${CL}"
echo -e "${INFO}${YW} The server binds loopback 127.0.0.1:18043 by default (the tap formula service bind). Point your reverse proxy's error_page / catch-all route at 127.0.0.1:18043 and add a TLS listener there; do not expose the plain-HTTP port raw to the internet.${CL}"
echo -e "${INFO}${YW} Bind and behaviour live in /opt/error-pages/error-pages.env (mode 0600): HTTP_ADDR, HTTP_PORT, DEFAULT_ERROR_PAGE (default 404), TEMPLATE_NAME (app-down is the default built-in), and SEND_SAME_HTTP_CODE=true when this is the direct backend instead of a proxy-intercept target. Apply edits with: systemctl restart error-pages${CL}"
echo -e "${INFO}${YW} Templates are embedded in the binary, so there are no template files to keep in sync. Custom templates go in /opt/error-pages/templates (outside the versioned tap keg, so updates never clobber them) and are selected with HTML_TEMPLATE / JSON_TEMPLATE / XML_TEMPLATE / PLAINTEXT_TEMPLATE in the env file (a file path, URL, or inline text, read at startup).${CL}"
echo -e "${INFO}${YW} Static pages: error-pages-builder --out /opt/error-pages/static --index renders every built-in template into per-template subdirectories under /opt/error-pages/static.${CL}"
echo -e "${INFO}${YW} Health probe: GET /healthz answers 200 with body OK. GET / deliberately renders the 404 page. Logs: journalctl -u error-pages${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback error-pages && systemctl restart error-pages${CL}"
