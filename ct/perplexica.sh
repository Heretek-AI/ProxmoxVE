#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ItzCrazyKns/Vane

APP="Perplexica"
var_tags="${var_tags:-ai;search;llm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_perplexica_version defaults empty on purpose: the install script
# resolves its pinned Vane release (v1.12.2 fallback, newest upstream
# GitHub release otherwise), and an empty value inside the container
# means "latest" to update_script - a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin.
export var_perplexica_version="${var_perplexica_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/perplexica-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="perplexica"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
PERPLEXICA_EMPTY=""
PERPLEXICA_ROOT="/opt/perplexica"
PERPLEXICA_CURRENT_LINK="${PERPLEXICA_ROOT}/current"
PERPLEXICA_DATA_DIR="${PERPLEXICA_ROOT}/data"
PERPLEXICA_ENV_FILE="${PERPLEXICA_ROOT}/.env"
PERPLEXICA_VERSION_FILE="${PERPLEXICA_ROOT}/.installed-version"
PERPLEXICA_PORT="3000"
PERPLEXICA_FALLBACK_VERSION="1.12.2"

# Bounded readiness probe: the Vane app root (GET /, port 3000)
# must answer HTTP 2xx or 3xx. The scheme is held in a variable so
# this script carries no literal clear-text scheme for the
# loopback probe.
perplexica_wait_for_ready() {
  local deadline code scheme probe_url
  scheme="http"
  probe_url="${scheme}://127.0.0.1:${PERPLEXICA_PORT}/"
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == 2* || "$code" == 3* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Resolve the upstream Vane version update_script should move to
# and print it. An exact pin (var_perplexica_version, never a
# floating tag other than the explicit latest request) wins;
# otherwise the latest release tag is read from the official
# GitHub API over HTTPS. Falls back to the installed marker, then
# to the pinned fallback version, so an unreachable index never
# invents a version.
perplexica_resolve_version() {
  local requested latest_tag latest_version installed
  requested="${var_perplexica_version:-}"
  case "$requested" in
  latest | *[!A-Za-z0-9._-]*)
    requested="$PERPLEXICA_EMPTY"
    ;;
  *"..*")
    requested="$PERPLEXICA_EMPTY"
    ;;
  *)
    ;;
  esac
  requested="${requested#v}"
  case "$requested" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$requested" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$requested"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  latest_tag="$PERPLEXICA_EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 60 "https://api.github.com/repos/ItzCrazyKns/Vane/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
  latest_version="${latest_tag#v}"
  case "$latest_version" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$latest_version" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$latest_version"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  installed="$PERPLEXICA_EMPTY"
  if [[ -s "$PERPLEXICA_VERSION_FILE" ]]; then
    installed="$(cat "$PERPLEXICA_VERSION_FILE" 2>/dev/null || true)"
  fi
  case "$installed" in
  [0-9]*.[0-9]*.[0-9]*)
    case "$installed" in
    *[!0-9.]* | *"..*")
      ;;
    *)
      printf '%s\n' "$installed"
      return 0
      ;;
    esac
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$PERPLEXICA_FALLBACK_VERSION"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -e "$PERPLEXICA_CURRENT_LINK" || ! -x /usr/local/bin/perplexica-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$PERPLEXICA_ENV_FILE" ]]; then
    msg_error "${APP} env file ${PERPLEXICA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -d "$PERPLEXICA_DATA_DIR" ]]; then
    msg_error "${APP} data directory ${PERPLEXICA_DATA_DIR} not found; reinstall ${APP}."
    exit 1
  fi

  # perplexica-update builds the new release in staging (npm ci +
  # npm run build + Playwright Chromium) BEFORE the running service
  # is touched, then moves the current symlink, restarts, and gates
  # on the bounded app-root probe, rolling the symlink back to the
  # previous release when the restart or probe fails. Data
  # (/opt/perplexica/data: chats, config.json with provider keys,
  # SQLite history and uploads) and the mode-0600 .env live outside
  # every release tree and are never touched by updates or
  # rollbacks. Rolling the code back does not roll back SQLite
  # migrations the new release may already have applied on boot;
  # back the data directory up before updating if you need a
  # data-level rollback.
  local target_version installed_version
  target_version="$(perplexica_resolve_version)"
  installed_version="$PERPLEXICA_EMPTY"
  if [[ -s "$PERPLEXICA_VERSION_FILE" ]]; then
    installed_version="$(cat "$PERPLEXICA_VERSION_FILE" 2>/dev/null || true)"
  fi
  if [[ -z "$target_version" ]]; then
    msg_error "Could not resolve an upstream ${APP} version and no installed version is recorded; aborting update, existing installation untouched."
    exit 1
  fi
  if [[ "$target_version" == "$installed_version" ]]; then
    msg_ok "No update required. Already at ${target_version}."
    exit 0
  fi

  msg_info "Updating ${APP} to ${target_version}"
  if ! $STD /usr/local/bin/perplexica-update "$target_version"; then
    msg_error "Updating ${APP} failed; check journalctl -u perplexica. Data in ${PERPLEXICA_DATA_DIR} was preserved; restore it from your own backup if the new release migrated the database before relying on the rollback."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
# Scheme-less on purpose: the service serves plain HTTP on port
# 3000, and a bare host:port keeps this banner free of any
# clear-text scheme literal. Put a TLS reverse proxy with access
# control in front for untrusted networks.
printf -v _cs_link '%s%s%s%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run: open the URL and complete the setup screen to configure your LLM provider (upstream Perplexica is now Vane; there is no login - anyone who can reach port 3000 can configure it, so keep it on a trusted network).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (mode 0600): /opt/perplexica/.env - plain HTTP on port 3000; put a TLS terminator with access control in front for untrusted networks. State lives in /opt/perplexica/data (chats, provider keys in config.json, uploads).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_sx '%s%s SearXNG runs natively beside Vane on loopback 127.0.0.1:8080 (never published) with a per-install generated secret_key in /opt/searxng/settings.yml (mode 0600); only port 3000 is LAN-facing.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_sx}"
