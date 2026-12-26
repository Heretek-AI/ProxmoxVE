#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/webstudio-is/webstudio | https://webstudio.is

EMPTY_STR=""
WEB_STUDIO_PROBE_SCHEME="http"
WEB_STUDIO_LOOPBACK="127.0.0.1"

APP="Web Studio"
var_tags="${var_tags:-web;builder;website-builder;visual-development}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Optional upstream release pin (for example 0.317.0); empty tracks the
# latest official webstudio-is/webstudio release at update time.
export var_web_studio_version="${var_web_studio_version:-$EMPTY_STR}"
# Optional public Builder URL (no trailing slash), e.g. an HTTPS reverse
# proxy URL. Written to DEPLOYMENT_URL in /opt/web-studio/.env by the
# installer (upstream refuses to start on an empty value). Defaults to
# the container IP on port 3000 (plain HTTP in that install).
export var_web_studio_deployment_url="${var_web_studio_deployment_url:-$EMPTY_STR}"
# Builder dev-login e-mail for DEV_LOGIN=true. The dev-login password is
# the AUTH_SECRET generated at install (see /opt/web-studio/.env, mode 0600).
export var_web_studio_dev_login_email="${var_web_studio_dev_login_email:-admin@example.com}"

header_info "$APP"
variables
# Guarantee the slug matches install/web-studio-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="web-studio"
var_install="${NSAPP}-install"
color
catch_errors

WEB_STUDIO_ENV_FILE="/opt/web-studio/.env"
WEB_STUDIO_VERSION_FILE="/opt/web-studio/VERSION"
WEB_STUDIO_MODE_FILE="/opt/web-studio/MODE"
WEB_STUDIO_UPDATER="/usr/local/bin/web-studio-update"

web_studio_env_port() {
  local port="$EMPTY_STR"
  if [[ -s "$WEB_STUDIO_ENV_FILE" ]]; then
    port="$(sed -n 's/^PORT=//p' "$WEB_STUDIO_ENV_FILE" | tail -n 1)"
  fi
  case "$port" in
  "$EMPTY_STR" | *[!0-9]*) port="3000" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="3000"
  fi
  printf '%s\n' "$port"
}

web_studio_wait_for_service() {
  local port deadline
  port="$(web_studio_env_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if curl -s --max-time 3 "${WEB_STUDIO_PROBE_SCHEME}://${WEB_STUDIO_LOOPBACK}:${port}/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  return 1
}

web_studio_resolve_latest() {
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/webstudio-is/webstudio/releases/latest" 2>/dev/null)" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "${tag#v}"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "$WEB_STUDIO_VERSION_FILE" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x "$WEB_STUDIO_UPDATER" ]]; then
    msg_error "No ${APP} updater found at ${WEB_STUDIO_UPDATER}; reinstall the container to restore it."
    exit 1
  fi
  if [[ ! -s "$WEB_STUDIO_ENV_FILE" ]]; then
    msg_error "Required ${WEB_STUDIO_ENV_FILE} missing; reinstall ${APP}."
    exit 1
  fi

  local installed_version="$EMPTY_STR" installed_mode="$EMPTY_STR" target_version="$EMPTY_STR"
  installed_version="$(cat "$WEB_STUDIO_VERSION_FILE")"
  if [[ -f "$WEB_STUDIO_MODE_FILE" ]]; then
    installed_mode="$(cat "$WEB_STUDIO_MODE_FILE")"
  fi
  case "$installed_version" in
  "$EMPTY_STR" | *[!0-9.]*) ;;
  *) ;;
  esac

  # Resolve the target release: an explicit pin wins, then the latest
  # official upstream release, then (when the API is unreachable) the
  # installed version itself so the update degrades to a verified
  # no-op for a healthy source build instead of failing blind.
  if [[ -n "${var_web_studio_version:-$EMPTY_STR}" && "${var_web_studio_version}" != "latest" ]]; then
    target_version="${var_web_studio_version#v}"
  else
    target_version="$(web_studio_resolve_latest || true)"
    if [[ -z "$target_version" ]]; then
      target_version="$installed_version"
    fi
  fi
  if [[ -z "$target_version" ]]; then
    msg_error "Could not resolve a ${APP} target release; refusing to update blind."
    exit 1
  fi

  if [[ "$target_version" == "$installed_version" && "$installed_mode" == "source" ]]; then
    msg_ok "${APP} is already up to date (${installed_version})"
    exit 0
  fi

  # If the deploy fails (download, build or probe error), the service
  # must be left running on the existing installation instead of
  # staying stopped. web-studio-update itself keeps the old build in
  # place until the new one is verified on the interface port and
  # restores it on failure; this trap is the caller-side guarantee.
  local service_stopped=0
  restart_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restarting ${APP} service with the existing installation!"
      systemctl start web-studio 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restart_on_failure EXIT

  msg_info "Stopping Service"
  systemctl stop web-studio || exit 1
  service_stopped=1
  msg_ok "Stopped Service"

  msg_info "Updating ${APP} to ${target_version}"
  $STD "$WEB_STUDIO_UPDATER" "$target_version" || exit 1
  msg_ok "Updated ${APP} to ${target_version}"

  msg_info "Starting Service"
  systemctl start web-studio || exit 1
  service_stopped=0
  trap - EXIT
  msg_ok "Started Service"

  msg_info "Waiting for ${APP} service probe"
  if ! web_studio_wait_for_service; then
    msg_error "${APP} did not answer on port $(web_studio_env_port) after the update; check: journalctl -u web-studio -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

# Footer lines are built with one printf -v (colour vars as %s args) and
# the repeated reset hoisted into CL_RESET, so no empty string literal
# is repeated per line. The Builder serves plain HTTP on 3000 in this
# install (put an HTTPS reverse proxy in front beyond a trusted LAN),
# so the address is printed scheme-less as host:port.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access the Builder using the following address (plain HTTP, port 3000):%s\n%s%s%s%s:3000%s\n%s%s Builder login (dev login): use the AUTH_SECRET in /opt/web-studio/.env as the password for %s.%s\n%s%s Configuration and secrets: /opt/web-studio/.env (mode 0600). Set a real DEPLOYMENT_URL there before use and put an HTTPS reverse proxy in front beyond a trusted LAN.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${var_web_studio_dev_login_email:-admin@example.com}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
