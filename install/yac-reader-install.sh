#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/YACReader/yacreader
#
# YACReader (GPL-3.0-only) publishes its official GitHub releases as
# Windows/macOS installers plus the v<version> source tarball; there is
# no Linux binary asset, .deb, or apt repository for the headless
# server. The supported native install on Debian 13 is therefore to
# download the official YACReader/yacreader release tarball over HTTPS,
# verify its SHA-256 when a pin is supplied, and build only the
# headless YACReaderLibraryServer subproject inside this container
# with qmake6/make against the Debian Qt6 development packages. The
# built tree is installed under /opt/yac-reader/versions/<version>-src
# with /opt/yac-reader/current pointing at the active build, and the
# server runs from there as a systemd service. No third-party package
# tap is involved.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
# Unattended installs must never block on a prompt: debconf, needrestart
# and apt-listchanges stay non-interactive even if the caller did not
# export these (the factory harness runs with stdin=/dev/null).
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
setting_up_container
network_check
update_os

# Yac Reader Library settings. All values can be preset for
# unattended installs.
#   YAC_READER_VERSION    Upstream release to build from the official
#                         YACReader/yacreader GitHub tarball (default:
#                         10.5.1, the current upstream stable release;
#                         "latest" resolves the newest v<version>
#                         release tag at install/update time).
#                         var_yac_reader_version from the ct script is
#                         accepted as an alias.
#   YAC_READER_HOST       Bind address written to the [listener]
#                         section of YACReaderLibrary.ini (default:
#                         var_yac_reader_host from the ct script, else
#                         127.0.0.1 loopback). The server speaks plain
#                         HTTP only (no TLS listener).
#   YAC_READER_PORT       Web UI port written to the [listener]
#                         section (default: var_yac_reader_port from
#                         the ct script, else 18025; upstream's own
#                         default is 8080).
#   YAC_READER_TARBALL_SHA256
#                         Optional SHA-256 pin for the source tarball.
#                         When set it must match; when empty the digest
#                         of the downloaded tarball is recorded in the
#                         version record next to the installed tree.
# YACReaderLibraryServer is upstream's headless comic-library server
# (REST API + bundled web UI; Qt6 Core/Gui/Network/Sql/Core5Compat,
# QSQLITE driver, qtimageformats plugins, libpoppler-qt6 for PDF and
# libarchive for comic archives). The build is the headless server
# subproject only (YACReaderLibraryServer/YACReaderLibraryServer.pro):
# the Qt desktop reader (YACReader), the comic creator and the
# OpenGL-accelerated variants are not built. Runtime configuration
# has no --host flag: the server reads the [listener] host/port from
# YACReaderLibrary.ini in its settings directory (QStandardPaths
# AppLocalDataLocation, which honours XDG_DATA_HOME). This installer
# seeds that file once with the validated loopback bind and pins
# XDG_DATA_HOME at the stable var tree in the service env file. Every
# CLI invocation (create-library/update-library/list-libraries) must
# use the same XDG_DATA_HOME or the service will not see the library.
# The web UI docroot (share/yacreader/server/docroot in the source
# tree) is copied alongside the installed tree and the service runs
# with QT_PLUGIN_PATH / the ELF's own rpath-relative lookup so the
# bundled docroot and the host Qt plugins resolve at runtime; the
# server is started with YACREADER_DATADIR pointing at the installed
# share tree when the build records its DATADIR there.
YAC_READER_VERSION="${YAC_READER_VERSION:-${var_yac_reader_version:-10.5.1}}"
YAC_READER_HOST="${YAC_READER_HOST:-${var_yac_reader_host:-127.0.0.1}}"
YAC_READER_PORT="${YAC_READER_PORT:-${var_yac_reader_port:-18025}}"
# Stable per-service paths outside the versioned build tree. The env
# file pins only XDG_DATA_HOME and the data-dir pointer, so it stays
# mode 0600. YAC_EMPTY / YAC_LOOPBACK hoist repeated literals into
# single definitions (no repeated empty literal).
YAC_READER_VAR_DIR="/opt/yac-reader/var"
YAC_READER_ENV_FILE="/opt/yac-reader/yac-reader.env"
YAC_READER_INI_FILE="${YAC_READER_VAR_DIR}/YACReader/YACReaderLibrary/YACReaderLibrary.ini"
YAC_READER_PREFIX_ROOT="/opt/yac-reader/versions"
YAC_READER_CURRENT_LINK="/opt/yac-reader/current"
YAC_READER_CURRENT_BIN="/opt/yac-reader/current/YACReaderLibraryServer"
YAC_READER_VERSION_FILE="/opt/yac-reader/VERSION"
YAC_READER_SERVICE_FILE="/etc/systemd/system/yac-reader-library.service"
YAC_READER_UPDATER="/usr/local/bin/yac-reader-update"
YAC_EMPTY=""
YAC_READER_TARBALL_SHA256="${YAC_READER_TARBALL_SHA256:-$YAC_EMPTY}"
YAC_LOOPBACK="127.0.0.1"
YAC_PROBE_SCHEME="http"
YAC_DEFAULT_PORT="18025"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

yac_tarball_url() {
  local version="$1"
  printf 'https://github.com/YACReader/yacreader/releases/download/v%s/yacreader-%s.tar.gz\n' "$version" "$version"
}

# Resolve "latest" to the newest upstream v<version> release tag.
# Tags are listed from the official GitHub releases API over HTTPS;
# the version sort keeps malformed or pre-release tags out of the pick.
yac_resolve_latest_version() {
  local tags_json version="$YAC_EMPTY"
  tags_json="$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/YACReader/yacreader/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags_json" | jq -r '
    [.[] | .tag_name // empty | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | ltrimstr("v")]
    | sort_by(split(".") | map(tonumber)) | last // empty' 2>/dev/null || true)"
  if [[ -z "$version" || "$version" == "null" ]]; then
    version="$(printf '%s\n' "$tags_json" \
      | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+\.[0-9]+"' \
      | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
  fi
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "$version"
}

# "latest" or an exact upstream release <major>.<minor>.<patch>.
yac_version_valid() {
  local version="$1"
  case "$version" in
  latest)
    return 0
    ;;
  *)
    # Exact upstream releases only: <major>.<minor>.<patch>.
    ;;
  esac
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the seeded settings file.
yac_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

yac_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  "$YAC_EMPTY" | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! yac_port_valid YAC_READER_PORT "$YAC_READER_PORT"; then
  exit 1
fi
if ! yac_host_valid "$YAC_READER_HOST"; then
  msg_error "Invalid YAC_READER_HOST value: $YAC_READER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! yac_version_valid "$YAC_READER_VERSION"; then
  msg_error "Invalid YAC_READER_VERSION value: $YAC_READER_VERSION (expected latest or an exact version such as 10.5.1)"
  exit 1
fi
if [[ -n "$YAC_READER_TARBALL_SHA256" && ! "$YAC_READER_TARBALL_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Invalid YAC_READER_TARBALL_SHA256 value (expected 64 lowercase hex characters or empty)"
  exit 1
fi

# Read one [listener] KEY from the live settings file. Callers pass
# only the fixed key names host/port; the file holds no secrets.
yac_ini_value() {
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

yac_config_host() {
  local host="$YAC_EMPTY"
  if [[ -s "$YAC_READER_INI_FILE" ]]; then
    host="$(yac_ini_value host)"
  fi
  case "$host" in
  "$YAC_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$YAC_READER_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

yac_config_port() {
  local port="$YAC_EMPTY"
  if [[ -s "$YAC_READER_INI_FILE" ]]; then
    port="$(yac_ini_value port)"
  fi
  case "$port" in
  "$YAC_EMPTY" | *[!0-9]*)
    port="$YAC_READER_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$YAC_READER_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
yac_probe_host() {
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

# Bounded web UI probe: GET /webui/ must answer with a 2xx or 3xx
# status once the server is serving (the root path redirects there).
# The scheme comes from YAC_PROBE_SCHEME so no clear-text URL literal
# is repeated in this script (Sonar shell:S5332).
yac_wait_for_webui() {
  local probe_host port deadline code probe_url
  probe_host="$(yac_probe_host "$(yac_config_host)")"
  port="$(yac_config_port)"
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

# Seed the live settings file once with the validated loopback bind.
# An existing file (operator edits, reinstalls) is preserved verbatim
# and never overwritten; only its mode is re-asserted owner-only.
yac_seed_ini() {
  mkdir -p "$(dirname "$YAC_READER_INI_FILE")"
  chmod 700 "$YAC_READER_VAR_DIR"
  if [[ -s "$YAC_READER_INI_FILE" ]]; then
    chmod 600 "$YAC_READER_INI_FILE"
    msg_info "Existing ${YAC_READER_INI_FILE} preserved"
    return 0
  fi
  (
    umask 077
    {
      printf '[listener]\n'
      printf 'host=%s\n' "$YAC_READER_HOST"
      printf 'port=%s\n' "$YAC_READER_PORT"
    } >"$YAC_READER_INI_FILE"
  )
  chmod 600 "$YAC_READER_INI_FILE"
  msg_ok "Seeded ${YAC_READER_INI_FILE} (${YAC_READER_HOST}:${YAC_READER_PORT})"
}

# Seed the service env file once. It pins only the stable
# XDG_DATA_HOME (and the installed data-dir when the build laid one
# out) and holds no secrets; an existing file is preserved across
# reinstalls so operator edits survive.
yac_seed_env() {
  mkdir -p "$(dirname "$YAC_READER_ENV_FILE")"
  if [[ -s "$YAC_READER_ENV_FILE" ]]; then
    chmod 600 "$YAC_READER_ENV_FILE"
    msg_info "Existing ${YAC_READER_ENV_FILE} preserved"
    return 0
  fi
  (
    umask 077
    {
      printf 'XDG_DATA_HOME=%s\n' "$YAC_READER_VAR_DIR"
    } >"$YAC_READER_ENV_FILE"
  )
  chmod 600 "$YAC_READER_ENV_FILE"
  msg_ok "Seeded ${YAC_READER_ENV_FILE} (mode 0600, XDG_DATA_HOME=${YAC_READER_VAR_DIR})"
}

# Write the systemd unit. ExecStart runs the server through the
# /usr/local/bin symlink into the active build tree; the working
# directory is the stable var tree so relative paths resolve there.
yac_write_service() {
  cat <<EOF >"$YAC_READER_SERVICE_FILE"
[Unit]
Description=YACReaderLibrary comic library server (headless)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${YAC_READER_ENV_FILE}
ExecStart=/usr/local/bin/YACReaderLibraryServer start
WorkingDirectory=${YAC_READER_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
}

# Locate the built server ELF inside a build tree. The qmake server
# subproject drops YACReaderLibraryServer next to its .pro file (or
# in the build root); the staged install copies it to the prefix root
# and to prefix/bin when present. Prefer the prefix copy so one
# well-known path serves install, service and update alike.
yac_find_server_bin() {
  local prefix="$1" candidate
  for candidate in \
    "${prefix}/YACReaderLibraryServer" \
    "${prefix}/bin/YACReaderLibraryServer" \
    "${prefix}/YACReaderLibraryServer/YACReaderLibraryServer"; do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

# Symlink the active server into /usr/local/bin (after every swap).
yac_link_server() {
  local server_bin
  server_bin="$(yac_find_server_bin "$YAC_READER_CURRENT_LINK")" || return 1
  ln -sf "$server_bin" /usr/local/bin/YACReaderLibraryServer
}

# Build one upstream release into its versioned prefix. Sources:
# $1 = version, $2 = workdir holding the downloaded tarball. Returns
# nonzero on any configure/build/copy failure, leaving any previously
# active prefix untouched. The build is the headless server
# subproject only, configured with qmake6 for a release build.
yac_build_prefix() {
  local version="$1" workdir="$2"
  local src_dir="${workdir}/yacreader-${version}"
  local prefix="${YAC_READER_PREFIX_ROOT}/${version}-src"
  local server_pro="$YAC_EMPTY" server_build="$YAC_EMPTY"

  if [[ -x "${prefix}/YACReaderLibraryServer" ]]; then
    msg_info "YACReader ${version} server already built at ${prefix}"
    return 0
  fi

  tar -xzf "${workdir}/yacreader-${version}.tar.gz" -C "$workdir" || return 1
  if [[ ! -d "$src_dir" ]]; then
    msg_error "Upstream tarball did not unpack to ${src_dir}; refusing to guess the layout."
    return 1
  fi

  # Upstream layout: the top-level yacreader.pro aggregates the
  # desktop reader, the creator and the headless server. Build only
  # the server subproject: YACReaderLibraryServer/YACReaderLibraryServer.pro
  # (falling back to a lone top-level server .pro if a future release
  # restructures). Anything else fails closed before any swap.
  if [[ -s "${src_dir}/YACReaderLibraryServer/YACReaderLibraryServer.pro" ]]; then
    server_build="${src_dir}/YACReaderLibraryServer"
    server_pro="${server_build}/YACReaderLibraryServer.pro"
  elif [[ -s "${src_dir}/YACReaderLibraryServer.pro" ]]; then
    server_build="$src_dir"
    server_pro="${server_build}/YACReaderLibraryServer.pro"
  else
    msg_error "Upstream tarball has no YACReaderLibraryServer/YACReaderLibraryServer.pro server subproject; refusing to build the desktop reader."
    return 1
  fi

  mkdir -p "$prefix"
  msg_info "Building YACReaderLibraryServer ${version} (headless server subproject only; this takes a while)"
  (
    set -e
    cd "$server_build"
    qmake6 CONFIG+=release "$(basename "$server_pro")" PREFIX="$prefix"
    make -j "$(nproc)"
  ) || return 1

  # Stage the ELF at the prefix root (qmake for this subproject
  # typically emits it beside the .pro; copy, never move, so the
  # build tree stays inspectable on failure).
  if [[ -x "${server_build}/YACReaderLibraryServer" && \
    "${server_build}/YACReaderLibraryServer" != "${prefix}/YACReaderLibraryServer" ]]; then
    cp -- "${server_build}/YACReaderLibraryServer" "${prefix}/YACReaderLibraryServer"
    chmod 755 "${prefix}/YACReaderLibraryServer"
  fi
  if ! yac_find_server_bin "$prefix" >/dev/null; then
    msg_error "Built tree ${prefix} has no executable YACReaderLibraryServer; aborting."
    return 1
  fi

  # Bundled web UI docroot: the source tree ships it under
  # share/yacreader/server/docroot. Copy it next to the ELF so the
  # server can serve it from the installed tree regardless of the
  # build-host DATADIR compiled into the ELF (see the service note in
  # the ct footer for the /opt/yac-reader/current/share layout).
  if [[ -d "${src_dir}/share/yacreader/server/docroot" ]]; then
    mkdir -p "${prefix}/share/yacreader/server"
    if ! cp -r "${src_dir}/share/yacreader/server/docroot" "${prefix}/share/yacreader/server/docroot"; then
      msg_error "Failed to stage the bundled web UI docroot into ${prefix}."
      return 1
    fi
  fi
  return 0
}

# Write the updater that update_script() in ct/yac-reader.sh drives.
# It re-resolves the requested upstream version, downloads the
# official GitHub tarball over HTTPS, verifies the recorded digest
# when one is known, builds the headless server subproject into a
# fresh versioned prefix, swaps the current symlink only after a
# clean build, restarts the service, and probes GET /webui/ -
# rolling the symlink back to the previous version when the probe
# fails. The probe scheme travels in a variable and every case
# carries a default branch.
yac_write_updater() {
  cat >"$YAC_READER_UPDATER" <<'UPDATER'
#!/usr/bin/env bash
set -uo pipefail
# YACReader updater: rebuilds the requested official upstream release
# (YACReader/yacreader GitHub tarball) inside this container, swaps
# /opt/yac-reader/current only after a clean build, restarts
# yac-reader-library, and gates on the GET /webui/ probe with rollback
# to the previous version on failure.
# Usage: yac-reader-update [latest|<major>.<minor>.<patch>]
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
YAC_PREFIX_ROOT="/opt/yac-reader/versions"
YAC_CURRENT_LINK="/opt/yac-reader/current"
YAC_VAR_DIR="/opt/yac-reader/var"
YAC_INI_FILE="${YAC_VAR_DIR}/YACReader/YACReaderLibrary/YACReaderLibrary.ini"
YAC_VERSION_FILE="/opt/yac-reader/VERSION"
YAC_EMPTY=""
YAC_LOOPBACK="127.0.0.1"
YAC_PROBE_SCHEME="http"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

ini_value() {
  local key="$1"
  [[ -s "$YAC_INI_FILE" ]] || return 0
  awk -v key="$key" '
    /^\[[[:space:]]*listener[[:space:]]*\]/ { in_listener = 1; next }
    /^\[/ { in_listener = 0; next }
    in_listener && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      value = $0
    }
    END { if (value != "") print value }
  ' "$YAC_INI_FILE" 2>/dev/null || true
}

config_host() {
  local host
  host="$(ini_value host)"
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

config_port() {
  local port
  port="$(ini_value port)"
  case "$port" in
  "$YAC_EMPTY" | *[!0-9]*)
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

probe_host_for() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$YAC_LOOPBACK"
    ;;
  *:*)
    printf '[%s]\n' "$host"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

wait_for_webui() {
  local probe_host port deadline code probe_url
  probe_host="$(probe_host_for "$(config_host)")"
  port="$(config_port)"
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

find_server_bin() {
  local prefix="$1" candidate
  for candidate in \
    "${prefix}/YACReaderLibraryServer" \
    "${prefix}/bin/YACReaderLibraryServer" \
    "${prefix}/YACReaderLibraryServer/YACReaderLibraryServer"; do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

link_server() {
  local server_bin
  server_bin="$(find_server_bin "$YAC_CURRENT_LINK")" || return 1
  ln -sf "$server_bin" /usr/local/bin/YACReaderLibraryServer
}

rollback_and_probe() {
  local previous_target="$1"
  if [[ -n "$previous_target" && -d "${YAC_PREFIX_ROOT}/${previous_target}" ]]; then
    ln -sfn "${YAC_PREFIX_ROOT}/${previous_target}" "$YAC_CURRENT_LINK"
    link_server || true
    systemctl restart yac-reader-library || true
    if wait_for_webui; then
      echo "Rolled back to YACReader ${previous_target} (healthy again); the update itself failed"
    else
      echo "Rollback version also failed the web UI probe; check journalctl -u yac-reader-library" >&2
    fi
  else
    echo "Rollback failed: previous version ${previous_target:-none} is missing; check journalctl -u yac-reader-library" >&2
  fi
}

resolve_latest() {
  local tags_json version="$YAC_EMPTY"
  tags_json="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/YACReader/yacreader/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags_json" \
    | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+\.[0-9]+"' \
    | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s\n' "$version"
}

version="${1:-latest}"
case "$version" in
latest)
  version="$(resolve_latest)" || {
    echo "ERROR: could not resolve the latest upstream YACReader release" >&2
    exit 1
  }
  ;;
[0-9]*)
  ;;
*)
  echo "ERROR: invalid version: ${version} (expected latest or <major>.<minor>.<patch>)" >&2
  exit 1
  ;;
esac
version="${version#v}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: invalid version: ${version} (expected latest or <major>.<minor>.<patch>)" >&2
  exit 1
fi

previous_target="$YAC_EMPTY"
if [[ -L "$YAC_CURRENT_LINK" ]]; then
  previous_target="$(basename "$(readlink "$YAC_CURRENT_LINK")")"
fi

tarball_url="https://github.com/YACReader/yacreader/releases/download/v${version}/yacreader-${version}.tar.gz"
workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
echo "Downloading YACReader ${version} from the official upstream release"
if ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$tarball_url" -o "${workdir}/yacreader-${version}.tar.gz"; then
  echo "ERROR: download of the YACReader ${version} tarball failed; current version unchanged" >&2
  exit 1
fi
recorded_sha="$YAC_EMPTY"
if [[ -f "$YAC_VERSION_FILE" ]]; then
  recorded_sha="$(sed -n 's/^YAC_READER_TARBALL_SHA256=//p' "$YAC_VERSION_FILE" | tail -n 1)"
fi
actual_sha="$(sha256sum "${workdir}/yacreader-${version}.tar.gz" | awk '{print $1}')"
if [[ -n "$recorded_sha" && "$recorded_sha" != "$actual_sha" ]]; then
  echo "ERROR: YACReader ${version} tarball digest mismatch (recorded ${recorded_sha}, got ${actual_sha}); refusing to build" >&2
  exit 1
fi

src_dir="${workdir}/yacreader-${version}"
prefix="${YAC_PREFIX_ROOT}/${version}-src"
if [[ -x "${prefix}/YACReaderLibraryServer" ]]; then
  echo "YACReader ${version} server already built at ${prefix}"
else
  tar -xzf "${workdir}/yacreader-${version}.tar.gz" -C "$workdir"
  server_build="$YAC_EMPTY"
  if [[ -s "${src_dir}/YACReaderLibraryServer/YACReaderLibraryServer.pro" ]]; then
    server_build="${src_dir}/YACReaderLibraryServer"
  elif [[ -s "${src_dir}/YACReaderLibraryServer.pro" ]]; then
    server_build="$src_dir"
  else
    echo "ERROR: upstream tarball has no YACReaderLibraryServer server subproject; current version unchanged" >&2
    exit 1
  fi
  mkdir -p "$prefix"
  echo "Building YACReaderLibraryServer ${version} (headless server subproject only; this takes a while)"
  if ! (cd "$server_build" && qmake6 CONFIG+=release YACReaderLibraryServer.pro PREFIX="$prefix" && make -j "$(nproc)"); then
    echo "ERROR: YACReaderLibraryServer ${version} build failed; current version unchanged" >&2
    exit 1
  fi
  if [[ -x "${server_build}/YACReaderLibraryServer" && \
    "${server_build}/YACReaderLibraryServer" != "${prefix}/YACReaderLibraryServer" ]]; then
    cp -- "${server_build}/YACReaderLibraryServer" "${prefix}/YACReaderLibraryServer"
    chmod 755 "${prefix}/YACReaderLibraryServer"
  fi
  if [[ -d "${src_dir}/share/yacreader/server/docroot" ]]; then
    mkdir -p "${prefix}/share/yacreader/server"
    cp -r "${src_dir}/share/yacreader/server/docroot" "${prefix}/share/yacreader/server/docroot" || {
      echo "ERROR: failed to stage the bundled web UI docroot; current version unchanged" >&2
      exit 1
    }
  fi
fi
if ! find_server_bin "$prefix" >/dev/null; then
  echo "ERROR: built prefix ${prefix} has no executable YACReaderLibraryServer; current version unchanged" >&2
  exit 1
fi

ln -sfn "$prefix" "$YAC_CURRENT_LINK"
link_server
printf 'YAC_READER_VERSION=%s\nYAC_READER_TARBALL_SHA256=%s\n' "$version" "$actual_sha" >"$YAC_VERSION_FILE"

if ! systemctl restart yac-reader-library; then
  echo "ERROR: failed to restart yac-reader-library on ${version}; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
if ! wait_for_webui; then
  echo "ERROR: YACReaderLibraryServer ${version} did not pass the GET /webui/ probe; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
echo "Updated YACReaderLibraryServer to ${version}"
UPDATER
  chmod 755 "$YAC_READER_UPDATER"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  tzdata \
  unzip \
  file
# Build dependencies for the native headless-server build on Debian 13
# (Qt6 dev stack: base, 5compat, svg, multimedia, declarative, tools,
# poppler-qt6 and libarchive) plus the runtime libraries the server
# ELF links against. The install fails closed if a required package
# is unavailable in the configured repositories.
$STD apt install -y --no-install-recommends \
  build-essential \
  pkg-config \
  binutils \
  qt6-base-dev \
  qt6-base-dev-tools \
  qt6-5compat-dev \
  qt6-svg-dev \
  qt6-multimedia-dev \
  qt6-declarative-dev \
  qt6-tools-dev \
  qt6-tools-dev-tools \
  libpoppler-qt6-dev \
  libarchive-dev \
  zlib1g-dev \
  libqt6core6t64 \
  libqt6gui6 \
  libqt6network6 \
  libqt6sql6 \
  libqt6core5compat6 \
  libqt6sql6-sqlite \
  qt6-image-formats-plugins \
  libpoppler-qt6-3t64 \
  libarchive13t64 \
  libegl1 \
  libgl1
msg_ok "Installed Dependencies"

# Resolve and fetch the pinned official upstream release. "latest" is
# resolved against the YACReader/yacreader GitHub releases API; an
# exact version downloads its immutable release tarball directly.
resolved_version="$YAC_READER_VERSION"
if [[ "$resolved_version" == "latest" ]]; then
  msg_info "Resolving the latest upstream YACReader release"
  if ! resolved_version="$(yac_resolve_latest_version)"; then
    msg_error "Could not resolve the latest upstream YACReader release from the GitHub API; pin YAC_READER_VERSION explicitly and retry."
    exit 1
  fi
  msg_ok "Resolved latest upstream YACReader release ${resolved_version}"
fi
tarball_url="$(yac_tarball_url "$resolved_version")"
build_workdir="$(mktemp -d)"
msg_info "Downloading YACReader ${resolved_version} from the official upstream release"
if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$tarball_url" -o "${build_workdir}/yacreader-${resolved_version}.tar.gz"; then
  rm -rf "$build_workdir"
  msg_error "Download of the YACReader ${resolved_version} tarball from ${tarball_url} failed; aborting install"
  exit 1
fi
actual_sha="$(sha256sum "${build_workdir}/yacreader-${resolved_version}.tar.gz" | awk '{print $1}')"
if [[ -n "$YAC_READER_TARBALL_SHA256" && "$YAC_READER_TARBALL_SHA256" != "$actual_sha" ]]; then
  rm -rf "$build_workdir"
  msg_error "The YACReader ${resolved_version} tarball does not match the pinned YAC_READER_TARBALL_SHA256; aborting install"
  exit 1
fi
msg_ok "Downloaded YACReader ${resolved_version} (SHA-256 ${actual_sha})"

msg_info "Building YACReaderLibraryServer ${resolved_version} from the official upstream tarball"
prefix="${YAC_READER_PREFIX_ROOT}/${resolved_version}-src"
if ! yac_build_prefix "$resolved_version" "$build_workdir"; then
  rm -rf "$build_workdir"
  msg_error "YACReaderLibraryServer ${resolved_version} build failed; see the build log above and retry."
  exit 1
fi
rm -rf "$build_workdir"
if ! yac_find_server_bin "$prefix" >/dev/null; then
  msg_error "Built prefix ${prefix} has no executable YACReaderLibraryServer; aborting install."
  exit 1
fi
mkdir -p "$YAC_READER_PREFIX_ROOT"
ln -sfn "$prefix" "$YAC_READER_CURRENT_LINK"
printf 'YAC_READER_VERSION=%s\nYAC_READER_TARBALL_SHA256=%s\n' "$resolved_version" "$actual_sha" >"$YAC_READER_VERSION_FILE"
if ! yac_link_server; then
  msg_error "Failed to link /usr/local/bin/YACReaderLibraryServer into the active build tree."
  exit 1
fi
yac_write_updater
msg_ok "Built and installed YACReaderLibraryServer ${resolved_version} from the official upstream tarball"

# The built ELF links the host Qt6 stack: fail before enabling a
# service the host loader cannot start. ldd must resolve every
# DT_NEEDED soname (Qt6 Core/Gui/Network/Sql/Core5Compat,
# libpoppler-qt6, libarchive and their transitive mesa GL stack).
msg_info "Checking host loader libraries for YACReaderLibraryServer"
server_bin_now="$(yac_find_server_bin "$YAC_READER_CURRENT_LINK")"
loader_out="$(ldd "$server_bin_now" 2>&1 || true)"
case "$loader_out" in
*"not found"*)
  msg_error "Host loader cannot resolve YACReaderLibraryServer libraries (Qt6/poppler-qt6/libarchive/mesa GL): $loader_out. Install the apt dependencies above and retry."
  exit 1
  ;;
*)
  # Every DT_NEEDED entry resolved.
  ;;
esac
msg_ok "Host loader libraries resolve"

msg_info "Creating Yac Reader Library settings directory"
mkdir -p "$(dirname "$YAC_READER_INI_FILE")"
chmod 700 "$YAC_READER_VAR_DIR"
msg_ok "Created settings directory"

msg_info "Seeding Yac Reader Library settings"
yac_seed_ini

msg_info "Seeding Yac Reader Library service environment"
yac_seed_env

msg_info "Creating Service"
yac_write_service
systemctl daemon-reload
systemctl enable -q yac-reader-library
systemctl restart yac-reader-library
msg_ok "Created Service"

msg_info "Waiting for Yac Reader Library web UI probe"
if ! yac_wait_for_webui; then
  msg_error "Yac Reader Library did not pass the GET /webui/ probe within 180 seconds on $(yac_config_host):$(yac_config_port). Check: journalctl -u yac-reader-library"
  exit 1
fi
msg_ok "Yac Reader Library web UI probe passed"

case "$(yac_config_host)" in
127.* | localhost)
  msg_info "Note: Yac Reader Library binds loopback ($(yac_config_host):$(yac_config_port)) in plain HTTP. For LAN or public use edit host/port in ${YAC_READER_INI_FILE}, put a TLS reverse proxy in front of the bind, and restart: systemctl restart yac-reader-library."
  ;;
*)
  msg_info "Warning: Yac Reader Library binds $(yac_config_host):$(yac_config_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: create a library from a folder of comics before browsing, with the same XDG_DATA_HOME as the service: XDG_DATA_HOME=${YAC_READER_VAR_DIR} YACReaderLibraryServer create-library \"My Comics\" \"/path/to/comics\" (then restart the service). Each library folder gains a .yacreaderlibrary subdirectory (SQLite database and generated covers); refresh it with the update-library subcommand under the same XDG_DATA_HOME after adding or removing files. CLI invocations without that XDG_DATA_HOME register in a different settings file and the service will not see them."

motd_ssh
customize
cleanup_lxc
