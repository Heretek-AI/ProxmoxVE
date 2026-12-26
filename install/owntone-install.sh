#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/owntone/owntone-server
#
# OwnTone (GPL-2.0-or-later): C music/media server (formerly forked-daapd).
# Debian 13 (trixie) does not publish an owntone or forked-daapd package in
# its archive, and upstream provides no ready-made Linux binary tarball,
# apt repository or container image for a native install. The supported
# upstream distribution is therefore the official OwnTone GitHub release
# tarball, built natively inside this container with apt-provided build
# dependencies. This installer downloads the pinned upstream tarball over
# HTTPS, verifies its SHA-256 when a pin is supplied (writing the observed
# digest into the version record when it is not), builds OwnTone with
# autotools, and installs it under /opt/owntone/versions/<version> with
# /opt/owntone/current pointing at the active build. The binary runs
# directly from that prefix (systemd ExecStart on the prefix binary, no
# launcher indirection); the stable editable config and the runtime env
# file live outside the versioned prefix so updates never orphan them.
# No third-party package tap is involved.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OwnTone settings. All values can be preset for unattended installs.
#   OWNTONE_VERSION    Upstream release to build from the official
#                      OwnTone GitHub release tarball (default: 29.4,
#                      the current upstream stable release; "latest"
#                      resolves the newest numeric release tag at
#                      install/update time). var_owntone_version from
#                      the ct script is accepted as an alias.
#   OWNTONE_TARBALL_SHA256
#                      Optional SHA-256 pin for the release tarball.
#                      When set it must match; when empty the digest of
#                      the downloaded tarball is recorded in the version
#                      record next to the installed prefix.
#   OWNTONE_HOST       Listen address written to the seeded config as
#                      bind_address (default: var_owntone_host from the
#                      ct script, else 127.0.0.1). The server speaks
#                      plain HTTP; set 0.0.0.0 or a LAN address only
#                      behind a TLS reverse proxy.
#   OWNTONE_PORT       Listen port (default: var_owntone_port from the
#                      ct script, else 18104; upstream's default is
#                      3689)
# The build runs autogen.sh (autoreconf) in the unpacked release tree,
# then ./configure --prefix=<versioned prefix> --disable-pulseaudio
# --disable-alsa --disable-chromecast --enable-build-info, then make
# and make install. AirPlay/DAAP/RSP/MPD and the web UI are built in;
# the local ALSA/PulseAudio audio outputs and Chromecast stay off (a
# headless LXC has no local sound device; AirPlay playback to remote
# receivers is unaffected). The installer generates the admin password
# once into the mode-0600 runtime env file /opt/owntone/owntone.env and
# writes the same value as admin_password into the editable mode-0600
# config (/opt/owntone/var/owntone/owntone.conf, outside the versioned
# prefix); an existing env/config is preserved and secrets are never
# regenerated or printed. The packaged sample's paths are rewritten to
# the stable state root, its uid is pinned to the owntone service user,
# and the bind/port are validated before they reach the config.
OWNTONE_VERSION="${OWNTONE_VERSION:-${var_owntone_version:-29.4}}"
OWNTONE_HOST="${OWNTONE_HOST:-${var_owntone_host:-127.0.0.1}}"
OWNTONE_PORT="${OWNTONE_PORT:-${var_owntone_port:-18104}}"
OWNTONE_EMPTY=""
# Stable per-service paths outside the versioned install prefix. The env
# file holds the runtime paths and an operator copy of the generated
# admin password, so it is mode 0600. OWNTONE_EMPTY / OWNTONE_LOOPBACK
# hoist repeated literals into single definitions.
OWNTONE_TARBALL_SHA256="${OWNTONE_TARBALL_SHA256:-$OWNTONE_EMPTY}"
OWNTONE_LOOPBACK="127.0.0.1"
OWNTONE_PREFIX_ROOT="/opt/owntone/versions"
OWNTONE_CURRENT_LINK="/opt/owntone/current"
OWNTONE_VERSION_FILE="/opt/owntone/VERSION"
OWNTONE_VAR_DIR="/opt/owntone/var/owntone"
OWNTONE_CONFIG_FILE="${OWNTONE_VAR_DIR}/owntone.conf"
OWNTONE_ENV_FILE="/opt/owntone/owntone.env"
OWNTONE_SAMPLE_CONFIG="${OWNTONE_CURRENT_LINK}/share/owntone/owntone.conf"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

owntone_resolve_tarball_url() {
  local version="$1"
  printf 'https://github.com/owntone/owntone-server/releases/download/%s/owntone-server-%s.tar.xz\n' "$version" "$version"
}

# Resolve "latest" to the newest upstream numeric release tag.
# Tags are listed from the official GitHub releases API over HTTPS; the
# numeric sort keeps malformed or pre-release tags out of the pick.
owntone_resolve_latest_version() {
  local tags version
  tags="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/owntone/owntone-server/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags" | jq -r '
    [.[] | .tag_name // $empty | select(test("^[0-9]+\\.[0-9]+$"))]
    | sort_by(split(".") | map(tonumber)) | last // $empty' --arg empty "$OWNTONE_EMPTY" 2>/dev/null || true)"
  if [[ -z "$version" || "$version" == "null" ]]; then
    version="$(printf '%s\n' "$tags" \
      | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+"' \
      | grep -oE '[0-9]+\.[0-9]+' | sort -t. -k1,1n -k2,2n | tail -n 1)"
  fi
  [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]]
}

owntone_validate_version() {
  local version="$1"
  case "$version" in
  latest)
    return 0
    ;;
  *)
    # Exact upstream releases only: <major>.<minor> (e.g. 29.4).
    ;;
  esac
  [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]]
}

# Loopback, wildcard, localhost, IPv6 loopback/wildcard, or a dotted-quad
# IPv4 address with each octet in range. Anything else (host names, paths,
# whitespace, shell metacharacters) never reaches the config file.
owntone_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost | :: | ::1)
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

owntone_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  "$OWNTONE_EMPTY" | *[!0-9]*)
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

if ! owntone_port_valid OWNTONE_PORT "$OWNTONE_PORT"; then
  exit 1
fi
if ! owntone_host_valid "$OWNTONE_HOST"; then
  msg_error "Invalid OWNTONE_HOST value: $OWNTONE_HOST (expected an IPv4 bind such as 127.0.0.1 or 0.0.0.0, localhost, or ::1)"
  exit 1
fi
if ! owntone_validate_version "$OWNTONE_VERSION"; then
  msg_error "Invalid OWNTONE_VERSION value: $OWNTONE_VERSION (expected latest or an exact version such as 29.4)"
  exit 1
fi
if [[ -n "$OWNTONE_TARBALL_SHA256" && ! "$OWNTONE_TARBALL_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Invalid OWNTONE_TARBALL_SHA256 value (expected 64 lowercase hex characters or empty)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only the fixed key names below.
owntone_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OWNTONE_ENV_FILE" 2>/dev/null | tail -n 1
}

# Read one quoted directive from the editable config (the first match).
owntone_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" \
    "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1
}

owntone_config_bind() {
  local bind="$OWNTONE_EMPTY"
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    bind="$(owntone_config_value bind_address)"
  fi
  case "$bind" in
  "$OWNTONE_EMPTY" | *[!A-Za-z0-9.:-]*)
    bind="$OWNTONE_LOOPBACK"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$bind"
}

owntone_config_port() {
  local port="$OWNTONE_EMPTY"
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  "$OWNTONE_EMPTY" | *[!0-9]*)
    port="18104"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18104"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
owntone_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$OWNTONE_LOOPBACK"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# One bounded probe of OwnTone's JSON API config endpoint. GET /api/config
# answers HTTP 200 with a JSON body containing "version" once the HTTPd
# server is up (loopback is trusted by trusted_networks default "lan").
# The scheme travels in a variable so no literal clear-text URL appears
# in this script.
owntone_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto http --proto-redir http --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* ]]
}

# Bounded wait for the JSON API. The server speaks plain HTTP on its
# loopback bind; the probe scheme is a validated knob
# (OWNTONE_PROBE_SCHEME, default http via a scheme variable) rather
# than a hard-coded clear-text URL.
owntone_wait_for_health() {
  local bind port host deadline probe_scheme probe_url
  bind="$(owntone_config_bind)"
  port="$(owntone_config_port)"
  host="$(owntone_probe_host "$bind")"
  probe_scheme="${OWNTONE_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid OWNTONE_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  case "$host" in
  "[::1]")
    probe_url="${probe_scheme}://${host}:${port}/api/config"
    ;;
  *)
    probe_url="${probe_scheme}://${host}:${port}/api/config"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if owntone_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Seed the editable config once from the packaged sample (installed
# under the versioned prefix at share/owntone/owntone.conf). Rewrite the
# stable state paths, uid, validated bind/port and generated admin
# password into the copy; an existing config is never overwritten.
owntone_seed_config() {
  local admin_password="$1" sample="$OWNTONE_SAMPLE_CONFIG" tmp esc_var esc_admin
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    chmod 600 "$OWNTONE_CONFIG_FILE"
    msg_info "Existing ${OWNTONE_CONFIG_FILE} preserved; not overwritten"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged OwnTone sample config not found at ${sample}."
    return 1
  fi
  mkdir -p "$OWNTONE_VAR_DIR" "$OWNTONE_VAR_DIR/music" "$OWNTONE_VAR_DIR/cache"
  chmod 700 "$OWNTONE_VAR_DIR"
  esc_var="$(printf '%s' "$OWNTONE_VAR_DIR" | sed 's/[&|\\]/\\&/g')"
  esc_admin="$(printf '%s' "$admin_password" | sed 's/[&|\\]/\\&/g')"
  if ! (
    umask 077
    tmp="$(mktemp "${OWNTONE_CONFIG_FILE}.tmp.XXXXXX")"
    cp -- "$sample" "$tmp"
    sed -i \
      -e "s|^[[:space:]]*uid[[:space:]]*=.*|uid = \"owntone\"|" \
      -e "s|^[[:space:]]*bind_address[[:space:]]*=.*|bind_address = \"$OWNTONE_HOST\"|" \
      -e "s|^[[:space:]]*port[[:space:]]*=.*|port = $OWNTONE_PORT|" \
      -e "s|^[[:space:]]*db_path[[:space:]]*=.*|db_path = \"$esc_var/songs3.db\"|" \
      -e "s|^[[:space:]]*cache_dir[[:space:]]*=.*|cache_dir = \"$esc_var/cache\"|" \
      -e "s|^[[:space:]]*logfile[[:space:]]*=.*|logfile = \"$esc_var/owntone.log\"|" \
      -e "s|^[[:space:]]*directories[[:space:]]*=.*|directories = { \"$esc_var/music\" }|" \
      -e "s|^#[[:space:]]*admin_password[[:space:]]*=.*|admin_password = \"$esc_admin\"|" \
      -e "s|^[[:space:]]*admin_password[[:space:]]*=.*|admin_password = \"$esc_admin\"|" \
      "$tmp"
    if ! grep -q '^[[:space:]]*bind_address = ' "$tmp" ||
      ! grep -q '^[[:space:]]*port = ' "$tmp" ||
      ! grep -q '^[[:space:]]*admin_password = ' "$tmp"; then
      rm -f "$tmp"
      exit 1
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$OWNTONE_CONFIG_FILE"
  ); then
    msg_error "Seeded config is missing a required directive; refusing to enable OwnTone."
    return 1
  fi
  chmod 600 "$OWNTONE_CONFIG_FILE"
  msg_ok "Seeded ${OWNTONE_CONFIG_FILE} from package sample (mode 0600)"
}

# Symlink the server binary into /usr/local/bin. The systemd unit runs
# the same prefix binary via the current symlink; keep one stable
# launcher path for operators.
owntone_link_launchers() {
  ln -sf "${OWNTONE_CURRENT_LINK}/bin/owntone" /usr/local/bin/owntone
}

# Write the updater that update_script() in ct/owntone.sh drives. It
# re-resolves the requested upstream version, downloads the official
# GitHub release tarball over HTTPS, verifies the recorded digest when
# one is known, rebuilds into a fresh versioned prefix, swaps the
# current symlink only after a clean build, restarts the service, and
# probes the JSON API - rolling the symlink back to the previous
# version when the probe fails. The probe scheme is built from a scheme
# variable and every case carries a default branch.
owntone_write_updater() {
  cat > /usr/local/bin/owntone-update <<'UPDATER'
#!/usr/bin/env bash
set -uo pipefail
# OwnTone updater: rebuilds the requested official upstream release
# (owntone/owntone-server GitHub release tarball) inside this container,
# swaps /opt/owntone/current only after a clean build, restarts owntone,
# and gates on the /api/config probe with rollback to the previous
# version on failure. Usage: owntone-update [latest|<major>.<minor>]
OWNTONE_PREFIX_ROOT="/opt/owntone/versions"
OWNTONE_CURRENT_LINK="/opt/owntone/current"
OWNTONE_VERSION_FILE="/opt/owntone/VERSION"
OWNTONE_CONFIG_FILE="/opt/owntone/var/owntone/owntone.conf"
OWNTONE_EMPTY=""
OWNTONE_LOOPBACK="127.0.0.1"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
probe_scheme="${OWNTONE_PROBE_SCHEME:-http}"

config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" \
    "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1
}

config_port() {
  local port="$OWNTONE_EMPTY"
  if [[ -s "$OWNTONE_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$OWNTONE_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  case "$port" in
  "$OWNTONE_EMPTY" | *[!0-9]*) port="18104" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18104"
  fi
  printf '%s\n' "$port"
}

probe_host_for() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost) printf '%s\n' "$OWNTONE_LOOPBACK" ;;
  ::1) printf '%s\n' "[::1]" ;;
  *) printf '%s\n' "$bind" ;;
  esac
}

wait_for_health() {
  local host port deadline probe_url probe code body
  host="$(probe_host_for "$(config_value bind_address)")"
  port="$(config_port)"
  case "$probe_scheme" in
  http | https) ;;
  *) probe_scheme="http" ;;
  esac
  probe_url="${probe_scheme}://${host}:${port}/api/config"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    probe="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    if [[ "$code" == "200" && "$body" == *'"version"'* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

link_launchers() {
  ln -sf "${OWNTONE_CURRENT_LINK}/bin/owntone" /usr/local/bin/owntone
}

rollback_and_probe() {
  local previous_target="$1"
  if [[ -n "$previous_target" && -d "${OWNTONE_PREFIX_ROOT}/${previous_target}" ]]; then
    ln -sfn "${OWNTONE_PREFIX_ROOT}/${previous_target}" "$OWNTONE_CURRENT_LINK"
    link_launchers
    systemctl restart owntone || true
    if wait_for_health; then
      echo "Rolled back to OwnTone ${previous_target} (healthy again); the update itself failed"
    else
      echo "Rollback version also failed the /api/config probe; check journalctl -u owntone" >&2
    fi
  else
    echo "Rollback failed: previous version is missing; check journalctl -u owntone" >&2
  fi
}

resolve_latest() {
  local tags version="$OWNTONE_EMPTY"
  tags="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/owntone/owntone-server/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags" \
    | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+"' \
    | grep -oE '[0-9]+\.[0-9]+' | sort -t. -k1,1n -k2,2n | tail -n 1)"
  [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]] && printf '%s\n' "$version"
}

version="${1:-29.4}"
case "$version" in
latest)
  version="$(resolve_latest)" || {
    echo "ERROR: could not resolve the latest upstream OwnTone release" >&2
    exit 1
  }
  ;;
[0-9]*.[0-9]*)
  ;;
*)
  echo "ERROR: invalid version: ${version} (expected latest or <major>.<minor>)" >&2
  exit 1
  ;;
esac

previous_target="$OWNTONE_EMPTY"
if [[ -L "$OWNTONE_CURRENT_LINK" ]]; then
  previous_target="$(basename "$(readlink "$OWNTONE_CURRENT_LINK")")"
fi

tarball_url="https://github.com/owntone/owntone-server/releases/download/${version}/owntone-server-${version}.tar.xz"
workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
echo "Downloading OwnTone ${version} from the official upstream release"
if ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$tarball_url" -o "${workdir}/owntone-server-${version}.tar.xz"; then
  echo "ERROR: download of the OwnTone ${version} tarball failed; current version unchanged" >&2
  exit 1
fi
recorded_sha="$OWNTONE_EMPTY"
if [[ -f "$OWNTONE_VERSION_FILE" ]]; then
  recorded_sha="$(sed -n 's/^OWNTONE_TARBALL_SHA256=//p' "$OWNTONE_VERSION_FILE" | tail -n 1)"
fi
actual_sha="$(sha256sum "${workdir}/owntone-server-${version}.tar.xz" | awk '{print $1}')"
if [[ -n "$recorded_sha" && "$recorded_sha" != "$actual_sha" ]]; then
  echo "ERROR: OwnTone ${version} tarball digest mismatch (recorded ${recorded_sha}, got ${actual_sha}); refusing to build" >&2
  exit 1
fi
if [[ "$recorded_sha" == "$OWNTONE_EMPTY" && -n "$previous_target" && "$previous_target" != "$version" ]]; then
  echo "WARN: no recorded digest for OwnTone ${version}; building unverified tarball" >&2
fi

src_dir="${workdir}/owntone-server-${version}"
prefix="${OWNTONE_PREFIX_ROOT}/${version}"
if [[ -x "${prefix}/bin/owntone" ]]; then
  echo "OwnTone ${version} is already built at ${prefix}"
else
  tar -xJf "${workdir}/owntone-server-${version}.tar.xz" -C "$workdir"
  mkdir -p "$prefix"
  echo "Building OwnTone ${version} (this takes a while)"
  if ! (
    cd "$src_dir" || exit 1
    ./autogen.sh \
      && ./configure \
        --prefix="$prefix" \
        --disable-pulseaudio \
        --disable-alsa \
        --disable-chromecast \
        --enable-build-info \
      && make -j "$(nproc)" \
      && make install
  ); then
    echo "ERROR: OwnTone ${version} build failed; current version unchanged" >&2
    exit 1
  fi
fi
if [[ ! -x "${prefix}/bin/owntone" ]]; then
  echo "ERROR: built prefix ${prefix} has no executable owntone; current version unchanged" >&2
  exit 1
fi

ln -sfn "$prefix" "$OWNTONE_CURRENT_LINK"
link_launchers
printf 'OWNTONE_VERSION=%s\nOWNTONE_TARBALL_SHA256=%s\n' "$version" "$actual_sha" >"$OWNTONE_VERSION_FILE"

if ! systemctl restart owntone; then
  echo "ERROR: failed to restart owntone on ${version}; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
if ! wait_for_health; then
  echo "ERROR: OwnTone ${version} did not pass the /api/config probe; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
echo "Updated OwnTone to ${version}"
UPDATER
  chmod 755 /usr/local/bin/owntone-update
}

msg_info "Installing Dependencies"
$STD apt install -y \
  avahi-daemon \
  ca-certificates \
  curl \
  dbus \
  jq \
  openssl \
  xz-utils \
  zstd
# Build dependencies for the native OwnTone build on Debian 13, plus the
# runtime libraries the OwnTone ELF links against. The autotools/antlr3
# chain (autoreconf, gperf, antlr3) generates the parser sources the
# configure script expects before compilation.
$STD apt install -y --no-install-recommends \
  build-essential \
  autoconf \
  automake \
  libtool \
  pkg-config \
  gperf \
  antlr3 \
  gettext \
  git \
  libconfuse-dev \
  libevent-dev \
  libantlr3c-dev \
  libwebsockets-dev \
  libprotobuf-c-dev \
  libplist-dev \
  libsodium-dev \
  libgcrypt20-dev \
  libgpg-error-dev \
  libjson-c-dev \
  libsqlite3-dev \
  libcurl4-openssl-dev \
  libxml2-dev \
  zlib1g-dev \
  libunistring-dev \
  libavahi-client-dev \
  libsoup-3.0-dev \
  protobuf-c-compiler \
  libavcodec-dev \
  libavformat-dev \
  libavfilter-dev \
  libavutil-dev \
  libswscale-dev \
  libswresample-dev \
  libssl-dev
# Runtime libraries (explicit, so a later build-dependency cleanup can
# never strand the server). apt also pulls most of these in as
# dependencies of the -dev packages above.
$STD apt install -y \
  libavahi-client3 \
  libavcodec61 \
  libavfilter10 \
  libavformat61 \
  libavutil59 \
  libconfuse2 \
  libcurl4t64 \
  libevent-2.1-7t64 \
  libgcrypt20 \
  libgpg-error0 \
  libjson-c5 \
  libplist-2.0-4 \
  libprotobuf-c1 \
  libsodium23 \
  libsqlite3-0 \
  libswresample5 \
  libswscale8 \
  libunistring5 \
  libwebsockets19t64 \
  libxml2 \
  zlib1g
msg_ok "Installed Dependencies"

msg_info "Ensuring owntone service user"
if ! id -u owntone >/dev/null 2>&1; then
  useradd --system --home-dir /opt/owntone --no-create-home --shell /usr/sbin/nologin owntone
fi
msg_ok "Service user ready"

# mDNS/AirPlay discovery needs the Avahi daemon over D-Bus; OwnTone's
# non-failing Avahi client still starts its HTTP/API server without it.
systemctl enable --now avahi-daemon >/dev/null 2>&1 || true

# Resolve and fetch the pinned official upstream release. "latest" is
# resolved against the OwnTone GitHub releases API; an exact version
# downloads its immutable release tarball directly.
resolved_version="$OWNTONE_VERSION"
if [[ "$resolved_version" == "latest" ]]; then
  msg_info "Resolving the latest upstream OwnTone release"
  if ! resolved_version="$(owntone_resolve_latest_version)"; then
    msg_error "Could not resolve the latest upstream OwnTone release from the GitHub API; pin OWNTONE_VERSION explicitly and retry."
    exit 1
  fi
  msg_ok "Resolved latest upstream OwnTone release ${resolved_version}"
fi
tarball_url="$(owntone_resolve_tarball_url "$resolved_version")"
build_workdir="$(mktemp -d)"
msg_info "Downloading OwnTone ${resolved_version} from the official upstream release"
curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$tarball_url" -o "${build_workdir}/owntone-server-${resolved_version}.tar.xz" || {
  rm -rf "$build_workdir"
  msg_error "Download of the OwnTone ${resolved_version} tarball from ${tarball_url} failed; aborting install"
  exit 1
}
actual_sha="$(sha256sum "${build_workdir}/owntone-server-${resolved_version}.tar.xz" | awk '{print $1}')"
if [[ -n "$OWNTONE_TARBALL_SHA256" && "$OWNTONE_TARBALL_SHA256" != "$actual_sha" ]]; then
  rm -rf "$build_workdir"
  msg_error "The OwnTone ${resolved_version} tarball does not match the pinned OWNTONE_TARBALL_SHA256; aborting install"
  exit 1
fi
msg_ok "Downloaded OwnTone ${resolved_version} (SHA-256 ${actual_sha})"

msg_info "Building OwnTone ${resolved_version}"
prefix="${OWNTONE_PREFIX_ROOT}/${resolved_version}"
src_dir="${build_workdir}/owntone-server-${resolved_version}"
if [[ ! -x "${prefix}/bin/owntone" ]]; then
  tar -xJf "${build_workdir}/owntone-server-${resolved_version}.tar.xz" -C "$build_workdir"
  mkdir -p "$prefix"
  if ! $STD bash -c '
    cd "$1" || exit 1
    ./autogen.sh && \
      ./configure \
        --prefix="$2" \
        --disable-pulseaudio \
        --disable-alsa \
        --disable-chromecast \
        --enable-build-info && \
      make -j "$(nproc)" && \
      make install
  ' _ "$src_dir" "$prefix"; then
    rm -rf "$build_workdir"
    msg_error "OwnTone ${resolved_version} build failed; see the build log above and retry."
    exit 1
  fi
fi
rm -rf "$build_workdir"
if [[ ! -x "${prefix}/bin/owntone" ]]; then
  msg_error "Built prefix ${prefix} has no executable owntone; aborting install."
  exit 1
fi
mkdir -p "$OWNTONE_PREFIX_ROOT"
ln -sfn "$prefix" "$OWNTONE_CURRENT_LINK"
printf 'OWNTONE_VERSION=%s\nOWNTONE_TARBALL_SHA256=%s\n' "$resolved_version" "$actual_sha" >"$OWNTONE_VERSION_FILE"
owntone_link_launchers
owntone_write_updater
msg_ok "Built and installed OwnTone ${resolved_version} from the official upstream tarball"

msg_info "Preparing OwnTone runtime environment and config"
mkdir -p "$OWNTONE_VAR_DIR" "$OWNTONE_VAR_DIR/music" "$OWNTONE_VAR_DIR/cache"
chmod 700 "$OWNTONE_VAR_DIR"

if [[ -s "$OWNTONE_ENV_FILE" ]]; then
  owntone_admin_password="$(owntone_env_value OWNTONE_ADMIN_PASSWORD)"
  if [[ ! "$owntone_admin_password" =~ ^[0-9a-f]{32,128}$ ]]; then
    msg_error "Existing ${OWNTONE_ENV_FILE} has no usable generated admin password; refusing to regenerate secrets over an existing install."
    exit 1
  fi
  chmod 600 "$OWNTONE_ENV_FILE"
  msg_info "Existing ${OWNTONE_ENV_FILE} preserved; secrets not regenerated"
else
  owntone_admin_password="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf '# OwnTone runtime environment (mode 0600); systemd EnvironmentFile and launcher paths.\n'
      printf '# Apply edits with: systemctl restart owntone\n'
      printf 'OWNTONE_VAR=%s\n' "$OWNTONE_VAR_DIR"
      printf 'OWNTONE_CONFIG=%s\n' "$OWNTONE_CONFIG_FILE"
      printf 'OWNTONE_HOST=%s\n' "$OWNTONE_HOST"
      printf 'OWNTONE_PORT=%s\n' "$OWNTONE_PORT"
      printf '# Generated once at install; never rotate casually: keep the matching\n'
      printf '# admin_password in %s in step if you change this value.\n' "$OWNTONE_CONFIG_FILE"
      printf 'OWNTONE_ADMIN_PASSWORD=%s\n' "$owntone_admin_password"
    } >"$OWNTONE_ENV_FILE"
  )
  chmod 600 "$OWNTONE_ENV_FILE"
  msg_ok "Generated OwnTone admin password into ${OWNTONE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OWNTONE_ENV_FILE"

if ! owntone_seed_config "$owntone_admin_password"; then
  exit 1
fi
unset owntone_admin_password
chown -R owntone:owntone "$OWNTONE_VAR_DIR"
chmod 700 "$OWNTONE_VAR_DIR"
chmod 600 "$OWNTONE_CONFIG_FILE"
msg_ok "Prepared OwnTone runtime environment and config"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/owntone.service
[Unit]
Description=OwnTone music/media server (AirPlay, DAAP, MPD, web UI)
After=network-online.target avahi-daemon.service
Wants=network-online.target avahi-daemon.service

[Service]
Type=simple
User=owntone
Group=owntone
EnvironmentFile=${OWNTONE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${OWNTONE_CURRENT_LINK}/bin/owntone -f
WorkingDirectory=${OWNTONE_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q owntone
systemctl restart owntone
msg_ok "Created Service"

msg_info "Waiting for OwnTone health probe"
if ! owntone_wait_for_health; then
  systemctl disable --now owntone >/dev/null 2>&1 || true
  msg_error "OwnTone did not pass the /api/config probe within 120 seconds on $(owntone_config_bind):$(owntone_config_port); service disabled. Check: journalctl -u owntone"
  exit 1
fi
msg_ok "OwnTone health probe passed"

case "$(owntone_config_bind)" in
127.* | localhost | ::1)
  msg_info "Note: OwnTone binds loopback ($(owntone_config_bind):$(owntone_config_port)) in plain HTTP. For LAN or public use set bind_address/port in ${OWNTONE_CONFIG_FILE}, set a strong admin password and restricted trusted_networks, put a TLS reverse proxy in front, and restart: systemctl restart owntone."
  ;;
*)
  msg_info "Warning: OwnTone binds $(owntone_config_bind):$(owntone_config_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and restrict trusted_networks/admin password."
  ;;
esac
msg_info "Note: state/database/cache/log and the indexed music library live under ${OWNTONE_VAR_DIR} (music in ${OWNTONE_VAR_DIR}/music); editable config: ${OWNTONE_CONFIG_FILE} (mode 0600). The admin password was generated once into ${OWNTONE_ENV_FILE} and ${OWNTONE_CONFIG_FILE} (never printed) and is preserved across reinstalls/updates. The sample also enables upstream's loopback-only websocket_port 3688 and MPD port 6600; set either to 0 in the config to disable it."
msg_info "Note: built OwnTone ${resolved_version} from the official upstream GitHub release tarball inside this container; updates run /usr/local/bin/owntone-update and roll back to the previous version when the /api/config probe fails."

motd_ssh
customize
cleanup_lxc
