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
# container to change the bind the launcher renders; empty keeps the
# loopback 127.0.0.1:18043 bind, plain HTTP.
# Set var_error_pages_version to pin an upstream release tag (a leading
# "v" is optional); empty resolves the latest official release.
export var_error_pages_addr="${var_error_pages_addr:-}"
export var_error_pages_port="${var_error_pages_port:-}"
export var_error_pages_version="${var_error_pages_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/error-pages-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="error-pages"
var_install="${NSAPP}-install"
color
catch_errors

# HTTP_ADDR/HTTP_PORT from the per-service env file (operator-editable),
# falling back to the loopback bind 127.0.0.1:18043 when unset or
# malformed. These readers are duplicated in the install script and in
# the updater it generates (/usr/local/bin/error-pages-update); keep
# the three copies in step.
ERROR_PAGES_ENV_FILE="/opt/error-pages/error-pages.env"
ERROR_PAGES_VERSION_FILE="/opt/error-pages/.installed_version"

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
# once the server is serving (the check upstream's own test asserts), so
# the probe checks both the status and the body instead of assuming a
# bare 200. GET / deliberately renders the 404 error page, so / is never
# the probe here, and nothing pretends it returned 200.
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

# Installed upstream tag (e.g. v4.2.8) from the file the installer
# records after a healthy install/update, when present.
error_pages_installed_version() {
  if [[ -s "$ERROR_PAGES_VERSION_FILE" ]]; then
    head -n 1 "$ERROR_PAGES_VERSION_FILE" | tr -d '[:space:]'
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/error-pages/current/bin/error-pages ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/error-pages-update ]]; then
    msg_error "Updater not found at /usr/local/bin/error-pages-update; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$ERROR_PAGES_ENV_FILE" ]]; then
    msg_error "${APP} env file ${ERROR_PAGES_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local pinned="${var_error_pages_version:-${ERROR_PAGES_VERSION:-latest}}"
  if [[ -z "$pinned" ]]; then
    pinned="latest"
  fi
  # A pinned value reaches the updater as the target tag; "latest"
  # resolves the newest official release there. The updater
  # re-validates strictly before resolving.
  if [[ "$pinned" != "latest" ]] &&
    [[ ! "$pinned" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ || "$pinned" == *".."* ]]; then
    msg_error "Invalid ERROR_PAGES_VERSION value: ${pinned} (expected latest or a release tag such as v4.2.8)"
    exit 1
  fi

  local installed=""
  installed="$(error_pages_installed_version)"
  msg_info "Updating ${APP} (installed: ${installed:-unknown}, target: ${pinned})"
  # error-pages-update stages a checksum-verified official release
  # asset or a native Go build before touching the service, swaps
  # current, restarts, and gates on the /healthz probe with automatic
  # roll-back to the previous release. It exits non-zero on any
  # failure, including a failed roll-back probe.
  if ! /usr/local/bin/error-pages-update "$pinned"; then
    msg_error "Update of ${APP} failed; see messages above (the previous version was restored when possible). Check: journalctl -u error-pages"
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Error-page backend (plain HTTP; the server binds loopback by default, so reach it through your own TLS reverse proxy):${CL}"
# Scheme-less on purpose: error-pages serves plain HTTP here and the
# loopback bind is fronted by the operator's own TLS reverse proxy, so a
# bare host keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18043${CL}"
echo -e "${INFO}${YW} The server binds loopback 127.0.0.1:18043 by default. Point your reverse proxy's error_page / catch-all route at 127.0.0.1:18043 and add a TLS listener there; do not expose the plain-HTTP port raw to the internet.${CL}"
echo -e "${INFO}${YW} Bind and behaviour live in /opt/error-pages/error-pages.env (mode 0600): HTTP_ADDR, HTTP_PORT, DEFAULT_ERROR_PAGE (default 404), TEMPLATE_NAME (app-down is the default built-in), and SEND_SAME_HTTP_CODE=true when this is the direct backend instead of a proxy-intercept target. Apply edits with: systemctl restart error-pages${CL}"
echo -e "${INFO}${YW} Templates are embedded in the binary, so there are no template files to keep in sync. Custom templates go in /opt/error-pages/templates (outside the versioned release directory, so updates never clobber them) and are selected with HTML_TEMPLATE / JSON_TEMPLATE / XML_TEMPLATE / PLAINTEXT_TEMPLATE in the env file (a file path, URL, or inline text, read at startup).${CL}"
echo -e "${INFO}${YW} Static pages: error-pages-builder --out /opt/error-pages/static --index renders every built-in template into per-template subdirectories under /opt/error-pages/static.${CL}"
echo -e "${INFO}${YW} Health probe: GET /healthz answers 200 with body OK. GET / deliberately renders the 404 page. Logs: journalctl -u error-pages${CL}"
echo -e "${INFO}${YW} Rollback: ln -sfn \$(readlink -f /opt/error-pages/.previous) /opt/error-pages/current && ln -sf /opt/error-pages/current/bin/error-pages /usr/local/bin/error-pages && systemctl restart error-pages (or re-run the update to return to the newest release).${CL}"
