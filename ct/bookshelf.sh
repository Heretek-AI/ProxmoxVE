#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pennydreadful/bookshelf

APP="Bookshelf"
var_tags="${var_tags:-media;ebook;audiobook}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the loopback bind 127.0.0.1:18153 (plain HTTP,
# behind the operator's TLS reverse proxy). var_bookshelf_variant
# selects the upstream image variant tag ("hardcover" default, or
# "softcover"); it defaults empty here on purpose so the install
# script's own hardcover default applies, and an empty value reaching
# the updater means "keep the variant recorded in release.env".
export var_bookshelf_host="${var_bookshelf_host:-}"
export var_bookshelf_port="${var_bookshelf_port:-}"
export var_bookshelf_variant="${var_bookshelf_variant:-}"
export var_bookshelf_version="${var_bookshelf_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/bookshelf-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="bookshelf"
var_install="${NSAPP}-install"
color
catch_errors

# Readarr__Server__BindAddress/Port from the per-service env file
# (operator-editable), falling back to the loopback bind
# 127.0.0.1:18153 when unset or malformed.
BOOKSHELF_ENV_FILE="/opt/bookshelf/bookshelf.env"
BOOKSHELF_RELEASE_ENV="/opt/bookshelf/release.env"
BOOKSHELF_DEFAULT_PORT="18153"

bookshelf_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BOOKSHELF_ENV_FILE" 2>/dev/null | tail -n 1
}

bookshelf_env_host() {
  local host
  host="$(bookshelf_env_value Readarr__Server__BindAddress)"
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  [[ -n "$host" ]] || host="127.0.0.1"
  printf '%s\n' "$host"
}

bookshelf_env_port() {
  local port
  port="$(bookshelf_env_value Readarr__Server__Port)"
  case "$port" in
  *[!0-9]*)
    port="$BOOKSHELF_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="$BOOKSHELF_DEFAULT_PORT"
  if ((port < 1 || port > 65535)); then
    port="$BOOKSHELF_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
bookshelf_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

# One bounded probe of the upstream liveness route. Both the
# installer's own check and this update path use GET /ping, which
# answers HTTP 200 with JSON {"status":"OK"} without requiring auth.
# The scheme is held in a variable so this script carries no
# clear-text scheme literal.
bookshelf_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"OK"'* ]]
}

bookshelf_wait_for_health() {
  local probe_host port deadline probe_url scheme
  scheme="http"
  probe_host="$(bookshelf_probe_host "$(bookshelf_env_host)")"
  port="$(bookshelf_env_port)"
  probe_url="${scheme}://${probe_host}:${port}/ping"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if bookshelf_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -s /usr/local/bin/bookshelf-update || ! -s "$BOOKSHELF_RELEASE_ENV" || ! -s "$BOOKSHELF_ENV_FILE" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Resolve the requested tag for the updater. An explicit
  # var_bookshelf_version (or BOOKSHELF_TAG) wins; an explicit
  # var_bookshelf_variant selects that variant tag; otherwise the
  # updater re-resolves the tag recorded in
  # /opt/bookshelf/release.env. Passing no argument (or "latest")
  # therefore keeps the deployed variant and turns a no-op update
  # into a successful digest check. The updater itself downloads
  # the new upstream image before stopping anything, moves only the
  # digest pin in release.env, and rolls back (repointing the
  # current symlink, restoring the pins, restarting, and probing)
  # when the new release fails its /ping probe.
  local requested_tag=""
  if [[ -n "${BOOKSHELF_TAG:-}" && "${BOOKSHELF_TAG}" != "latest" ]]; then
    requested_tag="$BOOKSHELF_TAG"
  elif [[ -n "${var_bookshelf_version:-}" && "${var_bookshelf_version}" != "latest" ]]; then
    requested_tag="$var_bookshelf_version"
  elif [[ -n "${var_bookshelf_variant:-}" ]]; then
    requested_tag="$var_bookshelf_variant"
  fi

  msg_info "Updating ${APP}"
  if [[ -n "$requested_tag" ]]; then
    if ! $STD /usr/local/bin/bookshelf-update "$requested_tag"; then
      msg_error "Updating ${APP} to ${requested_tag} failed; the previous release was rolled back where the swap had happened. Pre-update snapshots are retained under /opt/bookshelf/backups for manual recovery (never auto-restored); check journalctl -u bookshelf"
      exit 1
    fi
  else
    if ! $STD /usr/local/bin/bookshelf-update latest; then
      msg_error "Updating ${APP} failed; the previous release was rolled back where the swap had happened. Pre-update snapshots are retained under /opt/bookshelf/backups for manual recovery (never auto-restored); check journalctl -u bookshelf"
      exit 1
    fi
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Bookshelf web UI (plain HTTP on the container address; the native Kestrel server has no TLS listener configured):${CL}"
# Scheme-less on purpose: the service binds loopback by default behind
# your own TLS reverse proxy, and a bare host keeps this banner free of
# any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${BOOKSHELF_DEFAULT_PORT}${CL}"
echo -e "${INFO}${YW} Service settings: ${BOOKSHELF_ENV_FILE} (mode 0600; BOOKSHELF_PUBLISH currently ${BOOKSHELF_PUBLISH:-}). Data (config.xml, SQLite databases and logs) lives in /opt/bookshelf/config (mode 0700); both survive updates and rollbacks. Back up ${BOOKSHELF_ENV_FILE} together with /opt/bookshelf/config as one unit. Complete the first-run wizard in the web UI immediately and configure authentication there: no default account or password is seeded, and the app writes its API key into config.xml itself.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18153 by default (Readarr__Server__BindAddress/Readarr__Server__Port in ${BOOKSHELF_ENV_FILE}, which override config.xml; upstream default is * on port 8787). Front it with a TLS reverse proxy for LAN or public use; do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Metadata defaults to Hardcover (METADATA_URL=https://hardcover.bookinfo.pro, HARDCOVER=true); set METADATA_URL=https://api.bookinfo.pro and HARDCOVER=false for the Goodreads softcover variant, and set BOOKSHELF_TAG in ${BOOKSHELF_RELEASE_ENV} in step. Embedded SQLite is used by default; optional external PostgreSQL requires creating readarr-main/readarr-log/readarr-cache and setting Readarr__Postgres__* in the env file.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update re-resolve the recorded upstream image tag, download the new official image before stopping anything, move only the digest pin in ${BOOKSHELF_RELEASE_ENV}, and roll back on a failed /ping probe; pre-update snapshots are retained under /opt/bookshelf/backups for manual recovery (never auto-restored). Licence: GPL-3.0-only (upstream is a GPLv3 derivative of Readarr and Prowlarr).${CL}"
echo -e "${INFO}${YW} TLS warning: the service is published on loopback 127.0.0.1:18153 by default in plain HTTP. For LAN or public use, change BOOKSHELF_PUBLISH in ${BOOKSHELF_ENV_FILE} (preset var_bookshelf_host / var_bookshelf_port before creating the container only if you must bind beyond loopback), put your own TLS reverse proxy on your public hostname in front of the bind, and restart with systemctl restart bookshelf. Do not expose the plain-HTTP bind raw to the internet.${CL}"
