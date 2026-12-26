#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/p-hueber/prefetcharr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# prefetcharr settings. All values can be preset for unattended installs.
#   PREFETCHARR_VERSION              Upstream release to install
#                                    (default: var_prefetcharr_version,
#                                    else 1.7.1; "latest" resolves the
#                                    newest official GitHub release tag)
#   PREFETCHARR_MEDIA_SERVER_TYPE    Media server kind: Jellyfin, Emby,
#                                    Plex, or Tautulli (default:
#                                    var_prefetcharr_media_server_type,
#                                    else Jellyfin; case-insensitive on
#                                    input, canonicalised before seeding)
#   PREFETCHARR_MEDIA_SERVER_URL     Media server base URL (default:
#                                    var_prefetcharr_media_server_url, else
#                                    the loopback Jellyfin URL)
#   PREFETCHARR_MEDIA_SERVER_API_KEY Media server API key / Plex token
#                                    (default: var_prefetcharr_media_server_api_key;
#                                    required unless an existing config is
#                                    preserved; never printed)
#   PREFETCHARR_SONARR_URL           Sonarr base URL (default:
#                                    var_prefetcharr_sonarr_url, else the
#                                    loopback URL)
#   PREFETCHARR_SONARR_API_KEY       Sonarr API key (default:
#                                    var_prefetcharr_sonarr_api_key; required
#                                    unless an existing config is preserved;
#                                    never printed)
# prefetcharr is a Rust polling daemon: it periodically polls a
# Jellyfin/Emby/Plex/Tautulli media server for active TV playback and
# asks Sonarr to monitor and search upcoming episodes/seasons. It
# binds no listening socket (port 18045 is reserved in the registry
# only), so the probe below is process-based, never HTTP. This
# installer builds the official upstream release natively inside the
# LXC: it downloads the tagged v<version> source tarball from the
# official p-hueber/prefetcharr GitHub repository over HTTPS and
# builds it with cargo (--locked, from the tarball's own Cargo.lock).
# If the tarball does not build, it falls back to the official
# crates.io package of the same version. Both API keys are
# operator-supplied: they are written only into the mode-0600 TOML
# config (builtin template, seeded once under var) and seeding fails
# closed naming any missing variable. Sonarr and the media server are
# external components and are not bundled. Updates run through
# /usr/local/bin/prefetcharr-update (written by this installer),
# which rebuilds the new release off to the side and only swaps it
# in after the staged binary runs and the process probe passes; a
# failed restart or probe restores the previous binary.
PREFETCHARR_EMPTY=""
PREFETCHARR_VERSION="${PREFETCHARR_VERSION:-${var_prefetcharr_version:-1.7.1}}"
PREFETCHARR_MEDIA_SERVER_TYPE="${PREFETCHARR_MEDIA_SERVER_TYPE:-${var_prefetcharr_media_server_type:-Jellyfin}}"
PREFETCHARR_LOOPBACK_SCHEME="http"
PREFETCHARR_MEDIA_SERVER_URL="${PREFETCHARR_MEDIA_SERVER_URL:-${var_prefetcharr_media_server_url:-${PREFETCHARR_LOOPBACK_SCHEME}://127.0.0.1:8096}}"
PREFETCHARR_MEDIA_SERVER_API_KEY="${PREFETCHARR_MEDIA_SERVER_API_KEY:-${var_prefetcharr_media_server_api_key:-}}"
PREFETCHARR_SONARR_URL="${PREFETCHARR_SONARR_URL:-${var_prefetcharr_sonarr_url:-${PREFETCHARR_LOOPBACK_SCHEME}://127.0.0.1:8989}}"
PREFETCHARR_SONARR_API_KEY="${PREFETCHARR_SONARR_API_KEY:-${var_prefetcharr_sonarr_api_key:-}}"
PREFETCHARR_BIN="/usr/local/bin/prefetcharr"
PREFETCHARR_UPDATER="/usr/local/bin/prefetcharr-update"
PREFETCHARR_FALLBACK_VERSION="1.7.1"
PREFETCHARR_UPSTREAM_REPO="p-hueber/prefetcharr"
# Stable state directory outside any build staging area, so updates
# never orphan the editable config: upgrades preserve the operator
# URLs and API keys seeded here.
PREFETCHARR_CONFIG_DIR="/opt/prefetcharr/var/prefetcharr"
PREFETCHARR_CONFIG_FILE="${PREFETCHARR_CONFIG_DIR}/config.toml"
PREFETCHARR_VERSION_FILE="/opt/prefetcharr/VERSION"
PREFETCHARR_CARGO_HOME="/root/.cargo"
PREFETCHARR_RUSTUP_HOME="/root/.rustup"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Values written into the TOML config must not be able to break out of
# the double-quoted string they land in: no double quote, no backslash,
# and no whitespace (which also excludes newlines) anywhere.
prefetcharr_toml_safe_value() {
  local name="$1" value="$2"
  case "$value" in
  *\"* | *\\* | *[[:space:]]*)
    msg_error "Invalid ${name} value: contains a quote, backslash, or whitespace character that cannot be stored safely in the TOML config"
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

# Base URL: scheme plus a bare host[:port] and an optional path, with
# no credentials, query, fragment, quote, or whitespace. Loopback and
# LAN hosts are expressible; a public host name is equally accepted by
# the pattern (it is configuration data, not a fetch target here).
prefetcharr_url_valid() {
  local name="$1" url="$2"
  if ! prefetcharr_toml_safe_value "$name" "$url"; then
    return 1
  fi
  if [[ ! "$url" =~ ^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/-]*)?$ ]]; then
    msg_error "Invalid ${name} value: $url (expected a base URL such as the loopback default, with no credentials, query, or fragment)"
    return 1
  fi
  return 0
}

# Canonical media-server type. The daemon matches on the Jellyfin /
# Emby / Plex / Tautulli spellings, so normalise case-insensitively
# and refuse anything else before it reaches the config file.
prefetcharr_canonical_type() {
  local lowered
  lowered="$(printf '%s' "$PREFETCHARR_MEDIA_SERVER_TYPE" | tr '[:upper:]' '[:lower:]')"
  case "$lowered" in
  jellyfin)
    PREFETCHARR_MEDIA_SERVER_TYPE="Jellyfin"
    ;;
  emby)
    PREFETCHARR_MEDIA_SERVER_TYPE="Emby"
    ;;
  plex)
    PREFETCHARR_MEDIA_SERVER_TYPE="Plex"
    ;;
  tautulli)
    PREFETCHARR_MEDIA_SERVER_TYPE="Tautulli"
    ;;
  *)
    msg_error "Invalid PREFETCHARR_MEDIA_SERVER_TYPE value: $PREFETCHARR_MEDIA_SERVER_TYPE (expected one of Jellyfin, Emby, Plex, Tautulli)"
    return 1
    ;;
  esac
  return 0
}

if ! prefetcharr_url_valid PREFETCHARR_MEDIA_SERVER_URL "$PREFETCHARR_MEDIA_SERVER_URL"; then
  exit 1
fi
if ! prefetcharr_url_valid PREFETCHARR_SONARR_URL "$PREFETCHARR_SONARR_URL"; then
  exit 1
fi
if ! prefetcharr_canonical_type; then
  exit 1
fi
PREFETCHARR_VERSION="${PREFETCHARR_VERSION#v}"
case "$PREFETCHARR_VERSION" in
latest)
  # Resolved from the official GitHub releases API below.
  ;;
*[!0-9.]* | *".."*)
  msg_error "Invalid PREFETCHARR_VERSION value: $PREFETCHARR_VERSION (expected latest or an exact X.Y.Z version such as 1.7.1)"
  exit 1
  ;;
*)
  ;;
esac

# The config is ready to preserve only when it exists and holds no
# placeholder keys. A placeholder config was never usable, so a
# reinstall with operator-supplied keys may re-seed over it.
prefetcharr_config_ready() {
  [[ -s "$PREFETCHARR_CONFIG_FILE" ]] &&
    ! grep -qE 'REPLACE_WITH_(MEDIA_SERVER|SONARR)_API_KEY' "$PREFETCHARR_CONFIG_FILE"
}

# Bounded process probe: prefetcharr binds no socket (reserved port
# 18045 only), so success is the config file existing plus the same
# MainPID staying alive with a prefetcharr --config command line
# across two polls (or the journal showing the daemon reading its
# config). A daemon exiting at startup changes PID or state between
# polls and keeps the loop going until the deadline.
prefetcharr_wait_for_running() {
  local deadline pid seen_pid
  seen_pid="$PREFETCHARR_EMPTY"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$PREFETCHARR_CONFIG_FILE" ]] && systemctl is-active --quiet prefetcharr 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value prefetcharr 2>/dev/null || true)"
      case "$pid" in
      "$PREFETCHARR_EMPTY" | *[!0-9]*)
        pid="$PREFETCHARR_EMPTY"
        ;;
      *)
        # All-digit PID passes through; the range check below applies.
        ;;
      esac
      if [[ -n "$pid" ]] && ((pid > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "prefetcharr" "/proc/${pid}/cmdline" &&
        grep -aq "config.toml" "/proc/${pid}/cmdline"; then
        if [[ "$pid" == "$seen_pid" ]]; then
          return 0
        fi
        seen_pid="$pid"
        if journalctl -u prefetcharr --no-pager -n 100 2>/dev/null | grep -q "reading config from"; then
          return 0
        fi
      else
        seen_pid="$PREFETCHARR_EMPTY"
      fi
    else
      seen_pid="$PREFETCHARR_EMPTY"
    fi
    sleep 3
  done
  return 1
}

# Resolve "latest" to the newest official GitHub release tag (scheme
# and host are fixed; only the tag name is taken from the response).
# An exact X.Y.Z request passes through stripped of any leading v.
prefetcharr_resolve_version() {
  local requested="$1" tag resolved
  requested="${requested#v}"
  case "$requested" in
  latest)
    tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 60 \
      "https://api.github.com/repos/${PREFETCHARR_UPSTREAM_REPO}/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
    resolved="${tag#v}"
    if [[ "$resolved" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "$resolved"
      return 0
    fi
    return 1
    ;;
  *)
    if [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "$requested"
      return 0
    fi
    return 1
    ;;
  esac
}

# Ensure a cargo toolchain is available. Prefer the core setup_rust
# helper when the install framework provides it; otherwise fall back
# to the official rustup installer (stable, minimal profile, for
# root; the toolchain under /root/.cargo and /root/.rustup is reused
# by later updates). Fails closed when cargo is still unavailable.
prefetcharr_ensure_cargo() {
  export PATH="${PREFETCHARR_CARGO_HOME}/bin:${PATH}"
  export CARGO_HOME="${PREFETCHARR_CARGO_HOME}"
  export RUSTUP_HOME="${PREFETCHARR_RUSTUP_HOME}"
  if command -v cargo >/dev/null 2>&1; then
    return 0
  fi
  if command -v setup_rust >/dev/null 2>&1; then
    RUST_PROFILE="minimal" RUST_TOOLCHAIN="stable" setup_rust
    export PATH="${PREFETCHARR_CARGO_HOME}/bin:${PATH}"
    if command -v cargo >/dev/null 2>&1; then
      return 0
    fi
  fi
  if ! curl --proto '=https' --tlsv1.2 -sSf --retry 3 --connect-timeout 30 --max-time 300 \
    https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal --no-modify-path; then
    return 1
  fi
  command -v cargo >/dev/null 2>&1
}

# Build the requested upstream release into a staging cargo root and
# print the staged binary path. Primary path: the official tagged
# source tarball over HTTPS, built with cargo (--locked) from the
# tarball itself. Fallback: the official crates.io package of the
# same version. The caller owns cleanup of the returned directory
# (its grandparent).
prefetcharr_build_binary() {
  local version="$1" build_tmp src_dir stage_dir tarball tag
  build_tmp="$(mktemp -d)" || return 1
  src_dir="${build_tmp}/src"
  stage_dir="${build_tmp}/stage"
  mkdir -p "$src_dir" "$stage_dir" || {
    rm -rf "$build_tmp"
    return 1
  }
  export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
  case "$version" in
  *[!0-9.]* | *".."*)
    rm -rf "$build_tmp"
    return 1
    ;;
  *)
    ;;
  esac
  for tag in "v${version}" "${version}"; do
    tarball="${build_tmp}/prefetcharr-${tag}.tar.gz"
    rm -rf "$src_dir" "$stage_dir"
    mkdir -p "$src_dir" "$stage_dir" || {
      rm -rf "$build_tmp"
      return 1
    }
    if curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 600 \
      "https://github.com/${PREFETCHARR_UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz" -o "$tarball" &&
      tar --no-same-owner --strip-components=1 -xzf "$tarball" -C "$src_dir" &&
      (cd "$src_dir" && cargo install --locked --path . --root "$stage_dir") &&
      [[ -x "${stage_dir}/bin/prefetcharr" ]]; then
      printf '%s\n' "${stage_dir}/bin/prefetcharr"
      return 0
    fi
  done
  # Tarball path failed (download, extraction, or build): fall back
  # to the same release from crates.io before giving up.
  rm -rf "$stage_dir"
  mkdir -p "$stage_dir" || {
    rm -rf "$build_tmp"
    return 1
  }
  if cargo install --locked --version "$version" --root "$stage_dir" prefetcharr &&
    [[ -x "${stage_dir}/bin/prefetcharr" ]]; then
    printf '%s\n' "${stage_dir}/bin/prefetcharr"
    return 0
  fi
  rm -rf "$build_tmp"
  return 1
}

# Probe a freshly built binary: it must answer --version or --help
# with exit 0 on this host before it is activated anywhere.
prefetcharr_binary_runs() {
  local bin_path="$1"
  if "$bin_path" --version >/dev/null 2>&1; then
    return 0
  fi
  if "$bin_path" --help >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# Seed the editable config once from a builtin template carrying
# only the documented [media_server] and [sonarr] fields. Never
# overwrite a ready existing config: it holds operator URLs and API
# keys and must survive reinstalls and updates. Values reaching
# printf have been through the TOML-safety checks, so none can break
# out of a double-quoted string. Optional polling policy (interval,
# prefetch count, request seasons, retries, user/library filters)
# stays at the daemon defaults and can be added to the file by hand.
prefetcharr_seed_config() {
  local missing_keys
  missing_keys="$PREFETCHARR_EMPTY"
  if prefetcharr_config_ready; then
    chmod 600 "$PREFETCHARR_CONFIG_FILE"
    msg_info "Existing ${PREFETCHARR_CONFIG_FILE} preserved; operator URLs and API keys not regenerated"
    return 0
  fi
  # Fail closed when seeding a new config: name every missing
  # environment variable instead of writing keys the daemon would
  # reject at startup. Values are never printed.
  case "$PREFETCHARR_MEDIA_SERVER_API_KEY" in
  "$PREFETCHARR_EMPTY" | REPLACE_WITH_*)
    missing_keys="${missing_keys} PREFETCHARR_MEDIA_SERVER_API_KEY (or preset var_prefetcharr_media_server_api_key)"
    ;;
  *)
    ;;
  esac
  case "$PREFETCHARR_SONARR_API_KEY" in
  "$PREFETCHARR_EMPTY" | REPLACE_WITH_*)
    missing_keys="${missing_keys} PREFETCHARR_SONARR_API_KEY (or preset var_prefetcharr_sonarr_api_key)"
    ;;
  *)
    ;;
  esac
  if [[ -n "$missing_keys" ]]; then
    msg_error "Missing required prefetcharr API key environment variable(s):${missing_keys}; refusing to seed a config the daemon would reject. Preset them before creating the container."
    return 1
  fi
  if ! prefetcharr_toml_safe_value PREFETCHARR_MEDIA_SERVER_API_KEY "$PREFETCHARR_MEDIA_SERVER_API_KEY"; then
    return 1
  fi
  if ! prefetcharr_toml_safe_value PREFETCHARR_SONARR_API_KEY "$PREFETCHARR_SONARR_API_KEY"; then
    return 1
  fi
  mkdir -p "$PREFETCHARR_CONFIG_DIR"
  chmod 700 "$PREFETCHARR_CONFIG_DIR"
  (
    umask 077
    {
      printf '# prefetcharr configuration (mode 0600: keep private).\n'
      printf '# Media server and Sonarr API keys below are never printed\n'
      printf '# by the installer. Edit deliberately, then restart with:\n'
      printf '#   systemctl restart prefetcharr\n'
      printf '# Optional polling policy (interval, prefetch_num,\n'
      printf '# request_seasons, connection_retries, user/library\n'
      printf '# filters) uses the daemon defaults; add keys to this file\n'
      printf '# by hand when needed. See the upstream documentation.\n'
      printf '[media_server]\n'
      printf 'type = "%s"\n' "$PREFETCHARR_MEDIA_SERVER_TYPE"
      printf 'url = "%s"\n' "$PREFETCHARR_MEDIA_SERVER_URL"
      printf 'api_key = "%s"\n' "$PREFETCHARR_MEDIA_SERVER_API_KEY"
      printf '\n[sonarr]\n'
      printf 'url = "%s"\n' "$PREFETCHARR_SONARR_URL"
      printf 'api_key = "%s"\n' "$PREFETCHARR_SONARR_API_KEY"
    } >"${PREFETCHARR_CONFIG_FILE}.tmp"
  ) || return 1
  mv -f "${PREFETCHARR_CONFIG_FILE}.tmp" "$PREFETCHARR_CONFIG_FILE"
  chmod 600 "$PREFETCHARR_CONFIG_FILE"
  msg_ok "Seeded ${PREFETCHARR_CONFIG_FILE} from the builtin template (mode 0600, keys never printed)"
  return 0
}

# Write the standalone updater used by ct/prefetcharr.sh
# update_script. It rebuilds the requested upstream release off to
# the side (official source tarball, crates.io fallback), proves the
# staged binary runs and the process probe passes after the swap,
# and on restart/probe failure restores the previous binary and
# re-probes it. The operator config is never touched. Runs
# standalone (no core functions), so it may use an EXIT trap - but
# never consumes stdin.
prefetcharr_write_updater() {
  cat <<'PREFETCHARR_UPDATER_EOF' >"$PREFETCHARR_UPDATER"
#!/usr/bin/env bash
# prefetcharr updater: rebuilds the requested official upstream
# release natively (tagged source tarball over HTTPS, crates.io
# fallback) and swaps it in only after the staged binary passes its
# run probe, the service restarts, and the bounded process probe
# passes. A failed restart/probe restores the previous binary.
# Usage: prefetcharr-update [latest | X.Y.Z]
set -euo pipefail
exec </dev/null
export DEBIAN_FRONTEND=noninteractive

BIN="/usr/local/bin/prefetcharr"
PREV_BIN="/usr/local/bin/prefetcharr.prev"
CONFIG_FILE="/opt/prefetcharr/var/prefetcharr/config.toml"
VERSION_FILE="/opt/prefetcharr/VERSION"
SERVICE="prefetcharr"
LOCK_FILE="/run/prefetcharr-update.lock"
UPSTREAM_REPO="p-hueber/prefetcharr"
FALLBACK_VERSION="1.7.1"
CARGO_HOME_DIR="/root/.cargo"
RUSTUP_HOME_DIR="/root/.rustup"
export PATH="${CARGO_HOME_DIR}/bin:${PATH}"
export CARGO_HOME="${CARGO_HOME_DIR}"
export RUSTUP_HOME="${RUSTUP_HOME_DIR}"
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

err() {
  printf 'ERROR: %s\n' "$*" >&2
}

exec 9>"${LOCK_FILE}" || {
  err "cannot open update lock ${LOCK_FILE}"
  exit 1
}
if ! flock -n 9; then
  err "another prefetcharr update is already running (lock ${LOCK_FILE} held); aborting"
  exit 1
fi

if [[ ! -x "${BIN}" ]]; then
  err "no prefetcharr installation found at ${BIN}; reinstall prefetcharr"
  exit 1
fi
if [[ ! -s "${CONFIG_FILE}" ]]; then
  err "prefetcharr config ${CONFIG_FILE} not found; reinstall prefetcharr"
  exit 1
fi
if [[ ! -f "/etc/systemd/system/${SERVICE}.service" ]]; then
  err "prefetcharr service unit not found; reinstall prefetcharr"
  exit 1
fi

resolve_version() {
  local requested="$1" tag resolved
  requested="${requested#v}"
  case "${requested}" in
  latest)
    tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 60 \
      "https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
    resolved="${tag#v}"
    if [[ "${resolved}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "${resolved}"
      return 0
    fi
    return 1
    ;;
  *)
    if [[ "${requested}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "${requested}"
      return 0
    fi
    return 1
    ;;
  esac
}

ensure_cargo() {
  if command -v cargo >/dev/null 2>&1; then
    return 0
  fi
  if ! curl --proto '=https' --tlsv1.2 -sSf --retry 3 --connect-timeout 30 --max-time 300 \
    https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal --no-modify-path; then
    return 1
  fi
  command -v cargo >/dev/null 2>&1
}

build_binary() {
  local version="$1" build_tmp src_dir stage_dir tarball tag
  build_tmp="$(mktemp -d)" || return 1
  BUILD_TMP="${build_tmp}"
  src_dir="${build_tmp}/src"
  stage_dir="${build_tmp}/stage"
  mkdir -p "${src_dir}" "${stage_dir}" || return 1
  for tag in "v${version}" "${version}"; do
    tarball="${build_tmp}/prefetcharr-${tag}.tar.gz"
    rm -rf "${src_dir}" "${stage_dir}"
    mkdir -p "${src_dir}" "${stage_dir}" || return 1
    if curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 600 \
      "https://github.com/${UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz" -o "${tarball}" &&
      tar --no-same-owner --strip-components=1 -xzf "${tarball}" -C "${src_dir}" &&
      (cd "${src_dir}" && cargo install --locked --path . --root "${stage_dir}") &&
      [[ -x "${stage_dir}/bin/prefetcharr" ]]; then
      printf '%s\n' "${stage_dir}/bin/prefetcharr"
      return 0
    fi
  done
  rm -rf "${stage_dir}"
  mkdir -p "${stage_dir}" || return 1
  if cargo install --locked --version "${version}" --root "${stage_dir}" prefetcharr &&
    [[ -x "${stage_dir}/bin/prefetcharr" ]]; then
    printf '%s\n' "${stage_dir}/bin/prefetcharr"
    return 0
  fi
  return 1
}

binary_runs() {
  if "${1}" --version >/dev/null 2>&1; then
    return 0
  fi
  if "${1}" --help >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

wait_for_running() {
  local deadline pid seen_pid
  seen_pid=" "
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "${CONFIG_FILE}" ]] && systemctl is-active --quiet "${SERVICE}" 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value "${SERVICE}" 2>/dev/null || true)"
      case "${pid}" in
      *[!0-9]*)
        pid=" "
        ;;
      *)
        ;;
      esac
      if [[ "${pid}" =~ ^[0-9]+$ ]] && ((10#${pid} > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "prefetcharr" "/proc/${pid}/cmdline" &&
        grep -aq "config.toml" "/proc/${pid}/cmdline"; then
        if [[ "${pid}" == "${seen_pid}" ]]; then
          return 0
        fi
        seen_pid="${pid}"
        if journalctl -u "${SERVICE}" --no-pager -n 100 2>/dev/null | grep -q "reading config from"; then
          return 0
        fi
      else
        seen_pid=" "
      fi
    else
      seen_pid=" "
    fi
    sleep 3
  done
  return 1
}

rollback_and_probe() {
  if [[ ! -x "${PREV_BIN}" ]]; then
    err "rollback failed: no previous binary retained at ${PREV_BIN}"
    return 1
  fi
  install -m 0755 "${PREV_BIN}" "${BIN}.new" || return 1
  mv -f "${BIN}.new" "${BIN}" || return 1
  systemctl restart "${SERVICE}" || return 1
  if wait_for_running; then
    err "rolled back to the previous prefetcharr version (running again); the update itself failed"
    return 0
  fi
  err "rollback version also failed the process probe; check journalctl -u ${SERVICE}"
  return 1
}

BUILD_TMP=" "
cleanup_build() {
  if [[ -n "${BUILD_TMP}" && -d "${BUILD_TMP}" ]]; then
    rm -rf "${BUILD_TMP}"
  fi
}
trap cleanup_build EXIT

requested="${1:-latest}"
if [[ -z "${requested}" ]]; then
  requested="latest"
fi
if ! command -v python3 >/dev/null 2>&1; then
  apt-get install -y python3 || {
    err "python3 is required and could not be installed"
    exit 1
  }
fi
if ! command -v jq >/dev/null 2>&1; then
  apt-get install -y jq || {
    err "jq is required to resolve the latest release and could not be installed"
    exit 1
  }
fi
mkdir -p "$(dirname "${VERSION_FILE}")"

if ! target_version="$(resolve_version "${requested}")"; then
  installed_version=" "
  if [[ -s "${VERSION_FILE}" ]]; then
    installed_version="$(tr -d '[:space:]' <"${VERSION_FILE}")"
  fi
  case "${installed_version}" in
  *[!0-9.]*)
    target_version="${FALLBACK_VERSION}"
    ;;
  *)
    if [[ "${installed_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      target_version="${installed_version}"
    else
      target_version="${FALLBACK_VERSION}"
    fi
    ;;
  esac
fi

installed_version=" "
if [[ -s "${VERSION_FILE}" ]]; then
  installed_version="$(tr -d '[:space:]' <"${VERSION_FILE}")"
fi
if [[ -n "${installed_version}" && "${installed_version}" == "${target_version}" ]]; then
  if wait_for_running; then
    printf 'prefetcharr %s is already installed and running\n' "${target_version}"
    exit 0
  fi
  printf 'prefetcharr %s is recorded as installed but not running; rebuilding it in place\n' "${target_version}"
fi

if ! ensure_cargo; then
  err "cargo is unavailable and the Rust toolchain could not be installed; refusing to update"
  exit 1
fi

printf 'Building prefetcharr %s natively (official source tarball, crates.io fallback)\n' "${target_version}"
if ! staged_bin="$(build_binary "${target_version}")"; then
  err "native build of prefetcharr ${target_version} failed; the running version is unchanged"
  exit 1
fi
if ! binary_runs "${staged_bin}"; then
  err "staged prefetcharr ${target_version} binary failed its run probe; the running version is unchanged"
  exit 1
fi

cp -a "${BIN}" "${PREV_BIN}"
install -m 0755 "${staged_bin}" "${BIN}.new"
mv -f "${BIN}.new" "${BIN}"

if ! systemctl restart "${SERVICE}"; then
  err "failed to restart ${SERVICE} on prefetcharr ${target_version}"
  rollback_and_probe || true
  exit 1
fi
if ! wait_for_running; then
  err "prefetcharr ${target_version} did not pass the process probe within 120 seconds"
  rollback_and_probe || true
  exit 1
fi

printf '%s\n' "${target_version}" >"${VERSION_FILE}"
rm -f "${PREV_BIN}"
printf 'Installed prefetcharr %s\n' "${target_version}"
PREFETCHARR_UPDATER_EOF
  chmod 0755 "$PREFETCHARR_UPDATER"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libssl-dev \
  pkg-config \
  python3 </dev/null
msg_ok "Installed Dependencies"

if ! PREFETCHARR_VERSION="$(prefetcharr_resolve_version "$PREFETCHARR_VERSION")"; then
  msg_info "Could not resolve the requested prefetcharr version from the official release; falling back to ${PREFETCHARR_FALLBACK_VERSION}"
  PREFETCHARR_VERSION="$PREFETCHARR_FALLBACK_VERSION"
fi

msg_info "Installing Rust Toolchain"
if ! prefetcharr_ensure_cargo; then
  msg_error "Rust toolchain installation failed; refusing to install prefetcharr"
  exit 1
fi
msg_ok "Installed Rust Toolchain"

msg_info "Building prefetcharr ${PREFETCHARR_VERSION} from the official upstream release"
STAGED_BIN=" "
if ! STAGED_BIN="$(prefetcharr_build_binary "$PREFETCHARR_VERSION")"; then
  msg_error "Native build of prefetcharr ${PREFETCHARR_VERSION} failed (official source tarball and crates.io fallback both failed); refusing to install"
  exit 1
fi
BUILD_TMP_DIR="$(dirname "$(dirname "$STAGED_BIN")")"
if ! prefetcharr_binary_runs "$STAGED_BIN"; then
  msg_error "Built prefetcharr binary failed its run probe (--version/--help) on this host."
  rm -rf "$BUILD_TMP_DIR"
  exit 1
fi
VERSION_OUTPUT="$("$STAGED_BIN" --version 2>&1 || "$STAGED_BIN" --help 2>&1 | head -n 1)"
install -m 0755 "$STAGED_BIN" "${PREFETCHARR_BIN}.new"
mv -f "${PREFETCHARR_BIN}.new" "$PREFETCHARR_BIN"
rm -rf "$BUILD_TMP_DIR"
msg_ok "Built prefetcharr (${VERSION_OUTPUT}) to ${PREFETCHARR_BIN}"

msg_info "Seeding prefetcharr configuration"
if ! prefetcharr_seed_config; then
  exit 1
fi
unset PREFETCHARR_MEDIA_SERVER_API_KEY PREFETCHARR_SONARR_API_KEY
unset var_prefetcharr_media_server_api_key var_prefetcharr_sonarr_api_key

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/prefetcharr.service
[Unit]
Description=prefetcharr Sonarr prefetch poller (outbound only, no listening socket)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${PREFETCHARR_BIN} --config ${PREFETCHARR_CONFIG_FILE}
WorkingDirectory=${PREFETCHARR_CONFIG_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

msg_info "Creating prefetcharr Updater"
prefetcharr_write_updater
msg_ok "Created prefetcharr Updater"

systemctl enable -q prefetcharr
systemctl restart prefetcharr
printf '%s\n' "$PREFETCHARR_VERSION" >"$PREFETCHARR_VERSION_FILE"
msg_ok "Created Service"

msg_info "Waiting for prefetcharr process probe"
if ! prefetcharr_wait_for_running; then
  msg_error "prefetcharr did not pass the process probe within 120 seconds (service active with --config ${PREFETCHARR_CONFIG_FILE} present). The daemon binds no socket (reserved port 18045 only), so no HTTP probe exists; it exits at startup when Sonarr is unreachable or the API keys are rejected. Check: journalctl -u prefetcharr"
  exit 1
fi
msg_ok "prefetcharr process probe passed"
msg_info "Note: prefetcharr binds no local port (port 18045 is reserved only) and reaches Sonarr and the media server outbound. Edit ${PREFETCHARR_CONFIG_FILE} (mode 0600) to change URLs, keys, or polling policy, then restart: systemctl restart prefetcharr."

motd_ssh
customize
cleanup_lxc
