#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/philippe44/AirConnect

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# AirConnect settings. All values can be preset for unattended installs.
#   AIRCONNECT_VERSION       Upstream release tag to install
#                            (default: "latest", resolved dynamically from
#                            the official philippe44/AirConnect GitHub
#                            release; set AIRCONNECT_VERSION to pin an
#                            explicit tag such as v1.12.8, with or without
#                            the leading v). Upstream tags carry the v
#                            prefix, so the tag -- never a stripped bare
#                            version -- belongs in download URLs.
#   AIRCONNECT_BIND          Optional upstream -b interface name (up to 15
#                            chars) or IPv4 address other than 0.0.0.0
#                            (default: var_airconnect_bind, else empty so
#                            AirConnect selects an interface automatically)
#   AIRCONNECT_UPNP_PORT     Optional UPnP discovery port passed to
#                            airupnp as -b <bind>:<port>; must be above
#                            upstream's 49152 default and requires
#                            AIRCONNECT_BIND (default:
#                            var_airconnect_upnp_port, else upstream
#                            default 49152)
# AirConnect is a LAN discovery daemon, not a web application: it has
# no web UI, fixed management HTTP port, database or credentials (it
# does start a per-stream audio HTTP server on a dynamic port in the
# streaming range). Port 18108 is reserved in the registry metadata
# only and nothing binds it; the installer therefore writes two
# supervised systemd units (airupnp and aircast) and gates install on
# a bounded process probe for both daemons rather than a fake HTTP
# check. Discovery uses mDNS (UDP 5353), the UPnP socket at or above
# UDP 49152 and a dynamic RTSP/HTTP/RTP range per player; the
# container must sit directly on the media LAN with multicast intact.
# Binaries come straight from the official upstream
# philippe44/AirConnect GitHub releases. The release metadata
# (resolved through the GitHub API) is authoritative for the real
# tag and asset names/URLs, so the download never guesses a URL from
# a stripped version number; when the API is unreachable the
# installer falls back to constructing URLs from the full v-tag and
# the long-documented airupnp-linux-<arch> / aircast-linux-<arch>
# raw-executable names. A raw executable asset installs directly;
# when a release instead ships a .tar.gz/.zip archive, the bare
# executables are extracted from it. Release artifacts install under
# /opt/airconnect/versions/<tag>-<arch> with a stable "current"
# symlink; /usr/local/bin/airupnp and /usr/local/bin/aircast link
# into it. The editable XML configs live outside the versioned
# prefix under /opt/airconnect, are seeded once from a pristine
# sample when the release ships one (mode 0600, no credentials
# stored), and otherwise from built-in minimal defaults; both are
# preserved across reinstalls and updates.
AIRCONNECT_VERSION="${AIRCONNECT_VERSION:-latest}"
AIRCONNECT_BIND="${AIRCONNECT_BIND:-${var_airconnect_bind:-}}"
AIRCONNECT_UPNP_PORT="${AIRCONNECT_UPNP_PORT:-${var_airconnect_upnp_port:-}}"
AIRCONNECT_REPO="philippe44/AirConnect"
AIRCONNECT_API_RELEASES="https://api.github.com/repos/${AIRCONNECT_REPO}/releases"
AIRCONNECT_RELEASES_URL="https://github.com/${AIRCONNECT_REPO}/releases"
AIRCONNECT_DOWNLOAD_BASE="https://github.com/${AIRCONNECT_REPO}/releases/download"
AIRCONNECT_CONFIG_DIR="/opt/airconnect"
AIRCONNECT_AIRUPNP_CONFIG="${AIRCONNECT_CONFIG_DIR}/airupnp.xml"
AIRCONNECT_AIRCAST_CONFIG="${AIRCONNECT_CONFIG_DIR}/aircast.xml"
# Newest upstream tag verified against the live release API; only a
# fallback pin for when the API itself is unreachable at install time.
AIRCONNECT_FALLBACK_TAG="v1.12.8"
# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
AC_EMPTY=""

# HTTPS-only curl options shared by every download below.
AC_CURL=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30)

# Bind value for upstream -b: empty auto-selects; otherwise accept a
# dotted-quad IPv4 address (not 0.0.0.0; upstream rejects the wildcard)
# or a Linux interface name (letters/digits/._-, up to IFNAMSIZ-1 = 15,
# and containing at least one letter so dotted malformed addresses never
# pass as interface names).
airconnect_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  if [[ -z "$bind" ]]; then
    return 0
  fi
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    [[ "$bind" != "0.0.0.0" ]] && return 0
    return 1
  fi
  [[ "$bind" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]] && [[ "$bind" =~ [A-Za-z] ]]
}

airconnect_port_valid() {
  local name="$1" port="$2"
  if [[ -z "$port" ]]; then
    return 0
  fi
  case "$port" in
  *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

# Upstream release tag or "latest": digits/dots with an optional
# leading v and an optional -suffix, and no parent-directory tricks.
# Defined before its first use below.
airconnect_version_valid() {
  local version="$1"
  [[ "$version" == "latest" ]] && return 0
  [[ "$version" =~ ^v?[0-9]+(\.[0-9]+){1,2}(-[0-9A-Za-z.-]+)?$ ]] &&
    [[ "$version" != *".."* ]]
}

# Space-separated architecture aliases upstream may use in asset
# names for host token $1. The default branch passes the token
# through unchanged.
airconnect_arch_aliases() {
  case "$1" in
  x86_64)
    printf '%s\n' "x86_64 amd64 x64"
    ;;
  aarch64)
    printf '%s\n' "aarch64 arm64"
    ;;
  arm)
    printf '%s\n' "arm armv7l armv6l armhf armv7 armv6"
    ;;
  *)
    printf '%s\n' "$1"
    ;;
  esac
}

# Architecture token for this host, or nothing (return 1) when
# upstream publishes no Linux binary for it.
airconnect_arch_token() {
  case "$(uname -m)" in
  x86_64 | amd64)
    printf '%s\n' "x86_64"
    ;;
  aarch64 | arm64)
    printf '%s\n' "aarch64"
    ;;
  armv7l | armv6l | armhf)
    printf '%s\n' "arm"
    ;;
  *)
    return 1
    ;;
  esac
}

# Does lowercased asset name $1 carry an architecture matching host
# token $2? An arm64/aarch64 name never satisfies a 32-bit arm host
# (and a bare arm name never satisfies aarch64 beyond the explicit
# arm64 alias). The default branch passes names without a token.
airconnect_name_arch_matches() {
  local lname="$1" token="$2"
  case "$token" in
  x86_64)
    case "$lname" in
    *x86_64* | *amd64* | *x64*)
      return 0
      ;;
    *)
      return 1
      ;;
    esac
    ;;
  aarch64)
    case "$lname" in
    *aarch64* | *arm64*)
      return 0
      ;;
    *)
      return 1
      ;;
    esac
    ;;
  arm)
    case "$lname" in
    *arm64* | *aarch64*)
      return 1
      ;;
    *arm*)
      return 0
      ;;
    *)
      return 1
      ;;
    esac
    ;;
  *)
    return 0
    ;;
  esac
}

# Does lowercased asset name $1 carry any known architecture token?
airconnect_name_has_arch() {
  case "$1" in
  *x86_64* | *amd64* | *aarch64* | *arm64* | *armv7* | *armv6* | *armhf* | *arm* | *x64*)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

# Extract bare airupnp/aircast executables from a downloaded archive
# into $2. Supports tar archives (.tar.gz/.tgz/.tar.xz/.tar.zst) and
# .zip (unzip). The binaries may sit at the archive root or nested.
# Returns 1 when the extraction tooling is unavailable, the archive
# is unreadable, or either executable is still missing afterwards.
airconnect_extract_binaries() {
  local archive="$1" dest_dir="$2" work_dir
  work_dir="$(mktemp -d)" || return 1
  case "$archive" in
  *.zip)
    if ! command -v unzip >/dev/null 2>&1; then
      rm -rf "$work_dir"
      return 1
    fi
    if ! unzip -q -o "$archive" -d "$work_dir" >/dev/null 2>&1; then
      rm -rf "$work_dir"
      return 1
    fi
    ;;
  *)
    if ! tar -xf "$archive" -C "$work_dir" >/dev/null 2>&1; then
      rm -rf "$work_dir"
      return 1
    fi
    ;;
  esac
  find "$work_dir" -type f -name "airupnp" -exec install -m 0755 {} "${dest_dir}/airupnp" \; -quit 2>/dev/null || true
  find "$work_dir" -type f -name "aircast" -exec install -m 0755 {} "${dest_dir}/aircast" \; -quit 2>/dev/null || true
  rm -rf "$work_dir"
  [[ -x "${dest_dir}/airupnp" && -x "${dest_dir}/aircast" ]]
}

# Install one downloaded payload file as binary $2 in $3: a payload
# whose asset name is exactly the bare binary name is a raw native
# into $2. An asset without an archive suffix is a raw native
# executable and installs directly; an archive is extracted.
airconnect_install_payload() {
  local payload="$1" binary="$2" dest_dir="$3" asset_name
  asset_name="${payload##*/}"
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    airconnect_extract_binaries "$payload" "$dest_dir"
    ;;
  *)
    install -m 0755 "$payload" "${dest_dir}/${binary}"
    ;;
  esac
}

# Download one release asset by its API-provided https URL as binary
# $2 into $3. Raw executables (no archive suffix) install directly;
# archives are extracted for their bare executables.
airconnect_download_asset() {
  local url="$1" binary="$2" dest_dir="$3" asset_name payload
  asset_name="${url##*/}"
  payload="$(mktemp)" || return 1
  if ! curl -fsSL "${AC_CURL[@]}" --max-time 600 "$url" -o "$payload"; then
    rm -f "$payload"
    return 1
  fi
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    if airconnect_extract_binaries "$payload" "$dest_dir"; then
      rm -f "$payload"
      return 0
    fi
    ;;
  *)
    if install -m 0755 "$payload" "${dest_dir}/${binary}"; then
      rm -f "$payload"
      return 0
    fi
    ;;
  esac
  rm -f "$payload"
  return 1
}

# Fetch the release JSON for a requested version ("latest" or a pin
# with/without the v prefix) into $2 and print the resolved tag.
# The tag comes verbatim from the API response (jq .tag_name, never
# free-text scraping), so a pin without the v resolves to upstream's
# real v-tag and asset URLs copied from the JSON cannot 404 on a
# mangled tag. Prints nothing and returns 1 only when neither the
# requested form nor its counterpart resolves through the API.
airconnect_fetch_release() {
  local requested="$1" out_file="$2" tag alt try_tag json_file
  json_file="$(mktemp)" || return 1
  if [[ "$requested" == "latest" || -z "$requested" ]]; then
    if curl -fsSL "${AC_CURL[@]}" --max-time 120 \
      "${AIRCONNECT_API_RELEASES}/latest" | jq . >"$json_file" 2>/dev/null &&
      jq -e '.tag_name and .assets' "$json_file" >/dev/null 2>&1; then
      jq -r '.tag_name' "$json_file"
      cp "$json_file" "$out_file"
      rm -f "$json_file"
      return 0
    fi
    rm -f "$json_file"
    return 1
  fi
  tag="$requested"
  case "$tag" in
  v*)
    alt="${tag#v}"
    ;;
  *)
    alt="v${tag}"
    ;;
  esac
  for try_tag in "$tag" "$alt"; do
    if curl -fsSL "${AC_CURL[@]}" --max-time 120 \
      "${AIRCONNECT_API_RELEASES}/tags/${try_tag}" | jq . >"$json_file" 2>/dev/null &&
      jq -e '.tag_name and .assets' "$json_file" >/dev/null 2>&1; then
      jq -r '.tag_name' "$json_file"
      cp "$json_file" "$out_file"
      rm -f "$json_file"
      return 0
    fi
  done
  rm -f "$json_file"
  return 1
}

# Pick the browser_download_url of the release asset carrying binary
# $2 for host architecture token $3 from release JSON $1. Qualifying
# assets, in preference order: the bare binary name; a
# <binary>-linux-<arch> style raw executable whose architecture
# matches this host (a name with no architecture token is accepted
# only for the bare/linux-named forms); and a linux archive
# (.tar.gz/.tgz/.tar.xz/.tar.zst/.zip) carrying this host's
# architecture -- one archive ships both bridges, so both binaries
# resolve to the same archive URL. Prints the URL, or nothing.
airconnect_pick_asset() {
  local release_json="$1" binary="$2" token="$3"
  local line asset_name url lname tier1 tier2 tier3
  tier1="$AC_EMPTY"
  tier2="$AC_EMPTY"
  tier3="$AC_EMPTY"
  while IFS=$'\t' read -r asset_name url; do
    [[ -n "$asset_name" && -n "$url" ]] || continue
    lname="$(printf '%s' "$asset_name" | tr '[:upper:]' '[:lower:]')"
    case "$lname" in
    "$binary")
      if [[ -z "$tier1" ]]; then
        tier1="$url"
      fi
      ;;
    "${binary}-linux"* | "${binary}_linux"* | "${binary}"*-linux* | *"linux-${binary}"*)
      if [[ -z "$tier2" ]]; then
        if airconnect_name_has_arch "$lname"; then
          if airconnect_name_arch_matches "$lname" "$token"; then
            tier2="$url"
          fi
        else
          tier2="$url"
        fi
      fi
      ;;
    *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
      case "$lname" in
      *linux*)
        if [[ -z "$tier3" ]] && { airconnect_name_arch_matches "$lname" "$token" || ! airconnect_name_has_arch "$lname"; }; then
          tier3="$url"
        fi
        ;;
      *)
        ;;
      esac
      ;;
    *)
      ;;
    esac
  done < <(jq -r '.assets[] | "\(.name)\t\(.browser_download_url)"' "$release_json" 2>/dev/null || true)
  if [[ -n "$tier1" ]]; then
    printf '%s\n' "$tier1"
  elif [[ -n "$tier2" ]]; then
    printf '%s\n' "$tier2"
  else
    printf '%s\n' "$tier3"
  fi
}

# Try constructed upstream download URLs for binary $2 of tag $1
# (full tag first, then its bare counterpart) into $3. Covers the
# long-documented raw-executable names airupnp-linux-<alias> and
# aircast-linux-<alias> for every architecture alias of token $4, as
# raw executables, plus their .tar.gz/.zip archive forms. Used only
# when the release API could not supply an asset URL (for example
# an unauthenticated API rate limit), so a correct v-tag and a real
# asset name reach the server instead of a guessed bare-version URL.
airconnect_download_constructed() {
  local tag="$1" binary="$2" dest_dir="$3" token="$4"
  local bare try_tag alias asset url payload
  bare="${tag#v}"
  for try_tag in "$tag" "v${bare}"; do
    for alias in $(airconnect_arch_aliases "$token"); do
      for asset in "${binary}-linux-${alias}" "${binary}-linux-${alias}.tar.gz" "${binary}-linux-${alias}.zip"; do
        url="${AIRCONNECT_DOWNLOAD_BASE}/${try_tag}/${asset}"
        payload="$(mktemp)" || continue
        if curl -fsSL "${AC_CURL[@]}" --max-time 600 "$url" -o "$payload" 2>/dev/null; then
          if [[ "$asset" == "$binary"* ]] && airconnect_install_payload "$payload" "$binary" "$dest_dir"; then
            rm -f "$payload"
            return 0
          fi
        fi
        rm -f "$payload"
      done
    done
  done
  return 1
}

# Download both bridges for architecture token $3 of the release
# described by release JSON $2 / tag $1 into $4. API-provided asset
# URLs win; constructed URLs (full v-tag included) are the fallback.
# Returns 1 when either bridge cannot be obtained.
airconnect_download_binaries() {
  local tag="$1" release_json="$2" token="$3" dest_dir="$4"
  local upnp_url cast_url
  mkdir -p "$dest_dir" || return 1
  if [[ -s "$release_json" ]]; then
    upnp_url="$(airconnect_pick_asset "$release_json" airupnp "$token")"
    cast_url="$(airconnect_pick_asset "$release_json" aircast "$token")"
  fi
  if [[ -n "$upnp_url" && -n "$cast_url" ]]; then
    if [[ "$upnp_url" == "$cast_url" ]]; then
      airconnect_download_asset "$upnp_url" airupnp "$dest_dir" || return 1
      return 0
    fi
    airconnect_download_asset "$upnp_url" airupnp "$dest_dir" || return 1
    airconnect_download_asset "$cast_url" aircast "$dest_dir" || return 1
    return 0
  fi
  msg_warn "Release API supplied no usable AirConnect Linux ${token} asset URL; falling back to constructed upstream download URLs for tag ${tag}"
  airconnect_download_constructed "$tag" airupnp "$dest_dir" "$token" || return 1
  if [[ -x "${dest_dir}/aircast" ]]; then
    return 0
  fi
  airconnect_download_constructed "$tag" aircast "$dest_dir" "$token" || return 1
}

# Smoke-test a downloaded bridge binary without depending on any
# particular upstream flag: a runnable native binary either stays up
# until the timeout kills it (124) or exits cleanly on its own (0);
# a wrong-architecture or unloadable binary fails immediately
# (126/127 or a quick error exit).
airconnect_smoke_test() {
  local binary="$1" work_dir="$2" rc=0
  (cd "$work_dir" && timeout 3 "$binary" >/dev/null 2>&1) || rc=$?
  case "$rc" in
  0 | 124)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

if ! airconnect_bind_valid "$AIRCONNECT_BIND"; then
  msg_error "Invalid AIRCONNECT_BIND value: $AIRCONNECT_BIND (expected an interface name of 1-15 characters or an IPv4 address other than 0.0.0.0; leave empty for automatic selection)"
  exit 1
fi
if ! airconnect_port_valid AIRCONNECT_UPNP_PORT "$AIRCONNECT_UPNP_PORT"; then
  exit 1
fi
if [[ -n "$AIRCONNECT_UPNP_PORT" ]]; then
  if [[ -z "$AIRCONNECT_BIND" ]]; then
    msg_error "AIRCONNECT_UPNP_PORT requires AIRCONNECT_BIND (upstream takes the UPnP port as -b <interface|ip>:<port>)"
    exit 1
  fi
  if ((AIRCONNECT_UPNP_PORT <= 49152)); then
    msg_error "AIRCONNECT_UPNP_PORT must be above upstream's default 49152: $AIRCONNECT_UPNP_PORT"
    exit 1
  fi
fi
if ! airconnect_version_valid "$AIRCONNECT_VERSION"; then
  msg_error "Invalid AIRCONNECT_VERSION value: $AIRCONNECT_VERSION (expected 'latest' or a release tag such as v1.12.8)"
  exit 1
fi

# Build the validated upstream arguments once; every value passed here
# has already matched the strict bind/port allowlists above.
AIRCONNECT_AIRUPNP_EXEC_ARGS="-l 1000:2000 -k -Z -x ${AIRCONNECT_AIRUPNP_CONFIG}"
AIRCONNECT_AIRCAST_EXEC_ARGS="-k -Z -x ${AIRCONNECT_AIRCAST_CONFIG}"
if [[ -n "$AIRCONNECT_BIND" ]]; then
  AIRCONNECT_AIRCAST_EXEC_ARGS="-b ${AIRCONNECT_BIND} ${AIRCONNECT_AIRCAST_EXEC_ARGS}"
  if [[ -n "$AIRCONNECT_UPNP_PORT" ]]; then
    AIRCONNECT_AIRUPNP_EXEC_ARGS="-b ${AIRCONNECT_BIND}:${AIRCONNECT_UPNP_PORT} ${AIRCONNECT_AIRUPNP_EXEC_ARGS}"
  else
    AIRCONNECT_AIRUPNP_EXEC_ARGS="-b ${AIRCONNECT_BIND} ${AIRCONNECT_AIRUPNP_EXEC_ARGS}"
  fi
fi

# Seed one editable XML config from the packaged sample only when the
# destination is missing or empty. An existing config is preserved
# untouched (content and mode) so operator player names, enabled flags
# and latency/codec tuning survive reinstall and update. New files are
# created owner-only (0600) conservatively; no credentials are stored.
airconnect_seed_config() {
  local sample="$1" dest="$2"
  if [[ -s "$dest" ]]; then
    msg_info "Existing ${dest} preserved; not overwritten"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged sample config ${sample} is missing; cannot seed ${dest}"
    return 1
  fi
  mkdir -p "$(dirname -- "$dest")"
  (
    umask 077
    cp -- "$sample" "$dest"
  )
  chmod 600 "$dest"
  msg_ok "Seeded ${dest} from ${sample}"
}

# Seed one editable XML config from literal default content when the
# destination is missing or empty. Used only when the upstream release
# ships no packaged sample; existing files are preserved untouched.
airconnect_seed_default_config() {
  local dest="$1" content="$2"
  if [[ -s "$dest" ]]; then
    msg_info "Existing ${dest} preserved; not overwritten"
    return 0
  fi
  mkdir -p "$(dirname -- "$dest")"
  (
    umask 077
    printf '%s\n' "$content" >"$dest"
  )
  chmod 600 "$dest"
  msg_ok "Seeded ${dest} with the built-in default config"
}

# Return the MainPID of a bridge unit only when the unit is active and
# the process command line still names the expected upstream binary.
airconnect_service_pid() {
  local unit="$1" match="$2" pid
  pid="$AC_EMPTY"
  systemctl is-active --quiet "$unit" 2>/dev/null || return 1
  pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)"
  case "$pid" in
  *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit PID passes through; the range check below applies.
    ;;
  esac
  ((pid > 0)) || return 1
  [[ -r "/proc/${pid}/cmdline" ]] || return 1
  grep -aq "$match" "/proc/${pid}/cmdline" || return 1
  printf '%s\n' "$pid"
}

# Bounded process probe: both airupnp and aircast units must be active
# with the expected upstream binary on their command line and a stable
# MainPID across two polls, or the deadline expires. AirConnect is a LAN
# multicast daemon with no web UI or fixed management HTTP listener
# (reserved port 18108 binds nothing), so there is no management HTTP
# endpoint to probe.
airconnect_wait_for_running() {
  local deadline upnp_pid cast_pid seen_upnp seen_cast
  seen_upnp="$AC_EMPTY"
  seen_cast="$AC_EMPTY"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    upnp_pid="$(airconnect_service_pid airupnp airupnp || true)"
    cast_pid="$(airconnect_service_pid aircast aircast || true)"
    if [[ -n "$upnp_pid" && -n "$cast_pid" ]]; then
      if [[ "$upnp_pid" == "$seen_upnp" && "$cast_pid" == "$seen_cast" ]]; then
        return 0
      fi
      seen_upnp="$upnp_pid"
      seen_cast="$cast_pid"
    else
      seen_upnp="$AC_EMPTY"
      seen_cast="$AC_EMPTY"
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  unzip
msg_ok "Installed Dependencies"

AIRCONNECT_ARCH="$(airconnect_arch_token)" || {
  msg_error "No official upstream AirConnect Linux binary is published for architecture $(uname -m)"
  exit 1
}

msg_info "Resolving the AirConnect release to install"
AIRCONNECT_RELEASE_JSON="$(mktemp)" || {
  msg_error "Could not allocate a temporary file for the AirConnect release metadata"
  exit 1
}
AIRCONNECT_STAGE_DIR="$(mktemp -d)" || {
  msg_error "Could not allocate a staging directory for the AirConnect download"
  exit 1
}
trap 'rm -f "$AIRCONNECT_RELEASE_JSON"; rm -rf "$AIRCONNECT_STAGE_DIR"' EXIT
AIRCONNECT_RESOLVED_TAG="$(airconnect_fetch_release "$AIRCONNECT_VERSION" "$AIRCONNECT_RELEASE_JSON")" || AIRCONNECT_RESOLVED_TAG="$AC_EMPTY"
if [[ -z "$AIRCONNECT_RESOLVED_TAG" || "$AIRCONNECT_RESOLVED_TAG" == "null" ]]; then
  if [[ "$AIRCONNECT_VERSION" == "latest" ]]; then
    msg_warn "Release API unreachable for 'latest'; falling back to the verified upstream tag ${AIRCONNECT_FALLBACK_TAG} via constructed download URLs"
    AIRCONNECT_RESOLVED_TAG="$AIRCONNECT_FALLBACK_TAG"
    : >"$AIRCONNECT_RELEASE_JSON"
  else
    msg_error "Could not resolve the official upstream AirConnect release '${AIRCONNECT_VERSION}' from ${AIRCONNECT_API_RELEASES}; check the release at ${AIRCONNECT_RELEASES_URL} and retry."
    exit 1
  fi
fi
if ! airconnect_version_valid "$AIRCONNECT_RESOLVED_TAG"; then
  msg_error "Upstream AirConnect release tag '${AIRCONNECT_RESOLVED_TAG}' is not a plain version tag; refusing to build download URLs from it."
  exit 1
fi
msg_ok "Installing AirConnect ${AIRCONNECT_RESOLVED_TAG} (linux-${AIRCONNECT_ARCH}) from the official upstream release"

msg_info "Downloading the AirConnect ${AIRCONNECT_RESOLVED_TAG} Linux binaries"
mkdir -p "${AIRCONNECT_STAGE_DIR}/bin" "${AIRCONNECT_STAGE_DIR}/share/airconnect"
if ! airconnect_download_binaries "$AIRCONNECT_RESOLVED_TAG" "$AIRCONNECT_RELEASE_JSON" "$AIRCONNECT_ARCH" "${AIRCONNECT_STAGE_DIR}/bin"; then
  msg_error "Failed to download the official upstream AirConnect ${AIRCONNECT_RESOLVED_TAG} Linux binaries; check the release at ${AIRCONNECT_RELEASES_URL} and retry."
  exit 1
fi
if [[ ! -x "${AIRCONNECT_STAGE_DIR}/bin/airupnp" || ! -x "${AIRCONNECT_STAGE_DIR}/bin/aircast" ]]; then
  msg_error "Downloaded AirConnect payload is incomplete (airupnp/aircast missing or not executable); refusing to activate it."
  exit 1
fi
chmod +x "${AIRCONNECT_STAGE_DIR}/bin/airupnp" "${AIRCONNECT_STAGE_DIR}/bin/aircast"
# Smoke-test both binaries before activating anything: a binary that
# cannot even start must not replace a working install.
if ! airconnect_smoke_test "${AIRCONNECT_STAGE_DIR}/bin/airupnp" "${AIRCONNECT_STAGE_DIR}"; then
  msg_error "Downloaded airupnp binary failed its startup smoke test; refusing to activate it."
  exit 1
fi
if ! airconnect_smoke_test "${AIRCONNECT_STAGE_DIR}/bin/aircast" "${AIRCONNECT_STAGE_DIR}"; then
  msg_error "Downloaded aircast binary failed its startup smoke test; refusing to activate it."
  exit 1
fi
msg_ok "Downloaded and smoke-tested the AirConnect binaries"

# The upstream release may ship pristine sample XML configs alongside
# the binaries (airupnp.xml / aircast.xml); fetch them when present
# so they can seed the editable configs below. Sample URLs come from
# the release JSON too. A missing sample is not fatal: the built-in
# minimal defaults are used instead.
for _sample_name in airupnp aircast; do
  _sample_url="$(jq -r --arg n "${_sample_name}.xml" '.assets[] | select(.name == $n) | .browser_download_url' "$AIRCONNECT_RELEASE_JSON" 2>/dev/null | head -n 1 || true)"
  if [[ -n "$_sample_url" ]]; then
    curl -fsSL "${AC_CURL[@]}" --max-time 120 "$_sample_url" \
      -o "${AIRCONNECT_STAGE_DIR}/share/airconnect/${_sample_name}.xml" 2>/dev/null || \
      rm -f "${AIRCONNECT_STAGE_DIR}/share/airconnect/${_sample_name}.xml"
  fi
done
unset _sample_name _sample_url || true

msg_info "Installing AirConnect ${AIRCONNECT_RESOLVED_TAG} under ${AIRCONNECT_CONFIG_DIR}"
AIRCONNECT_VERSION_DIR="${AIRCONNECT_CONFIG_DIR}/versions/${AIRCONNECT_RESOLVED_TAG}-${AIRCONNECT_ARCH}"
mkdir -p "$(dirname -- "$AIRCONNECT_VERSION_DIR")"
rm -rf "$AIRCONNECT_VERSION_DIR"
cp -a "$AIRCONNECT_STAGE_DIR" "$AIRCONNECT_VERSION_DIR"
ln -sfn "$AIRCONNECT_VERSION_DIR" "${AIRCONNECT_CONFIG_DIR}/current"
ln -sf "${AIRCONNECT_CONFIG_DIR}/current/bin/airupnp" /usr/local/bin/airupnp
ln -sf "${AIRCONNECT_CONFIG_DIR}/current/bin/aircast" /usr/local/bin/aircast
AIRCONNECT_SAMPLE_DIR="${AIRCONNECT_CONFIG_DIR}/current/share/airconnect"
msg_ok "Installed AirConnect ($(airupnp --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding AirConnect configuration"
if [[ -s "${AIRCONNECT_SAMPLE_DIR}/airupnp.xml" ]]; then
  airconnect_seed_config "${AIRCONNECT_SAMPLE_DIR}/airupnp.xml" "$AIRCONNECT_AIRUPNP_CONFIG" || exit 1
else
  airconnect_seed_default_config "$AIRCONNECT_AIRUPNP_CONFIG" '<airupnp id="airupnp"><common id="common"><enabled>1</enabled></common></airupnp>' || exit 1
fi
if [[ -s "${AIRCONNECT_SAMPLE_DIR}/aircast.xml" ]]; then
  airconnect_seed_config "${AIRCONNECT_SAMPLE_DIR}/aircast.xml" "$AIRCONNECT_AIRCAST_CONFIG" || exit 1
else
  airconnect_seed_default_config "$AIRCONNECT_AIRCAST_CONFIG" '<aircast id="aircast"><common id="common"><enabled>1</enabled></common></aircast>' || exit 1
fi

msg_info "Creating Services"
cat <<EOF >/etc/systemd/system/airupnp.service
[Unit]
Description=AirConnect AirUPnP bridge (AirPlay to UPnP/Sonos players)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/airupnp ${AIRCONNECT_AIRUPNP_EXEC_ARGS}
WorkingDirectory=${AIRCONNECT_CONFIG_DIR}
Restart=on-failure
RestartSec=30
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/aircast.service
[Unit]
Description=AirConnect AirCast bridge (AirPlay to Chromecast players)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/aircast ${AIRCONNECT_AIRCAST_EXEC_ARGS}
WorkingDirectory=${AIRCONNECT_CONFIG_DIR}
Restart=on-failure
RestartSec=30
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q airupnp aircast
systemctl restart airupnp aircast
msg_ok "Created Services"

msg_info "Waiting for AirConnect process probe"
if ! airconnect_wait_for_running; then
  msg_error "AirConnect did not pass the process probe within 120 seconds (both airupnp and aircast active with a stable MainPID). AirConnect binds no fixed/management HTTP port (reserved port 18108 only), so there is no management HTTP probe; check journalctl -u airupnp -u aircast (several host loader libraries or an unreadable XML config can make the binaries exit at startup)."
  exit 1
fi
msg_ok "AirConnect process probe passed"
msg_info "Note: AirConnect has no web UI and no fixed management HTTP port (port 18108 is reserved only; per-stream audio HTTP ports are allocated dynamically with the RTP/RTSP range). Edit /opt/airconnect/airupnp.xml and /opt/airconnect/aircast.xml, then restart with: systemctl restart airupnp aircast. The container must stay on the same LAN segment as the players and AirPlay clients (mDNS UDP 5353 and UPnP/dynamic RTP ports; multicast or NAT in between hides players)."

motd_ssh
customize
cleanup_lxc
