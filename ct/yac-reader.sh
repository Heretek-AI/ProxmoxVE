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
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/yac-reader-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Yac Reader Library"
# would not survive lowercasing with every word intact). The tap package
# name stays yac-reader-library; only the script slug is shortened.
NSAPP="yac-reader"
var_install="${NSAPP}-install"
color
catch_errors

# The live settings file lives under the stable XDG_DATA_HOME var tree
# (outside the versioned tap keg). The [listener] host/port are read
# back from it for the probe, falling back to the tap formula loopback
# bind 127.0.0.1:18025 when unset or malformed.
YAC_READER_INI_FILE="/opt/yac-reader-library/var/YACReader/YACReaderLibrary/YACReaderLibrary.ini"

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
  local host
  host="$(yac_reader_ini_value host)"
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

yac_reader_config_port() {
  local port
  port="$(yac_reader_ini_value port)"
  case "$port" in
  '' | *[!0-9]*)
    port="18025"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18025"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
yac_reader_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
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
# 3xx status once it is serving (the formula caveat check; the root
# path redirects there). Any other result keeps the loop going until
# the deadline.
yac_reader_wait_for_webui() {
  local probe_host port deadline code probe_url
  probe_host="$(yac_reader_probe_host "$(yac_reader_config_host)")"
  port="$(yac_reader_config_port)"
  # The server speaks plain HTTP only (no TLS listener), so the probe
  # is plain HTTP to the configured bind and sends no credentials. The
  # loopback branch carries the explicit loopback URL; every other bind
  # stays scheme-less host:port (curl defaults to HTTP) with no
  # clear-text scheme literal on a non-loopback host. curl pins the
  # protocol to HTTP in both cases.
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/webui/"
    ;;
  *)
    probe_url="${probe_host}:${port}/webui/"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl --proto '=http' --proto-redir '=http' -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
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

  if [[ ! -L /opt/yac-reader-library/current && ! -x /opt/yac-reader-library/current/bin/YACReaderLibraryServer ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (yac-reader-library-latest / yac-reader-library-<version>,
  # never the repository-wide latest), so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE. The version is
  # pinned (10.5.1, from pkg/packages.json in homebrew-tap) rather than
  # "latest": the published manifest uses the per-package "releases"
  # schema (schema_version/package/latest/releases), which tap-pkg's
  # latest resolution (packages//artifacts[]) cannot resolve, so a
  # "latest" update would fail closed. Bump the pin here when the tap
  # publishes a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/yac-reader-library-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before
  current_before=$(readlink /opt/yac-reader-library/current 2>/dev/null || true)
  if ! tap_pkg_update yac-reader-library 10.5.1 "${TAP_ARCH:-linux-x86_64}"; then
    local current_after
    current_after=$(readlink /opt/yac-reader-library/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback yac-reader-library || msg_error "Rollback failed"
      ln -sf /opt/yac-reader-library/current/bin/YACReaderLibraryServer /usr/local/bin/YACReaderLibraryServer 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/yac-reader-library/current/bin/YACReaderLibraryServer /usr/local/bin/YACReaderLibraryServer
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart yac-reader-library; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback yac-reader-library; then
      ln -sf /opt/yac-reader-library/current/bin/YACReaderLibraryServer /usr/local/bin/YACReaderLibraryServer
      systemctl restart yac-reader-library || true
    else
      msg_error "Rollback failed; check journalctl -u yac-reader-library"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe GET /webui/ before reporting success; on failure roll
  # back, restart the previous version, and probe that too. The stable
  # var tree (settings INI and logs under XDG_DATA_HOME) is never
  # touched by an update or a rollback: only the versioned tap keg
  # current symlink moves.
  if yac_reader_wait_for_webui; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the GET /webui/ probe on the updated package; rolling back"
  if tap_pkg_rollback yac-reader-library; then
    ln -sf /opt/yac-reader-library/current/bin/YACReaderLibraryServer /usr/local/bin/YACReaderLibraryServer
    systemctl restart yac-reader-library || true
    if yac_reader_wait_for_webui; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the web UI probe; check journalctl -u yac-reader-library"
    fi
  else
    msg_error "Rollback failed; check journalctl -u yac-reader-library"
  fi
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single
# echo, so no empty string literal is repeated per line. The
# server binds loopback 127.0.0.1:18025 in this install behind
# your own TLS reverse proxy, so the web UI address below stays
# scheme-less host:port with no clear-text scheme literal.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s YACReaderLibrary web UI (plain HTTP on loopback inside the container):%s\n%s%s%s%s:18025/webui/%s\n%s%s The installer seeds the loopback bind 127.0.0.1:18025 in the [listener] section of /opt/yac-reader-library/var/YACReader/YACReaderLibrary/YACReaderLibrary.ini (the pristine tap sample, copied on first install only). For LAN or public use, edit host/port there (never overwritten on reinstall or update), put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart yac-reader-library. Do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Create a library from a folder of comics before browsing, with the same XDG_DATA_HOME as the service or the service will not see it: XDG_DATA_HOME=/opt/yac-reader-library/var YACReaderLibraryServer create-library "My Comics" "/path/to/comics" (then restart the service; each library folder gains a .yacreaderlibrary subdirectory with its SQLite database and generated covers). Refresh after adding or removing files with the update-library subcommand under the same XDG_DATA_HOME.%s\n%s%s Host libraries are required and are not bundled: the standalone ELF loads Qt6 (Core, Gui, Network, Sql, Core5Compat, image-format and SQLite plugins), libpoppler-qt6, libarchive and the mesa GL loader stack from the host loader path, so this installer provisions them with apt. The web UI docroot is served from the package share tree (the compiled-in DATADIR of the ELF is relocated to ./share by the standalone launcher).%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback yac-reader-library && systemctl restart yac-reader-library%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
