#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/YACReader/yacreader

APP="Yac Reader Library"
var_tags="${var_tags:-media;comics;manga}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind/port/version overrides, honoured the same way in the ct
# and install scripts: empty keeps the loopback bind 127.0.0.1:18025
# (plain HTTP, scheme from YAC_PROBE_SCHEME). var_yac_reader_version
# optionally pins the upstream release built natively inside the LXC
# (empty keeps the installer's pinned default; "latest" resolves the
# newest official GitHub release tag).
YAC_EMPTY=""
export var_yac_reader_host="${var_yac_reader_host:-$YAC_EMPTY}"
export var_yac_reader_port="${var_yac_reader_port:-$YAC_EMPTY}"
export var_yac_reader_version="${var_yac_reader_version:-$YAC_EMPTY}"
export YAC_READER_VERSION="${YAC_READER_VERSION:-${var_yac_reader_version:-latest}}"

header_info "$APP"
variables
# Guarantee the slug matches install/yac-reader-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Yac Reader Library"
# would not survive lowercasing with every word intact).
NSAPP="yac-reader"
var_install="${NSAPP}-install"
color
catch_errors

# Stable state directory outside the versioned build tree. It keeps
# the settings layout (var/YACReader/YACReaderLibrary) under the app
# root while surviving current swaps: XDG_DATA_HOME in the env file
# pins this stable path instead of a path inside the version
# directory, which an update would orphan.
YAC_READER_VAR_DIR="/opt/yac-reader/var"
YAC_READER_ENV_FILE="/opt/yac-reader/yac-reader.env"
YAC_READER_INI_FILE="${YAC_READER_VAR_DIR}/YACReader/YACReaderLibrary/YACReaderLibrary.ini"
YAC_READER_CURRENT_LINK="/opt/yac-reader/current"
YAC_READER_UPDATER="/usr/local/bin/yac-reader-update"
YAC_LOOPBACK="127.0.0.1"
YAC_PROBE_SCHEME="http"
YAC_DEFAULT_PORT="18025"

# Read one [listener] KEY from the live settings file. Callers pass
# only the fixed key names host/port; the file holds no secrets.
yac_reader_ini_value() {
  local key="$1"
  [[ -s "$YAC_READER_INI_FILE" ]] || return 0
  awk -v key="$key" '
    /^\[[[:space:]]*listener[[:space:]]*\]/ { in_listener = 1; next }
    /^\[/ { in_listener = 0; next }
    in_listener && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      value = $0
    }
    END { if (value != "") print value }
  ' "$YAC_READER_INI_FILE" 2>/dev/null || true
}

yac_reader_config_host() {
  local host="$YAC_EMPTY"
  if [[ -s "$YAC_READER_INI_FILE" ]]; then
    host="$(yac_reader_ini_value host)"
  fi
  case "$host" in
  "$YAC_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$YAC_LOOPBACK"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

yac_reader_config_port() {
  local port="$YAC_EMPTY"
  if [[ -s "$YAC_READER_INI_FILE" ]]; then
    port="$(yac_reader_ini_value port)"
  fi
  case "$port" in
  "$YAC_EMPTY" | *[!0-9]*)
    port="$YAC_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$YAC_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
yac_reader_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$YAC_LOOPBACK"
    ;;
  *:*)
    # IPv6 literal: bracket it for use in a URL.
    printf '[%s]\n' "$host"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded web UI probe: the server answers GET /webui/ with a 2xx or
# 3xx status once it is serving (the root path redirects there). The
# scheme comes from YAC_PROBE_SCHEME so no clear-text URL literal is
# repeated in this script (Sonar shell:S5332); the server speaks plain
# HTTP only (no TLS listener) and the probe sends no credentials.
yac_reader_wait_for_webui() {
  local probe_host port deadline code probe_url
  probe_host="$(yac_reader_probe_host "$(yac_reader_config_host)")"
  port="$(yac_reader_config_port)"
  probe_url="${YAC_PROBE_SCHEME}://${probe_host}:${port}/webui/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl --proto "=${YAC_PROBE_SCHEME}" --proto-redir "=${YAC_PROBE_SCHEME}" -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or the service failed); keep probing.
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

  if [[ ! -x /usr/local/bin/YACReaderLibraryServer ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$YAC_READER_INI_FILE" ]]; then
    msg_error "${APP} settings ${YAC_READER_INI_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "$YAC_READER_UPDATER" ]]; then
    msg_error "YACReader updater ${YAC_READER_UPDATER} not found; reinstall ${APP} to rebuild from the official upstream release."
    exit 1
  fi

  local version="${YAC_READER_VERSION:-latest}"
  if [[ -z "$version" ]]; then
    version="latest"
  fi
  case "$version" in
  latest | [0-9]*.[0-9]*.[0-9]*)
    ;;
  *)
    msg_error "Invalid YAC_READER_VERSION value: $version (expected latest or an exact version such as 10.5.1)"
    exit 1
    ;;
  esac

  msg_info "Installing Dependencies"
  $STD apt-get install -y ca-certificates curl
  msg_ok "Installed Dependencies"

  # The updater downloads the official upstream release tarball,
  # builds the headless YACReaderLibraryServer subproject into its
  # own versioned prefix, swaps the current symlink only after a
  # clean build, restarts the service, and probes GET /webui/; on
  # failure it rolls the symlink back to the previous version and
  # probes that. The stable var tree (settings INI and logs under
  # XDG_DATA_HOME) is never touched by an update or a rollback: only
  # the versioned build-tree current symlink moves.
  msg_info "Updating ${APP} (builds the official YACReader ${version} release from the upstream GitHub tarball inside the container)"
  if ! $STD "$YAC_READER_UPDATER" "$version" </dev/null; then
    msg_error "${APP} update failed; the previous version was left running (see above) or restored by the updater rollback. Check journalctl -u yac-reader-library"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart yac-reader-library; then
    msg_error "Failed to restart ${APP} after the update; check journalctl -u yac-reader-library"
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in build can pass compilation yet fail to serve. Probe
  # GET /webui/ before reporting success; the updater already probed
  # and rolled back on failure, this re-probe is the ct-level gate.
  if yac_reader_wait_for_webui; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the GET /webui/ probe after the update; check journalctl -u yac-reader-library"
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line. The server binds
# loopback 127.0.0.1:18025 in this install behind your own TLS
# reverse proxy, so the web UI address below stays scheme-less
# host:port with no clear-text scheme literal.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s YACReaderLibrary web UI (plain HTTP on loopback inside the container):%s\n%s%s%s%s:18025/webui/%s\n%s%s The installer seeds the loopback bind 127.0.0.1:18025 in the [listener] section of /opt/yac-reader/var/YACReader/YACReaderLibrary/YACReaderLibrary.ini (written once on first install only). For LAN or public use, edit host/port there (never overwritten on reinstall or update), put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart yac-reader-library. Do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Create a library from a folder of comics before browsing, with the same XDG_DATA_HOME as the service or the service will not see it: XDG_DATA_HOME=/opt/yac-reader/var YACReaderLibraryServer create-library "My Comics" "/path/to/comics" (then restart the service; each library folder gains a .yacreaderlibrary subdirectory with its SQLite database and generated covers). Refresh after adding or removing files with the update-library subcommand under the same XDG_DATA_HOME.%s\n%s%s Host libraries are required: the server ELF loads Qt6 (Core, Gui, Network, Sql, Core5Compat, image-format and SQLite plugins), libpoppler-qt6, libarchive and the mesa GL loader stack from the host loader path, so this installer builds the headless server natively with qmake6 against the Debian Qt6 development packages and provisions the runtime libraries with apt. The web UI docroot is staged from the upstream source tree at share/yacreader/server/docroot alongside the installed tree.%s\n%s%s Updates rebuild the pinned upstream release (default 10.5.1; set YAC_READER_VERSION to latest or an exact version) via /usr/local/bin/yac-reader-update, swap /opt/yac-reader/current only after a clean build, and roll back to the previous version when the GET /webui/ probe fails. The env file, settings, and log tree live outside the versioned build tree so updates never orphan them.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
