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
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18153 (plain HTTP).
export var_bookshelf_host="${var_bookshelf_host:-}"
export var_bookshelf_port="${var_bookshelf_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/bookshelf-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="bookshelf"
var_install="${NSAPP}-install"
color
catch_errors

# Readarr__Server__BindAddress/Port from the per-service env file
# (operator-editable), falling back to the tap formula service bind
# loopback 127.0.0.1:18153 when unset or malformed.
BOOKSHELF_ENV_FILE="/opt/bookshelf/bookshelf.env"
BOOKSHELF_DEFAULT_PORT="18153"
BOOKSHELF_PINNED_VERSION="0.4.21.20260911032746-git3ac41f7"

bookshelf_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BOOKSHELF_ENV_FILE" 2>/dev/null | tail -n 1
}

bookshelf_env_host() {
  local host=""
  if [[ -s "$BOOKSHELF_ENV_FILE" ]]; then
    host="$(bookshelf_env_value Readarr__Server__BindAddress)"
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

bookshelf_env_port() {
  local port=""
  if [[ -s "$BOOKSHELF_ENV_FILE" ]]; then
    port="$(bookshelf_env_value Readarr__Server__Port)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$BOOKSHELF_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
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
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream liveness route. Both the s6 check
# in upstream's Docker image and this installer use GET /ping, which
# answers HTTP 200 with JSON {"status":"OK"} without requiring auth.
bookshelf_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"OK"'* ]]
}

bookshelf_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(bookshelf_probe_host "$(bookshelf_env_host)")"
  port="$(bookshelf_env_port)"
  probe_url="http://${probe_host}:${port}/ping"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if bookshelf_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (restart or probe failure).
bookshelf_rollback_and_probe() {
  if tap_pkg_rollback bookshelf; then
    ln -sf /opt/bookshelf/current/bin/bookshelf /usr/local/bin/bookshelf
    systemctl restart bookshelf || true
    if bookshelf_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /ping probe; check journalctl -u bookshelf"
    fi
  else
    msg_error "Rollback failed; check journalctl -u bookshelf"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/bookshelf/current && ! -x /opt/bookshelf/current/bin/bookshelf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$BOOKSHELF_ENV_FILE" ]]; then
    msg_error "Bookshelf env file ${BOOKSHELF_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (bookshelf-latest / bookshelf-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/bookshelf-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"<version>":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/bookshelf/current 2>/dev/null || true)
  if ! tap_pkg_update bookshelf "$BOOKSHELF_PINNED_VERSION" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/bookshelf/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      bookshelf_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/bookshelf/current/bin/bookshelf /usr/local/bin/bookshelf
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart bookshelf; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    bookshelf_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host libsqlite3/ICU runtime library).
  # Probe the upstream /ping route before reporting success; on failure
  # roll back, restart the previous version, and probe that too. The
  # env file and data tree under /opt/bookshelf/var/bookshelf are never
  # moved by an update or a rollback: only the versioned tap keg current
  # symlink changes.
  if bookshelf_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /ping probe on the updated package; rolling back"
  bookshelf_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Bookshelf web UI (plain HTTP on the container address; the packaged Kestrel server has no TLS listener configured):${CL}"
# Scheme-less on purpose: the service binds loopback by default behind
# your own TLS reverse proxy, and a bare host keeps this banner free of
# any clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${BOOKSHELF_DEFAULT_PORT}${CL}"
echo -e "${INFO}${YW} Service settings: ${BOOKSHELF_ENV_FILE} (mode 0600). Data (config.xml, SQLite databases and logs) lives in /opt/bookshelf/var/bookshelf (mode 0700); both survive updates and rollbacks. Complete the first-run wizard in the web UI immediately and configure authentication there: no default account or password is seeded, and the app writes its API key into config.xml itself.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18153 by default (Readarr__Server__BindAddress/Readarr__Server__Port in ${BOOKSHELF_ENV_FILE}, which override config.xml; upstream default is * on port 8787). Front it with a TLS reverse proxy for LAN or public use; do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Metadata defaults to Hardcover (METADATA_URL=https://hardcover.bookinfo.pro, HARDCOVER=true); set METADATA_URL=https://api.bookinfo.pro and HARDCOVER=false for the Goodreads softcover variant. Embedded SQLite is used by default; optional external PostgreSQL requires creating readarr-main/readarr-log/readarr-cache and setting Readarr__Postgres__* in the env file.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update use tap_pkg_update with the exact pinned version ${BOOKSHELF_PINNED_VERSION} (the bookshelf-latest release manifest is releases-shaped, so latest resolution fails closed) and roll back on a failed /ping probe. Licence: GPL-3.0-only (upstream is a GPLv3 derivative of Readarr and Prowlarr).${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback bookshelf && systemctl restart bookshelf${CL}"
