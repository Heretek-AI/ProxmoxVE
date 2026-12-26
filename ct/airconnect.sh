#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/philippe44/AirConnect

APP="AirConnect"
var_tags="${var_tags:-media;airplay;upnp;chromecast;audio}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# AirConnect has no web UI and no fixed management HTTP port (dynamic
# audio HTTP ports are part of the streaming range): port 18108 is
# reserved in the registry metadata only and nothing binds it.
# Optional upstream network overrides: var_airconnect_bind selects
# the interface name or IPv4 address for upstream -b (empty lets
# AirConnect pick), and var_airconnect_upnp_port selects the UPnP
# discovery port above upstream's 49152 default (requires
# var_airconnect_bind). var_airconnect_version optionally pins the
# upstream release tag to install/update to (default: empty, resolved
# to the latest official philippe44/AirConnect release; a leading v
# is optional).
export var_airconnect_bind="${var_airconnect_bind:-}"
export var_airconnect_upnp_port="${var_airconnect_upnp_port:-}"
export var_airconnect_version="${var_airconnect_version:-}"
export AIRCONNECT_VERSION="${AIRCONNECT_VERSION:-${var_airconnect_version:-}}"

header_info "$APP"
variables
# Guarantee the slug matches install/airconnect-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="airconnect"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable configs outside the versioned install prefix (mirrors
# the upstream etc/airconnect layout, but survives current swaps).
AIRCONNECT_CONFIG_DIR="/opt/airconnect"
AIRCONNECT_AIRUPNP_CONFIG="${AIRCONNECT_CONFIG_DIR}/airupnp.xml"
AIRCONNECT_AIRCAST_CONFIG="${AIRCONNECT_CONFIG_DIR}/aircast.xml"
AIRCONNECT_REPO="philippe44/AirConnect"
AIRCONNECT_API_RELEASES="https://api.github.com/repos/${AIRCONNECT_REPO}/releases"
AIRCONNECT_RELEASES_URL="https://github.com/${AIRCONNECT_REPO}/releases"
AIRCONNECT_DOWNLOAD_BASE="https://github.com/${AIRCONNECT_REPO}/releases/download"
# Newest upstream tag verified against the live release API; only a
# fallback pin for when the API itself is unreachable at update time.
AIRCONNECT_FALLBACK_TAG="v1.12.8"
# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
AC_EMPTY=""

# HTTPS-only curl options shared by every download below.
AC_CURL=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30)

# Upstream release tag or "latest": digits/dots with an optional
# leading v and an optional -suffix, and no parent-directory tricks.
# Defined before its first use below.
airconnect_version_valid() {
  local version="$1"
  [[ "$version" == "latest" ]] && return 0
  [[ "$version" =~ ^v?[0-9]+(\.[0-9]+){1,2}(-[0-9A-Za-z.-]+)?$ ]] &&
    [[ "$version" != *".."* ]]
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

# Does lowercased asset name $1 carry an architecture matching host
# token $2? An arm64/aarch64 name never satisfies a 32-bit arm host.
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
# into $2. Supports tar archives and .zip (unzip). Returns 1 when
# either executable is still missing afterwards.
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
# executable and installs directly; anything else is an archive.
airconnect_install_payload() {
  local payload="$1" binary="$2" dest_dir="$3" asset_name
  asset_name="${payload##*/}"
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

# Fetch the release JSON for a requested version ("latest", empty, or
# a pin with/without the v prefix) into $2 and print the resolved
# tag. The tag comes verbatim from the API response (jq .tag_name),
# so a pin without the v resolves to upstream's real v-tag and asset
# URLs copied from the JSON cannot 404 on a mangled tag.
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
# $2 for host architecture token $3 from release JSON $1, using the
# same preference tiers as the installer (bare name, then raw
# linux/arch-matched executable, then linux archive). Prints the
# URL, or nothing.
airconnect_pick_asset() {
  local release_json="$1" binary="$2" token="$3"
  local asset_name url lname tier1 tier2 tier3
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
# (full tag first, then its bare counterpart) into $3. Used only
# when the release API could not supply an asset URL.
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

# Download both bridges for architecture token $3 of tag $1 (release
# JSON $2) into $4. API URLs win; constructed URLs are the fallback.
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
# until the timeout kills it (124) or exits cleanly (0); a
# wrong-architecture or unloadable binary fails immediately.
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

# Return the MainPID of a bridge unit only when the unit is active and
# the process command line still names the expected upstream binary.
# AirConnect binds no fixed HTTP/DNS/TCP management port, so the probe
# below checks both supervised daemons instead of faking an endpoint.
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
# MainPID across two polls, or the deadline expires. AirConnect is a
# LAN multicast daemon with no web UI or fixed management HTTP
# listener (reserved port 18108 binds nothing), so there is no
# management HTTP endpoint to probe.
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

# Roll back to the previously installed version: repoint "current" at
# the recorded previous target, restore both launcher symlinks,
# restart the services and probe the previous version. Used only
# after this update actually changed current or failed to
# restart/probe the new version; the caller records the previous
# target before activating.
airconnect_rollback_and_probe() {
  local previous_target="$1"
  if [[ -n "$previous_target" && -x "${previous_target}/bin/airupnp" && -x "${previous_target}/bin/aircast" ]]; then
    ln -sfn "$previous_target" "${AIRCONNECT_CONFIG_DIR}/current"
    ln -sf "${AIRCONNECT_CONFIG_DIR}/current/bin/airupnp" /usr/local/bin/airupnp
    ln -sf "${AIRCONNECT_CONFIG_DIR}/current/bin/aircast" /usr/local/bin/aircast
    systemctl restart airupnp aircast || true
    if airconnect_wait_for_running; then
      msg_error "Rolled back to the previous ${APP} version (running again); the update itself failed"
    else
      msg_error "Rollback version also failed the process probe; check journalctl -u airupnp -u aircast"
    fi
  else
    msg_error "Rollback failed: no previous ${APP} version is recorded; check journalctl -u airupnp -u aircast"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "${AIRCONNECT_CONFIG_DIR}/current" && ! -x "${AIRCONNECT_CONFIG_DIR}/current/bin/airupnp" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x "${AIRCONNECT_CONFIG_DIR}/current/bin/aircast" ]]; then
    msg_error "${APP} installation is incomplete (missing ${AIRCONNECT_CONFIG_DIR}/current/bin/aircast); reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$AIRCONNECT_AIRUPNP_CONFIG" || ! -s "$AIRCONNECT_AIRCAST_CONFIG" ]]; then
    msg_error "AirConnect config files are missing under ${AIRCONNECT_CONFIG_DIR}; reinstall ${APP}."
    exit 1
  fi

  msg_info "Installing Dependencies"
  $STD apt-get install -y ca-certificates curl jq unzip
  msg_ok "Installed Dependencies"

  local arch tag release_json stage_dir version_dir current_before previous_target sample_name sample_url
  arch="$(airconnect_arch_token)" || {
    msg_error "No official upstream AirConnect Linux binary is published for architecture $(uname -m)"
    exit 1
  }
  release_json="$(mktemp)" || {
    msg_error "Could not allocate a temporary file for the AirConnect release metadata"
    exit 1
  }
  stage_dir="$(mktemp -d)" || {
    msg_error "Could not allocate a staging directory for the AirConnect download"
    rm -f "$release_json"
    exit 1
  }
  trap 'rm -f "$release_json"; rm -rf "$stage_dir"' EXIT
  tag="$(airconnect_fetch_release "${AIRCONNECT_VERSION:-latest}" "$release_json")" || tag="$AC_EMPTY"
  if [[ -z "$tag" || "$tag" == "null" ]]; then
    if [[ -z "${AIRCONNECT_VERSION:-}" || "${AIRCONNECT_VERSION}" == "latest" ]]; then
      msg_warn "Release API unreachable for 'latest'; falling back to the verified upstream tag ${AIRCONNECT_FALLBACK_TAG} via constructed download URLs"
      tag="$AIRCONNECT_FALLBACK_TAG"
      : >"$release_json"
    else
      msg_error "Could not resolve the official upstream AirConnect release '${AIRCONNECT_VERSION}' from ${AIRCONNECT_API_RELEASES}; check the release at ${AIRCONNECT_RELEASES_URL} and retry."
      exit 1
    fi
  fi
  if ! airconnect_version_valid "$tag"; then
    msg_error "Upstream AirConnect release tag '${tag}' is not a plain version tag; refusing to build download URLs from it."
    exit 1
  fi
  version_dir="${AIRCONNECT_CONFIG_DIR}/versions/${tag}-${arch}"
  if [[ "$(readlink "${AIRCONNECT_CONFIG_DIR}/current" 2>/dev/null || true)" == "$version_dir" ]]; then
    msg_ok "${APP} is already at ${tag}"
    exit 0
  fi

  msg_info "Updating ${APP} to ${tag} from the official upstream release"
  # Download and smoke-test into a staging directory first, so a
  # failed fetch or a broken binary leaves the running version
  # untouched. Roll back only when this attempt actually changed
  # current; an unconditional rollback would silently downgrade on
  # a transient fetch failure.
  mkdir -p "${stage_dir}/bin" "${stage_dir}/share/airconnect"
  if ! airconnect_download_binaries "$tag" "$release_json" "$arch" "${stage_dir}/bin"; then
    msg_error "Failed to download the official upstream AirConnect ${tag} Linux binaries; current version unchanged"
    exit 1
  fi
  if ! airconnect_smoke_test "${stage_dir}/bin/airupnp" "$stage_dir"; then
    msg_error "Downloaded airupnp binary failed its startup smoke test; current version unchanged"
    exit 1
  fi
  if ! airconnect_smoke_test "${stage_dir}/bin/aircast" "$stage_dir"; then
    msg_error "Downloaded aircast binary failed its startup smoke test; current version unchanged"
    exit 1
  fi
  for sample_name in airupnp aircast; do
    sample_url="$(jq -r --arg n "${sample_name}.xml" '.assets[] | select(.name == $n) | .browser_download_url' "$release_json" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$sample_url" ]]; then
      curl -fsSL "${AC_CURL[@]}" --max-time 120 "$sample_url" \
        -o "${stage_dir}/share/airconnect/${sample_name}.xml" 2>/dev/null || \
        rm -f "${stage_dir}/share/airconnect/${sample_name}.xml"
    fi
  done
  chmod +x "${stage_dir}/bin/airupnp" "${stage_dir}/bin/aircast"

  current_before="$(readlink "${AIRCONNECT_CONFIG_DIR}/current" 2>/dev/null || true)"
  previous_target="$AC_EMPTY"
  case "$current_before" in
  /*)
    previous_target="$current_before"
    ;;
  *)
    if [[ -n "$current_before" ]]; then
      previous_target="${AIRCONNECT_CONFIG_DIR}/${current_before}"
    fi
    ;;
  esac
  mkdir -p "$(dirname -- "$version_dir")"
  rm -rf "$version_dir"
  cp -a "$stage_dir" "$version_dir" || {
    msg_error "Failed to install the downloaded AirConnect ${tag} payload; current version unchanged"
    exit 1
  }
  ln -sfn "$version_dir" "${AIRCONNECT_CONFIG_DIR}/current" || {
    msg_error "Failed to activate AirConnect ${tag}; current version unchanged"
    exit 1
  }
  ln -sf "${AIRCONNECT_CONFIG_DIR}/current/bin/airupnp" /usr/local/bin/airupnp
  ln -sf "${AIRCONNECT_CONFIG_DIR}/current/bin/aircast" /usr/local/bin/aircast
  msg_ok "Updated ${APP} package to ${tag}"

  msg_info "Restarting Services"
  if ! systemctl restart airupnp aircast; then
    msg_error "Failed to restart airupnp/aircast on the updated package; rolling back"
    airconnect_rollback_and_probe "$previous_target"
    exit 1
  fi
  msg_ok "Restarted Services"

  # A swapped-in package can download cleanly yet fail to start (for
  # example a missing host loader library or an unreadable XML
  # config). AirConnect has no management HTTP endpoint, so gate on
  # the bounded process probe for both units; on failure roll back,
  # restart the previous version, and probe that too.
  if airconnect_wait_for_running; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the process probe on the updated package; rolling back"
  airconnect_rollback_and_probe "$previous_target"
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s AirConnect has no web UI and no fixed management HTTP port (dynamic audio HTTP ports are allocated in the streaming range): port 18108 is reserved in the registry metadata only and nothing binds it. UPnP/Sonos players (airupnp) and Chromecast players (aircast) appear in the AirPlay picker with a trailing plus sign. Edit /opt/airconnect/airupnp.xml and /opt/airconnect/aircast.xml to enable or rename individual players, then restart the matching service.%s\n%s%s The container must be on the same LAN segment as the players and AirPlay clients: discovery uses mDNS UDP 5353, the UPnP discovery socket at or above UDP 49152, and dynamic RTSP/HTTP/RTP ports per player (including a per-stream audio HTTP server on a dynamic port). NAT, client isolation, or a multicast-filtering switch hides players; no web/TLS management endpoint exists.%s\n%s%s Services: systemctl restart airupnp (or aircast). Logs: journalctl -fu airupnp (or -fu aircast). Update: run /usr/bin/update (or source this script and call update_script) to fetch the newest official upstream release; rollback repoints /opt/airconnect/current at the previous version.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
