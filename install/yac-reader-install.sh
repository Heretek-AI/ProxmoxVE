#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/YACReader/yacreader

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Yac Reader Library settings. All values can be preset for
# unattended installs.
#   YAC_READER_LIBRARY_VERSION  Tap package version (default: 10.5.1,
#                           the version pinned by the homebrew-tap
#                           formula and pkg/packages.json; "latest"
#                           resolves from the tap manifest)
#   TAP_ARCH                Tap package arch (default: linux-x86_64,
#                           the only arch the standalone pipeline publishes
#                           for this package)
#   TAP_RELEASE_BASE        Tap release base override (default: the
#                           per-package yac-reader-library-latest rolling
#                           release, or yac-reader-library-<version> when
#                           a version is pinned)
# YACReaderLibraryServer is upstream's headless comic-library server
# (REST API + bundled web UI; qtbase/libarchive/poppler backends per
# the tap formula). The standalone package is a self-locating
# bin/YACReaderLibraryServer launcher over the libexec ELF: the
# ELF's compiled-in DATADIR (the web UI docroot) is relocated to
# ./share, so the launcher cds to the package root for "start" and
# ./share/yacreader/server/docroot resolves from any working
# directory; every other subcommand keeps the caller's directory so
# relative library paths resolve as invoked. No Qt libraries are
# bundled: the host loader path must provide Qt6 (Core, Gui, Network,
# Sql, Core5Compat, the QSQLITE driver and image-format plugins),
# libpoppler-qt6, libarchive and the mesa GL loader stack, provisioned
# via apt below (the Debian equivalents of the formula runtime
# dependencies qtbase, qt5compat, qtimageformats, poppler-qt6,
# libarchive and mesa). Runtime configuration has no --host flag: the
# server reads the [listener] host/port from YACReaderLibrary.ini in
# its settings directory (QStandardPaths AppLocalDataLocation, which
# honours XDG_DATA_HOME). No brew post_install runs for the standalone
# package, so this installer copies the pristine tap sample
# (host=127.0.0.1, port=18025) into the stable var tree on first
# install only, exactly like the formula post_install, and pins
# XDG_DATA_HOME at that stable path in the service env file. Every
# CLI invocation (create-library/update-library/list-libraries) must
# use the same XDG_DATA_HOME or the service will not see the library.
YAC_READER_LIBRARY_VERSION="${YAC_READER_LIBRARY_VERSION:-10.5.1}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. It keeps the
# formula var/ layout (var/YACReader/YACReaderLibrary) under the tap
# package root while surviving current swaps: XDG_DATA_HOME in the
# env file pins this stable path instead of a path inside the
# version directory, which a tap update would orphan.
YAC_READER_LIBRARY_VAR_DIR="/opt/yac-reader-library/var"
YAC_READER_LIBRARY_ENV_FILE="/opt/yac-reader-library/yac-reader-library.env"
YAC_READER_INI_FILE="${YAC_READER_LIBRARY_VAR_DIR}/YACReader/YACReaderLibrary/YACReaderLibrary.ini"
YAC_READER_SAMPLE_INI="/opt/yac-reader-library/current/share/yac-reader-library/YACReaderLibrary.ini"

if [[ "$YAC_READER_LIBRARY_VERSION" != "latest" && (! "$YAC_READER_LIBRARY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$YAC_READER_LIBRARY_VERSION" == *".."*) ]]; then
  msg_error "Invalid YAC_READER_LIBRARY_VERSION value: $YAC_READER_LIBRARY_VERSION"
  exit 1
fi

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

# Bounded web UI probe: GET /webui/ must answer with a 2xx or 3xx
# status once the server is serving (the formula caveat check; the
# root path redirects there). Any other result keeps the loop going
# until the deadline.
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

msg_info "Installing Dependencies"
# Debian 13 (trixie) package names for the Qt6 runtime sonames the
# ELF needs: only some Qt6 packages carry the t64 suffix there, and
# the image-format plugins ship as qt6-image-formats-plugins.
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zstd \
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

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (yac-reader-library-latest / yac-reader-library-<version>,
# both with --latest=false), so the repository-wide
# releases/latest/download default in tap-pkg.func never resolves to
# this package. Point the helper at the per-package tag unless the
# operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$YAC_READER_LIBRARY_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/yac-reader-library-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/yac-reader-library-${YAC_READER_LIBRARY_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Yac Reader Library from the homebrew-tap standalone release"
if ! tap_pkg_install yac-reader-library "$YAC_READER_LIBRARY_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of yac-reader-library failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=yac-reader-library); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/yac-reader-library/current/bin/YACReaderLibraryServer ]]; then
  msg_error "Tap package activated but /opt/yac-reader-library/current/bin/YACReaderLibraryServer is missing or not executable."
  exit 1
fi
if [[ ! -x /opt/yac-reader-library/current/libexec/YACReaderLibraryServer ]]; then
  msg_error "Tap package activated but /opt/yac-reader-library/current/libexec/YACReaderLibraryServer (the server ELF behind the bin launcher) is missing or not executable."
  exit 1
fi
ln -sf /opt/yac-reader-library/current/bin/YACReaderLibraryServer /usr/local/bin/YACReaderLibraryServer
msg_ok "Installed Yac Reader Library from the tap ($(YACReaderLibraryServer --version 2>/dev/null || printf 'version probe failed'))"

# The standalone ELF bundles no Qt libraries: fail before enabling a
# service the host loader cannot start. ldd must resolve every
# DT_NEEDED soname (Qt6 Core/Gui/Network/Sql/Core5Compat,
# libpoppler-qt6, libarchive and their transitive mesa GL stack).
msg_info "Checking host loader libraries for YACReaderLibraryServer"
loader_out="$(ldd /opt/yac-reader-library/current/libexec/YACReaderLibraryServer 2>&1 || true)"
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
chmod 700 "$YAC_READER_LIBRARY_VAR_DIR"
msg_ok "Created settings directory"

msg_info "Seeding Yac Reader Library settings"
if [[ -e "$YAC_READER_INI_FILE" ]]; then
  # Never overwrite an edited live settings file (formula
  # post_install parity: the sample is copied on first install only).
  msg_info "Existing ${YAC_READER_INI_FILE} preserved"
else
  if [[ ! -s "$YAC_READER_SAMPLE_INI" ]]; then
    msg_error "Tap package activated but the pristine settings sample ${YAC_READER_SAMPLE_INI} is missing or empty; refusing to invent a settings file."
    exit 1
  fi
  cp "$YAC_READER_SAMPLE_INI" "$YAC_READER_INI_FILE"
  msg_ok "Seeded ${YAC_READER_INI_FILE} from the tap sample (loopback 127.0.0.1:18025)"
fi
chmod 600 "$YAC_READER_INI_FILE"

msg_info "Seeding Yac Reader Library service environment"
if [[ -s "$YAC_READER_LIBRARY_ENV_FILE" ]]; then
  # Preserve operator edits across reinstalls; the file pins only
  # the stable XDG_DATA_HOME and holds no secrets.
  msg_info "Existing ${YAC_READER_LIBRARY_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf 'XDG_DATA_HOME=%s\n' "$YAC_READER_LIBRARY_VAR_DIR"
    } >"$YAC_READER_LIBRARY_ENV_FILE"
  )
  msg_ok "Seeded ${YAC_READER_LIBRARY_ENV_FILE} (mode 0600, XDG_DATA_HOME=${YAC_READER_LIBRARY_VAR_DIR})"
fi
chmod 600 "$YAC_READER_LIBRARY_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/yac-reader-library.service
[Unit]
Description=YACReaderLibrary comic library server (headless)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${YAC_READER_LIBRARY_ENV_FILE}
ExecStart=/usr/local/bin/YACReaderLibraryServer start
WorkingDirectory=${YAC_READER_LIBRARY_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q yac-reader-library
systemctl restart yac-reader-library
msg_ok "Created Service"

msg_info "Waiting for Yac Reader Library web UI probe"
if ! yac_reader_wait_for_webui; then
  msg_error "Yac Reader Library did not pass the GET /webui/ probe within 120 seconds on $(yac_reader_config_host):$(yac_reader_config_port). Check: journalctl -u yac-reader-library"
  exit 1
fi
msg_ok "Yac Reader Library web UI probe passed"

case "$(yac_reader_config_host)" in
127.* | localhost)
  msg_info "Note: Yac Reader Library binds loopback ($(yac_reader_config_host):$(yac_reader_config_port)) in plain HTTP. For LAN or public use edit host/port in ${YAC_READER_INI_FILE}, put a TLS reverse proxy in front of the bind, and restart: systemctl restart yac-reader-library."
  ;;
*)
  msg_info "Warning: Yac Reader Library binds $(yac_reader_config_host):$(yac_reader_config_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: create a library from a folder of comics before browsing, with the same XDG_DATA_HOME as the service: XDG_DATA_HOME=${YAC_READER_LIBRARY_VAR_DIR} YACReaderLibraryServer create-library \"My Comics\" \"/path/to/comics\" (then restart the service). Each library folder gains a .yacreaderlibrary subdirectory (SQLite database and generated covers); refresh it with the update-library subcommand under the same XDG_DATA_HOME after adding or removing files. CLI invocations without that XDG_DATA_HOME register in a different settings file and the service will not see them."

motd_ssh
customize
cleanup_lxc
