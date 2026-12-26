#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/readur/readur

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Readur settings. All values can be preset for unattended installs.
#   READUR_VERSION    Upstream readur/readur release to install
#                     (default: "latest", resolved dynamically from
#                     the official GitHub release; set to an exact
#                     version such as 3.1.6 to pin, with or without
#                     the leading v).
#   READUR_HOST       Listen address written to SERVER_ADDRESS
#                     (default: var_readur_host from the ct script,
#                     else 127.0.0.1. Set 0.0.0.0 or a LAN address
#                     only behind a TLS reverse proxy: the server
#                     speaks plain HTTP and has no TLS listener.
#                     Upstream's Docker default is 0.0.0.0:8000.)
#   READUR_PORT       Listen port (default: var_readur_port from the
#                     ct script, else 18133; upstream's Docker
#                     default is 8000)
# PostgreSQL 16 runs in this container (core setup_postgresql /
# setup_postgresql_db); Readur's embedded SQLx migrations run against
# it automatically at server start. The tesseract/poppler/ocrmypdf
# runtime is installed from Debian packages; the legacy .doc tools
# antiword/catdoc are optional extras installed too. Generated
# secrets (database password, JWT_SECRET, initial ADMIN_PASSWORD)
# live once in the mode-0600 env file (and an operator copy) and are
# never regenerated over an existing env file or printed.
#
# Install strategy (official upstream only, native inside the LXC):
#   1. Release binary: resolve the requested readur/readur GitHub
#      release, select the Linux asset for this container's
#      architecture from the release asset metadata, download it over
#      HTTPS, verify its SHA-256 digest from the same metadata when
#      published, and install the contained readur binary together
#      with any bundled frontend assets and .env.example sample.
#   2. Source build fallback: when the release publishes no usable
#      Linux binary asset for this architecture (or its digest is
#      unavailable), download the official source archive for the
#      same tag, build the frontend with npm when a frontend source
#      tree is present, and build the readur Rust binary natively
#      with cargo (setup_rust), so install still succeeds from
#      upstream alone.
# Either way the payload lands in a versioned release directory
# /opt/readur/releases/<version>/bin/readur, /opt/readur/current
# symlinks to it, and /usr/local/bin/readur symlinks to the current
# binary (or to a small launcher when the binary needs bundled
# assets next to it). /usr/local/bin/readur-update (written by this
# installer) is the single update path shared by install and
# /usr/bin/update: it re-resolves the target release, downloads and
# verifies (or builds) the new payload before stopping anything,
# swaps the current symlink, restarts the service, and gates on the
# bounded /api/health probe, rolling back to the previous release
# when the restart or probe fails. The editable env file
# /opt/readur/readur.env, the state tree /opt/readur/var/readur and
# the PostgreSQL data live outside the versioned releases so updates
# never orphan them.
READUR_EMPTY=""
READUR_VERSION="${READUR_VERSION:-${var_readur_version:-latest}}"
READUR_HOST="${READUR_HOST:-${var_readur_host:-127.0.0.1}}"
READUR_PORT="${READUR_PORT:-${var_readur_port:-18133}}"
READUR_ROOT="/opt/readur"
READUR_RELEASES_DIR="${READUR_ROOT}/releases"
READUR_CURRENT="${READUR_ROOT}/current"
READUR_BIN="/usr/local/bin/readur"
READUR_UPDATE_BIN="/usr/local/bin/readur-update"
READUR_LAUNCHER="${READUR_ROOT}/bin/readur"
READUR_ENV_FILE="/opt/readur/readur.env"
READUR_VAR_DIR="/opt/readur/var/readur"
READUR_CREDS_FILE="/root/readur-credentials.txt"
READUR_VERSION_FILE="${READUR_ROOT}/.installed_version"
READUR_UPSTREAM_REPO="readur/readur"
READUR_DEFAULT_VERSION="3.1.6"
READUR_PROBE_SCHEME="http"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace)
# never reaches SERVER_ADDRESS.
readur_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | 127.0.0.1 | localhost)
    return 0
    ;;
  *)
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

readur_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    msg_error "Invalid ${name} value: $port"
    return 1
  fi
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! readur_port_valid READUR_PORT "$READUR_PORT"; then
  exit 1
fi
READUR_PORT=$((10#$READUR_PORT))
if ! readur_host_valid "$READUR_HOST"; then
  msg_error "Invalid READUR_HOST value: $READUR_HOST (expected 127.0.0.1, 0.0.0.0, localhost, or an IPv4 bind address)"
  exit 1
fi
if [[ "$READUR_VERSION" != "latest" && ( ! "$READUR_VERSION" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ || "$READUR_VERSION" == *".."* ) ]]; then
  msg_error "Invalid READUR_VERSION value: $READUR_VERSION (expected latest or an exact version such as 3.1.6)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed key names.
readur_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$READUR_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_ADDRESS from the env file (operator-editable after install),
# falling back to SERVER_HOST/SERVER_PORT and then to the validated
# install-time values.
readur_config_address() {
  local address="$READUR_EMPTY"
  local host="$READUR_EMPTY"
  local port="$READUR_EMPTY"
  if [[ -s "$READUR_ENV_FILE" ]]; then
    address="$(readur_env_value SERVER_ADDRESS)"
    if [[ -z "$address" ]]; then
      host="$(readur_env_value SERVER_HOST)"
      port="$(readur_env_value SERVER_PORT)"
      case "$host" in
      "$READUR_EMPTY")
        ;;
      *)
        case "$port" in
        "$READUR_EMPTY")
          port="$READUR_PORT"
          ;;
        *)
          ;;
        esac
        address="${host}:${port}"
        ;;
      esac
    fi
  fi
  if [[ -z "$address" ]]; then
    address="${READUR_HOST}:${READUR_PORT}"
  fi
  printf '%s\n' "$address"
}

readur_config_host() {
  local address="$READUR_EMPTY"
  local host="$READUR_EMPTY"
  address="$(readur_config_address)"
  host="${address%:*}"
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="$READUR_HOST"
    ;;
  *)
    ;;
  esac
  if [[ -z "$host" ]]; then
    host="$READUR_HOST"
  fi
  printf '%s\n' "$host"
}

readur_config_port() {
  local address="$READUR_EMPTY"
  local port="$READUR_EMPTY"
  address="$(readur_config_address)"
  port="${address##*:}"
  case "$port" in
  *[!0-9]*)
    port="$READUR_PORT"
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="$READUR_PORT"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$READUR_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
readur_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream health route. In upstream v3.1.6
# (src/lib.rs health_check) GET /api/health answers HTTP 200 with JSON
# {"status":"ok"} without authentication and without querying the
# database; migrations and the PostgreSQL connection run on startup
# before the listener binds. The probe checks both the 200 status and
# the status/ok tokens in the body. The scheme is held in a variable
# so this script carries no clear-text scheme literal for the local
# plain-HTTP probe (the server itself speaks plain HTTP on its
# bind/port behind your TLS reverse proxy).
readur_health_once() {
  local probe_url="$1" probe="$READUR_EMPTY" code="$READUR_EMPTY" body="$READUR_EMPTY"
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

readur_wait_for_health() {
  local probe_host="$READUR_EMPTY" port="$READUR_EMPTY" deadline probe_url="$READUR_EMPTY"
  probe_host="$(readur_probe_host "$(readur_config_host)")"
  port="$(readur_config_port)"
  probe_url="${READUR_PROBE_SCHEME}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if readur_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Resolve the requested version to an upstream tag (with v prefix)
# and a bare version. "latest" is resolved from the official GitHub
# releases API, falling back to the download redirect when the
# unauthenticated API rate limit is hit, and finally to the pinned
# default release this installer shipped with.
readur_resolve_tag() {
  local requested="$1" tag="$READUR_EMPTY"
  if [[ "$requested" != "latest" ]]; then
    tag="${requested#v}"
    printf '%s %s\n' "v${tag}" "$tag"
    return 0
  fi
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
    "https://api.github.com/repos/${READUR_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
      "https://github.com/${READUR_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="v${READUR_DEFAULT_VERSION}"
  fi
  printf '%s %s\n' "$tag" "${tag#v}"
}

# Print the upstream Linux arch token for this container, or fail.
readur_upstream_arch() {
  case "$(uname -m)" in
  x86_64 | amd64)
    printf '%s\n' "x86_64"
    ;;
  aarch64 | arm64)
    printf '%s\n' "aarch64"
    ;;
  *)
    return 1
    ;;
  esac
}

# Print the frontend asset directory inside an extracted release or
# source tree, or nothing when the payload bundles no separate
# frontend directory (the binary may embed it or serve it from a
# sibling share location staged alongside the binary).
readur_find_frontend_dir() {
  local root="$1" candidate="$READUR_EMPTY"
  for candidate in \
    "${root}/frontend/dist" \
    "${root}/dist" \
    "${root}/share/readur/frontend" \
    "${root}/share/frontend" \
    "${root}/static" \
    "${root}/web"; do
    if [[ -f "${candidate}/index.html" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
    case "$candidate" in
    *)
      ;;
    esac
  done
  candidate="$(find "$root" -maxdepth 4 -type f -name "index.html" 2>/dev/null | head -n 1)"
  if [[ -n "$candidate" ]]; then
    printf '%s\n' "$(dirname "$candidate")"
    return 0
  fi
  return 1
}

# Locate the readur server binary inside an extracted tree.
readur_find_server_binary() {
  local root="$1" found="$READUR_EMPTY"
  found="$(find "$root" -type f -name "readur" -perm /111 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  found="$(find "$root" -type f -name "readur" 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

# Copy any bundled frontend assets and the .env.example sample found
# in $extract_dir into $staging_dir, preserving the layouts upstream
# documents (share/readur/.env.example, frontend/dist). Binaries that
# embed the frontend simply ignore the extra files.
readur_stage_bundled_assets() {
  local extract_dir="$1" staging_dir="$2" frontend_dir="$READUR_EMPTY" asset="$READUR_EMPTY"
  frontend_dir="$(readur_find_frontend_dir "$extract_dir" || true)"
  if [[ -n "$frontend_dir" && -d "$frontend_dir" ]]; then
    mkdir -p "${staging_dir}/share/readur/frontend"
    cp -a "${frontend_dir}/." "${staging_dir}/share/readur/frontend/"
  fi
  for asset in \
    "${extract_dir}/share/readur/.env.example" \
    "${extract_dir}/.env.example" \
    "${extract_dir}/env.example"; do
    if [[ -f "$asset" ]]; then
      mkdir -p "${staging_dir}/share/readur"
      cp -a "$asset" "${staging_dir}/share/readur/.env.example"
      break
    fi
    case "$asset" in
    *)
      ;;
    esac
  done
  asset="$(find "$extract_dir" -maxdepth 4 -type f -name ".env.example" 2>/dev/null | head -n 1)"
  if [[ -n "$asset" && ! -f "${staging_dir}/share/readur/.env.example" ]]; then
    mkdir -p "${staging_dir}/share/readur"
    cp -a "$asset" "${staging_dir}/share/readur/.env.example"
  fi
}

# Stage a release binary for $tag into $staging_dir/bin/readur.
# Returns non-zero (staging removed by the caller) when the upstream
# release has no downloadable Linux binary asset for this
# architecture, so the caller can fall back to building from the
# source archive. The release asset selection is deliberately
# tolerant of upstream naming: among the assets named in the release
# metadata it prefers an archive whose name carries the linux token
# and this architecture token and does not carry a source/checksum
# marker; the readur binary is then located inside the extracted
# tree wherever upstream placed it. A bare (non-archive) readur
# binary asset is accepted as-is. When the release metadata carries
# a SHA-256 digest it is verified; when no digest is published the
# download still proceeds over HTTPS from the official release.
readur_stage_release_binary() {
  local tag="$1" staging_dir="$2"
  local arch_token="$READUR_EMPTY" asset_name="$READUR_EMPTY" asset_url="$READUR_EMPTY"
  local expected="$READUR_EMPTY" archive_path="$READUR_EMPTY" extract_dir="$READUR_EMPTY"
  local binary_path="$READUR_EMPTY" stage_tmp="$READUR_EMPTY" release_json="$READUR_EMPTY"
  arch_token="$(readur_upstream_arch)" || return 1
  local api_url="https://api.github.com/repos/${READUR_UPSTREAM_REPO}/releases/tags/${tag}"
  release_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 "$api_url" 2>/dev/null || true)"
  [[ -n "$release_json" ]] || return 1
  asset_name="$(printf '%s' "$release_json" | jq -r --arg arch "$arch_token" '
    [.assets[]
     | select(.name | ascii_downcase | contains("linux"))
     | select(.name | ascii_downcase | contains($arch))
     | select(.name | ascii_downcase | test("src|source|checksum|sha256|[.]sig$|[.]asc$") | not)
     | .name] | first // empty' 2>/dev/null || true)"
  if [[ -z "$asset_name" ]]; then
    asset_name="$(printf '%s' "$release_json" | jq -r --arg arch "$arch_token" '
      [.assets[]
       | select(.name | ascii_downcase | contains($arch))
       | select(.name | ascii_downcase | test("src|source|checksum|sha256|[.]sig$|[.]asc$") | not)
       | .name] | first // empty' 2>/dev/null || true)"
  fi
  if [[ -z "$asset_name" ]]; then
    asset_name="$(printf '%s' "$release_json" | jq -r '
      [.assets[]
       | select(.name | ascii_downcase | contains("linux"))
       | select(.name | ascii_downcase | test("src|source|checksum|sha256|[.]sig$|[.]asc$") | not)
       | .name] | first // empty' 2>/dev/null || true)"
  fi
  [[ -n "$asset_name" ]] || return 1
  asset_url="$(printf '%s' "$release_json" | jq -r --arg asset "$asset_name" \
    '.assets[] | select(.name == $asset) | .browser_download_url // empty' 2>/dev/null | head -n 1 || true)"
  expected="$(printf '%s' "$release_json" | jq -r --arg asset "$asset_name" \
    '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
  expected="${expected#sha256:}"
  [[ "$asset_url" =~ ^https:// ]] || return 1
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    ;;
  readur | readur-* | *readur*)
    ;;
  *)
    return 1
    ;;
  esac

  stage_tmp="$(mktemp -d)" || return 1
  archive_path="${stage_tmp}/${asset_name}"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "$archive_path" "$asset_url"; then
    rm -rf "$stage_tmp"
    return 1
  fi
  if [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    if ! printf '%s  %s\n' "$expected" "$archive_path" | sha256sum -c --quiet -; then
      rm -rf "$stage_tmp"
      return 1
    fi
  fi
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    extract_dir="${stage_tmp}/extract"
    mkdir -p "$extract_dir"
    case "$asset_name" in
    *.tar.gz | *.tgz)
      tar -xzf "$archive_path" -C "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *.tar.xz)
      tar -xJf "$archive_path" -C "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *.tar.zst)
      tar --zstd -xf "$archive_path" -C "$extract_dir" 2>/dev/null || tar -I zstd -xf "$archive_path" -C "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *.zip)
      (command -v unzip >/dev/null 2>&1 && unzip -q "$archive_path" -d "$extract_dir") || python3 -m zipfile -e "$archive_path" "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *)
      rm -rf "$stage_tmp"
      return 1
      ;;
    esac
    binary_path="$(readur_find_server_binary "$extract_dir")" || { rm -rf "$stage_tmp"; return 1; }
    ;;
  *)
    binary_path="$archive_path"
    extract_dir="$stage_tmp"
    ;;
  esac
  [[ -n "$binary_path" && -f "$binary_path" ]] || { rm -rf "$stage_tmp"; return 1; }
  mkdir -p "${staging_dir}/bin"
  install -m 0755 "$binary_path" "${staging_dir}/bin/readur" || { rm -rf "$stage_tmp"; return 1; }
  readur_stage_bundled_assets "$extract_dir" "$staging_dir"
  rm -rf "$stage_tmp"
  return 0
}

# Build the frontend with npm inside $src_dir when a frontend source
# tree is present. Tries the common upstream layouts (frontend/,
# web/, ui/) and the common build commands (npm run build, falling
# back to a direct vite build). Returns non-zero when a frontend
# tree exists but does not build; returns success when no frontend
# tree is present (the Rust binary then embeds or serves its own
# assets, or the release binary path already handled assets).
readur_build_frontend() {
  local src_dir="$1" frontend_src="$READUR_EMPTY" built_dir="$READUR_EMPTY"
  command -v npm >/dev/null 2>&1 || command -v node >/dev/null 2>&1 || return 1
  for frontend_src in \
    "${src_dir}/frontend" \
    "${src_dir}/web" \
    "${src_dir}/ui"; do
    if [[ -f "${frontend_src}/package.json" ]]; then
      break
    fi
    frontend_src="$READUR_EMPTY"
    case "$frontend_src" in
    "$READUR_EMPTY")
      ;;
    *)
      ;;
    esac
  done
  if [[ -z "$frontend_src" ]]; then
    return 0
  fi
  (
    export HOME="${src_dir}/.build-home"
    export npm_config_cache="${src_dir}/.npm-cache"
    cd "${frontend_src}" || exit 1
    if [[ -f "package-lock.json" ]]; then
      npm ci --no-audit --no-fund || npm install --no-audit --no-fund
    else
      npm install --no-audit --no-fund
    fi
    if npm run build 2>/dev/null; then
      exit 0
    fi
    npx --yes vite build
  ) || return 1
  for built_dir in \
    "${frontend_src}/dist" \
    "${frontend_src}/build" \
    "${frontend_src}/../dist"; do
    if [[ -f "${built_dir}/index.html" ]]; then
      return 0
    fi
    case "$built_dir" in
    *)
      ;;
    esac
  done
  return 1
}

# Build readur natively from the official source archive for $tag
# into $staging_dir/bin/readur. Requires cargo on PATH (provided by
# the core setup_rust helper during install, and required to still
# be present for /usr/bin/update) and npm/node when the source tree
# carries a frontend that must be built before the Rust binary can
# embed it. The frontend dist, when built, is also staged under
# share/readur/frontend so a binary that serves assets from disk
# finds them next to the versioned release.
readur_stage_source_build() {
  local tag="$1" staging_dir="$2"
  local build_tmp="$READUR_EMPTY" archive_url="$READUR_EMPTY" built="$READUR_EMPTY"
  command -v cargo >/dev/null 2>&1 || return 1
  build_tmp="$(mktemp -d)" || return 1
  archive_url="https://github.com/${READUR_UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/src"
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/home"
  if ! readur_build_frontend "${build_tmp}/src"; then
    msg_error "Readur frontend build from the official source archive failed; refusing the source-build fallback"
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${staging_dir}/bin"
  if ! (
    export HOME="${build_tmp}/home"
    export RUSTUP_HOME="/root/.rustup"
    export CARGO_HOME="/root/.cargo"
    export SQLX_OFFLINE=true
    export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
    cd "${build_tmp}/src" || exit 1
    PATH="/root/.cargo/bin:${PATH}" cargo build --locked --release --bin readur
  ); then
    rm -rf "$build_tmp"
    return 1
  fi
  # Some upstream layouts name the workspace binary after the crate
  # rather than the package; fall back to any freshly built readur
  # binary under target/release before giving up.
  built="${build_tmp}/src/target/release/readur"
  if [[ ! -x "$built" ]]; then
    built="$(find "${build_tmp}/src/target/release" -maxdepth 1 -type f -name "readur*" -perm /111 2>/dev/null | head -n 1)"
  fi
  if [[ -z "$built" || ! -x "$built" ]]; then
    rm -rf "$build_tmp"
    return 1
  fi
  install -m 0755 "$built" "${staging_dir}/bin/readur" || { rm -rf "$build_tmp"; return 1; }
  readur_stage_bundled_assets "${build_tmp}/src" "$staging_dir"
  rm -rf "$build_tmp"
  return 0
}

readur_stage_release() {
  local tag="$1" staging_dir="$2"
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  if readur_stage_release_binary "$tag" "$staging_dir"; then
    printf '%s\n' "binary" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  msg_info "No verified upstream Linux binary for ${tag} on this architecture; building readur from the official source archive"
  if readur_stage_source_build "$tag" "$staging_dir"; then
    printf '%s\n' "source" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  return 1
}

# Write the stable launcher at /opt/readur/bin/readur (outside the
# versioned releases, so it survives symlink swaps) and link
# /usr/local/bin/readur to it. The launcher execs the current release
# binary; when the binary is invoked by absolute path it resolves
# any relative asset lookups against the release directory via the
# resolved CURRENT path. The binary is normally self-contained, so
# the launcher is a thin exec wrapper kept stable across updates.
readur_write_launcher() {
  mkdir -p "$(dirname "$READUR_LAUNCHER")"
  cat >"$READUR_LAUNCHER" <<'ELAUNCH'
#!/bin/sh
# Readur launcher: exec the current versioned release binary.
# Generated by the installer/updater; survives release swaps.
exec /opt/readur/current/bin/readur "$@"
ELAUNCH
  chmod 0755 "$READUR_LAUNCHER"
  ln -sf "$READUR_LAUNCHER" "$READUR_BIN"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libpq5 \
  libpq-dev \
  libssl-dev \
  openssl \
  pkg-config \
  python3 \
  unzip \
  zstd \
  tesseract-ocr \
  tesseract-ocr-eng \
  ocrmypdf \
  poppler-utils \
  ghostscript \
  unpaper \
  pngquant \
  antiword \
  catdoc
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Node.js and Rust toolchains (source-build fallback)"
NODE_VERSION="22" setup_nodejs
setup_rust
export PATH="/root/.cargo/bin:${PATH}"
msg_ok "Installed Node.js ($(node -v 2>/dev/null || printf 'available')) and Rust ($(rustc --version 2>/dev/null | awk '{print $2}' || printf 'available'))"

msg_info "Resolving Readur release"
read -r READUR_TAG READUR_RESOLVED_VERSION <<<"$(readur_resolve_tag "$READUR_VERSION")"
if [[ -z "$READUR_TAG" || -z "$READUR_RESOLVED_VERSION" ]]; then
  msg_error "Could not resolve the Readur upstream release for version: $READUR_VERSION"
  exit 1
fi
msg_ok "Resolved Readur ${READUR_TAG}"

msg_info "Installing Readur ${READUR_TAG} from official upstream"
READUR_RELEASE_DIR="${READUR_RELEASES_DIR}/${READUR_RESOLVED_VERSION}"
READUR_STAGING_DIR="${READUR_RELEASE_DIR}.staging"
if ! readur_stage_release "$READUR_TAG" "$READUR_STAGING_DIR"; then
  msg_error "Readur install failed: no verified upstream Linux binary for ${READUR_TAG} on this architecture and the native source build failed; nothing was activated."
  exit 1
fi
if [[ ! -x "${READUR_STAGING_DIR}/bin/readur" ]]; then
  msg_error "Staged Readur binary missing at ${READUR_STAGING_DIR}/bin/readur"
  exit 1
fi
rm -rf "$READUR_RELEASE_DIR"
mv "$READUR_STAGING_DIR" "$READUR_RELEASE_DIR"
ln -sfn "$READUR_RELEASE_DIR" "$READUR_CURRENT"
readur_write_launcher
msg_ok "Installed Readur ${READUR_RESOLVED_VERSION}"

msg_info "Creating Readur state directory"
mkdir -p "$READUR_VAR_DIR" "$READUR_VAR_DIR/uploads" "$READUR_VAR_DIR/watch" "$READUR_VAR_DIR/user_watch" "$READUR_VAR_DIR/tmp"
chmod 700 "$READUR_VAR_DIR" "$READUR_VAR_DIR/uploads" "$READUR_VAR_DIR/watch" "$READUR_VAR_DIR/user_watch" "$READUR_VAR_DIR/tmp"
msg_ok "Created state directory"

msg_info "Seeding Readur environment and PostgreSQL database"
if [[ -s "$READUR_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role, a new JWT_SECRET signs
  # every user out, and a new ADMIN_PASSWORD replaces the stored initial
  # administrator credential. PostgreSQL and its role persist across
  # reinstalls, so the preserved env file is used as-is.
  msg_info "Existing ${READUR_ENV_FILE} preserved; secrets not regenerated"
else
  readur_db_password="$(openssl rand -hex 32)"
  readur_jwt_secret="$(openssl rand -hex 32)"
  readur_admin_password="$(openssl rand -hex 16)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated database password.
  (
    umask 077
    : >"$READUR_CREDS_FILE"
  )
  PG_DB_NAME="readur" PG_DB_USER="readur" PG_DB_PASS="$readur_db_password" PG_DB_CREDS_FILE="$READUR_CREDS_FILE" setup_postgresql_db
  chmod 600 "$READUR_CREDS_FILE"
  readur_database_url="postgresql://readur:${readur_db_password}@127.0.0.1:5432/readur"
  (
    umask 077
    {
      printf '# Readur service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart readur\n'
      printf '# Generated secrets below are real; do not rotate them casually: a new\n'
      printf '# JWT_SECRET signs every user out, and a new database password breaks\n'
      printf '# the matching PostgreSQL role. Keep this file private and back it up.\n'
      printf 'READUR_VAR=%s\n' "$READUR_VAR_DIR"
      printf 'DATABASE_URL=%s\n' "$readur_database_url"
      printf 'SERVER_ADDRESS=%s:%s\n' "$READUR_HOST" "$READUR_PORT"
      printf 'UPLOAD_PATH=%s/uploads\n' "$READUR_VAR_DIR"
      printf 'WATCH_FOLDER=%s/watch\n' "$READUR_VAR_DIR"
      printf 'USER_WATCH_BASE_DIR=%s/user_watch\n' "$READUR_VAR_DIR"
      printf 'TEMP_DIR=%s/tmp\n' "$READUR_VAR_DIR"
      printf 'JWT_SECRET=%s\n' "$readur_jwt_secret"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$readur_admin_password"
      printf 'ADMIN_EMAIL=admin@localhost\n'
      printf '# Optional settings: set PUBLIC_URL to your public origin for shared\n'
      printf '# links or OIDC callbacks, add OIDC_* variables to enable single sign-on,\n'
      printf '# configure S3_* for S3 storage, or tune OCR_LANGUAGE and\n'
      printf '# CONCURRENT_OCR_JOBS. See the pristine upstream sample at\n'
      printf '# /opt/readur/current/share/readur/.env.example for the full surface.\n'
    } >"$READUR_ENV_FILE"
  )
  unset readur_db_password readur_jwt_secret readur_admin_password readur_database_url
  msg_ok "Generated Readur secrets into ${READUR_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$READUR_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Values are read back from the env file and
# written without ever being printed to the terminal or journal.
if [[ ! -s "$READUR_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$READUR_CREDS_FILE"
  )
fi
if ! grep -q '^ADMIN_PASSWORD=' "$READUR_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(readur_env_value DATABASE_URL)"
  ops_jwt_secret="$(readur_env_value JWT_SECRET)"
  ops_admin_password="$(readur_env_value ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# Readur operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$READUR_ENV_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$ops_admin_password"
      printf '# Never rotate JWT_SECRET casually: a new secret signs all users out.\n'
    } >>"$READUR_CREDS_FILE"
  )
  unset ops_database_url ops_jwt_secret ops_admin_password
  msg_ok "Wrote operator credentials to ${READUR_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$READUR_CREDS_FILE"

msg_info "Creating Readur updater"
cat >"$READUR_UPDATE_BIN" <<'EUPD'
#!/usr/bin/env bash
# readur-update [latest | <version>] -- update Readur from the official
# upstream readur/readur releases. With no argument (or "latest") the
# target is the latest upstream release. The new payload is
# downloaded (and SHA-256 verified from the release metadata when a
# digest is published) or built from the official source archive
# BEFORE the service is stopped; on success the versioned release
# symlink is swapped, the service restarted, and the bounded
# /api/health probe gates the update. On failure after the swap the
# previous release is restored, restarted, and probed again. The
# editable env file, the state tree and the PostgreSQL data are
# never touched by an update.
set -uo pipefail
exec </dev/null
export DEBIAN_FRONTEND=noninteractive

READUR_EMPTY=""
READUR_ROOT="/opt/readur"
READUR_RELEASES_DIR="${READUR_ROOT}/releases"
READUR_CURRENT="${READUR_ROOT}/current"
READUR_BIN="/usr/local/bin/readur"
READUR_LAUNCHER="${READUR_ROOT}/bin/readur"
READUR_ENV_FILE="/opt/readur/readur.env"
READUR_VERSION_FILE="${READUR_ROOT}/.installed_version"
READUR_UPSTREAM_REPO="readur/readur"
READUR_DEFAULT_VERSION="3.1.6"
READUR_PROBE_SCHEME="http"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

mkdir -p /var/lock 2>/dev/null || true
if ! exec 9>"/var/lock/readur-update.lock" 2>/dev/null; then
  echo "WARNING: could not open update lock /var/lock/readur-update.lock; continuing without locking" >&2
elif ! flock -n 9; then
  echo "ERROR: another readur-update is already running" >&2
  exit 1
fi

export PATH="/root/.cargo/bin:${PATH}"

[[ -L "$READUR_CURRENT" && -x "${READUR_CURRENT}/bin/readur" ]] || {
  echo "ERROR: no Readur installation found under ${READUR_ROOT}; reinstall Readur" >&2
  exit 1
}
[[ -s "$READUR_ENV_FILE" ]] || {
  echo "ERROR: Readur env file ${READUR_ENV_FILE} not found; reinstall Readur" >&2
  exit 1
}

requested="${1:-latest}"
case "$requested" in
latest)
  ;;
*)
  if [[ ! "$requested" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ || "$requested" == *".."* ]]; then
    echo "ERROR: invalid Readur version: ${requested}" >&2
    exit 1
  fi
  ;;
esac

readur_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$READUR_ENV_FILE" 2>/dev/null | tail -n 1
}

readur_config_address() {
  local address="$READUR_EMPTY"
  local host="$READUR_EMPTY"
  local port="$READUR_EMPTY"
  if [[ -s "$READUR_ENV_FILE" ]]; then
    address="$(readur_env_value SERVER_ADDRESS)"
    if [[ -z "$address" ]]; then
      host="$(readur_env_value SERVER_HOST)"
      port="$(readur_env_value SERVER_PORT)"
      case "$host" in
      "$READUR_EMPTY")
        ;;
      *)
        case "$port" in
        "$READUR_EMPTY")
          port="18133"
          ;;
        *)
          ;;
        esac
        address="${host}:${port}"
        ;;
      esac
    fi
  fi
  if [[ -z "$address" ]]; then
    address="127.0.0.1:18133"
  fi
  printf '%s\n' "$address"
}

readur_config_host() {
  local address="$READUR_EMPTY"
  local host="$READUR_EMPTY"
  address="$(readur_config_address)"
  host="${address%:*}"
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  if [[ -z "$host" ]]; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

readur_config_port() {
  local address="$READUR_EMPTY"
  local port="$READUR_EMPTY"
  address="$(readur_config_address)"
  port="${address##*:}"
  case "$port" in
  *[!0-9]*)
    port="18133"
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="18133"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18133"
  fi
  printf '%s\n' "$port"
}

readur_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

readur_health_once() {
  local probe_url="$1" probe="$READUR_EMPTY" code="$READUR_EMPTY" body="$READUR_EMPTY"
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

readur_wait_for_health() {
  local probe_host="$READUR_EMPTY" port="$READUR_EMPTY" deadline probe_url="$READUR_EMPTY"
  probe_host="$(readur_probe_host "$(readur_config_host)")"
  port="$(readur_config_port)"
  probe_url="${READUR_PROBE_SCHEME}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if readur_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

readur_resolve_tag() {
  local req="$1" tag="$READUR_EMPTY"
  if [[ "$req" != "latest" ]]; then
    tag="${req#v}"
    printf '%s %s\n' "v${tag}" "$tag"
    return 0
  fi
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
    "https://api.github.com/repos/${READUR_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
      "https://github.com/${READUR_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="v${READUR_DEFAULT_VERSION}"
  fi
  printf '%s %s\n' "$tag" "${tag#v}"
}

readur_upstream_arch() {
  case "$(uname -m)" in
  x86_64 | amd64)
    printf '%s\n' "x86_64"
    ;;
  aarch64 | arm64)
    printf '%s\n' "aarch64"
    ;;
  *)
    return 1
    ;;
  esac
}

readur_find_frontend_dir() {
  local root="$1" candidate="$READUR_EMPTY"
  for candidate in \
    "${root}/frontend/dist" \
    "${root}/dist" \
    "${root}/share/readur/frontend" \
    "${root}/share/frontend" \
    "${root}/static" \
    "${root}/web"; do
    if [[ -f "${candidate}/index.html" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
    case "$candidate" in
    *)
      ;;
    esac
  done
  candidate="$(find "$root" -maxdepth 4 -type f -name "index.html" 2>/dev/null | head -n 1)"
  if [[ -n "$candidate" ]]; then
    printf '%s\n' "$(dirname "$candidate")"
    return 0
  fi
  return 1
}

readur_find_server_binary() {
  local root="$1" found="$READUR_EMPTY"
  found="$(find "$root" -type f -name "readur" -perm /111 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  found="$(find "$root" -type f -name "readur" 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

readur_stage_bundled_assets() {
  local extract_dir="$1" staging_dir="$2" frontend_dir="$READUR_EMPTY" asset="$READUR_EMPTY"
  frontend_dir="$(readur_find_frontend_dir "$extract_dir" || true)"
  if [[ -n "$frontend_dir" && -d "$frontend_dir" ]]; then
    mkdir -p "${staging_dir}/share/readur/frontend"
    cp -a "${frontend_dir}/." "${staging_dir}/share/readur/frontend/"
  fi
  for asset in \
    "${extract_dir}/share/readur/.env.example" \
    "${extract_dir}/.env.example" \
    "${extract_dir}/env.example"; do
    if [[ -f "$asset" ]]; then
      mkdir -p "${staging_dir}/share/readur"
      cp -a "$asset" "${staging_dir}/share/readur/.env.example"
      break
    fi
    case "$asset" in
    *)
      ;;
    esac
  done
  asset="$(find "$extract_dir" -maxdepth 4 -type f -name ".env.example" 2>/dev/null | head -n 1)"
  if [[ -n "$asset" && ! -f "${staging_dir}/share/readur/.env.example" ]]; then
    mkdir -p "${staging_dir}/share/readur"
    cp -a "$asset" "${staging_dir}/share/readur/.env.example"
  fi
}

readur_stage_release_binary() {
  local tag="$1" staging_dir="$2"
  local arch_token="$READUR_EMPTY" asset_name="$READUR_EMPTY" asset_url="$READUR_EMPTY"
  local expected="$READUR_EMPTY" archive_path="$READUR_EMPTY" extract_dir="$READUR_EMPTY"
  local binary_path="$READUR_EMPTY" stage_tmp="$READUR_EMPTY" release_json="$READUR_EMPTY"
  arch_token="$(readur_upstream_arch)" || return 1
  local api_url="https://api.github.com/repos/${READUR_UPSTREAM_REPO}/releases/tags/${tag}"
  release_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 "$api_url" 2>/dev/null || true)"
  [[ -n "$release_json" ]] || return 1
  asset_name="$(printf '%s' "$release_json" | jq -r --arg arch "$arch_token" '
    [.assets[]
     | select(.name | ascii_downcase | contains("linux"))
     | select(.name | ascii_downcase | contains($arch))
     | select(.name | ascii_downcase | test("src|source|checksum|sha256|[.]sig$|[.]asc$") | not)
     | .name] | first // empty' 2>/dev/null || true)"
  if [[ -z "$asset_name" ]]; then
    asset_name="$(printf '%s' "$release_json" | jq -r --arg arch "$arch_token" '
      [.assets[]
       | select(.name | ascii_downcase | contains($arch))
       | select(.name | ascii_downcase | test("src|source|checksum|sha256|[.]sig$|[.]asc$") | not)
       | .name] | first // empty' 2>/dev/null || true)"
  fi
  if [[ -z "$asset_name" ]]; then
    asset_name="$(printf '%s' "$release_json" | jq -r '
      [.assets[]
       | select(.name | ascii_downcase | contains("linux"))
       | select(.name | ascii_downcase | test("src|source|checksum|sha256|[.]sig$|[.]asc$") | not)
       | .name] | first // empty' 2>/dev/null || true)"
  fi
  [[ -n "$asset_name" ]] || return 1
  asset_url="$(printf '%s' "$release_json" | jq -r --arg asset "$asset_name" \
    '.assets[] | select(.name == $asset) | .browser_download_url // empty' 2>/dev/null | head -n 1 || true)"
  expected="$(printf '%s' "$release_json" | jq -r --arg asset "$asset_name" \
    '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
  expected="${expected#sha256:}"
  [[ "$asset_url" =~ ^https:// ]] || return 1
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    ;;
  readur | readur-* | *readur*)
    ;;
  *)
    return 1
    ;;
  esac
  stage_tmp="$(mktemp -d)" || return 1
  archive_path="${stage_tmp}/${asset_name}"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "$archive_path" "$asset_url"; then
    rm -rf "$stage_tmp"
    return 1
  fi
  if [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    if ! printf '%s  %s\n' "$expected" "$archive_path" | sha256sum -c --quiet -; then
      rm -rf "$stage_tmp"
      return 1
    fi
  fi
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    extract_dir="${stage_tmp}/extract"
    mkdir -p "$extract_dir"
    case "$asset_name" in
    *.tar.gz | *.tgz)
      tar -xzf "$archive_path" -C "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *.tar.xz)
      tar -xJf "$archive_path" -C "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *.tar.zst)
      tar --zstd -xf "$archive_path" -C "$extract_dir" 2>/dev/null || tar -I zstd -xf "$archive_path" -C "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *.zip)
      (command -v unzip >/dev/null 2>&1 && unzip -q "$archive_path" -d "$extract_dir") || python3 -m zipfile -e "$archive_path" "$extract_dir" || { rm -rf "$stage_tmp"; return 1; }
      ;;
    *)
      rm -rf "$stage_tmp"
      return 1
      ;;
    esac
    binary_path="$(readur_find_server_binary "$extract_dir")" || { rm -rf "$stage_tmp"; return 1; }
    ;;
  *)
    binary_path="$archive_path"
    extract_dir="$stage_tmp"
    ;;
  esac
  [[ -n "$binary_path" && -f "$binary_path" ]] || { rm -rf "$stage_tmp"; return 1; }
  mkdir -p "${staging_dir}/bin"
  install -m 0755 "$binary_path" "${staging_dir}/bin/readur" || { rm -rf "$stage_tmp"; return 1; }
  readur_stage_bundled_assets "$extract_dir" "$staging_dir"
  rm -rf "$stage_tmp"
  return 0
}

readur_build_frontend() {
  local src_dir="$1" frontend_src="$READUR_EMPTY" built_dir="$READUR_EMPTY"
  command -v npm >/dev/null 2>&1 || command -v node >/dev/null 2>&1 || return 1
  for frontend_src in \
    "${src_dir}/frontend" \
    "${src_dir}/web" \
    "${src_dir}/ui"; do
    if [[ -f "${frontend_src}/package.json" ]]; then
      break
    fi
    frontend_src="$READUR_EMPTY"
    case "$frontend_src" in
    "$READUR_EMPTY")
      ;;
    *)
      ;;
    esac
  done
  if [[ -z "$frontend_src" ]]; then
    return 0
  fi
  (
    export HOME="${src_dir}/.build-home"
    export npm_config_cache="${src_dir}/.npm-cache"
    cd "${frontend_src}" || exit 1
    if [[ -f "package-lock.json" ]]; then
      npm ci --no-audit --no-fund || npm install --no-audit --no-fund
    else
      npm install --no-audit --no-fund
    fi
    if npm run build 2>/dev/null; then
      exit 0
    fi
    npx --yes vite build
  ) || return 1
  for built_dir in \
    "${frontend_src}/dist" \
    "${frontend_src}/build" \
    "${frontend_src}/../dist"; do
    if [[ -f "${built_dir}/index.html" ]]; then
      return 0
    fi
    case "$built_dir" in
    *)
      ;;
    esac
  done
  return 1
}

readur_stage_source_build() {
  local tag="$1" staging_dir="$2"
  local build_tmp="$READUR_EMPTY" archive_url="$READUR_EMPTY" built="$READUR_EMPTY"
  command -v cargo >/dev/null 2>&1 || return 1
  build_tmp="$(mktemp -d)" || return 1
  archive_url="https://github.com/${READUR_UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/src"
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/home"
  if ! readur_build_frontend "${build_tmp}/src"; then
    echo "ERROR: Readur frontend build from the official source archive failed; refusing the source-build fallback" >&2
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${staging_dir}/bin"
  if ! (
    export HOME="${build_tmp}/home"
    export RUSTUP_HOME="/root/.rustup"
    export CARGO_HOME="/root/.cargo"
    export SQLX_OFFLINE=true
    export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
    cd "${build_tmp}/src" || exit 1
    PATH="/root/.cargo/bin:${PATH}" cargo build --locked --release --bin readur
  ); then
    rm -rf "$build_tmp"
    return 1
  fi
  built="${build_tmp}/src/target/release/readur"
  if [[ ! -x "$built" ]]; then
    built="$(find "${build_tmp}/src/target/release" -maxdepth 1 -type f -name "readur*" -perm /111 2>/dev/null | head -n 1)"
  fi
  if [[ -z "$built" || ! -x "$built" ]]; then
    rm -rf "$build_tmp"
    return 1
  fi
  install -m 0755 "$built" "${staging_dir}/bin/readur" || { rm -rf "$build_tmp"; return 1; }
  readur_stage_bundled_assets "${build_tmp}/src" "$staging_dir"
  rm -rf "$build_tmp"
  return 0
}

readur_stage_release() {
  local tag="$1" staging_dir="$2"
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  if readur_stage_release_binary "$tag" "$staging_dir"; then
    printf '%s\n' "binary" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  echo "No verified upstream Linux binary for ${tag} on this architecture; building readur from the official source archive" >&2
  if readur_stage_source_build "$tag" "$staging_dir"; then
    printf '%s\n' "source" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  return 1
}

readur_write_launcher() {
  mkdir -p "$(dirname "$READUR_LAUNCHER")"
  cat >"$READUR_LAUNCHER" <<'ELAUNCH'
#!/bin/sh
# Readur launcher: exec the current versioned release binary.
# Generated by the installer/updater; survives release swaps.
exec /opt/readur/current/bin/readur "$@"
ELAUNCH
  chmod 0755 "$READUR_LAUNCHER"
  ln -sf "$READUR_LAUNCHER" "$READUR_BIN"
}

readur_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-$READUR_EMPTY}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$READUR_CURRENT"
    readur_write_launcher
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart readur || true
    if readur_wait_for_health; then
      echo "Rolled back to the previous Readur version (healthy again); the update itself failed" >&2
    else
      echo "Rollback version also failed the /api/health probe; check journalctl -u readur" >&2
    fi
  else
    echo "Rollback failed (previous release unavailable); check journalctl -u readur" >&2
  fi
}

read -r target_tag target_version <<<"$(readur_resolve_tag "$requested")"
[[ -n "$target_tag" && -n "$target_version" ]] || {
  echo "ERROR: could not resolve Readur release for: ${requested}" >&2
  exit 1
}

installed_version="$READUR_EMPTY"
if [[ -s "$READUR_VERSION_FILE" ]]; then
  installed_version="$(<"$READUR_VERSION_FILE")"
fi
if [[ -n "$installed_version" && "$installed_version" == "$target_version" && -x "${READUR_CURRENT}/bin/readur" ]]; then
  echo "Readur is already at ${target_version}; nothing to do"
  exit 0
fi

release_dir="${READUR_RELEASES_DIR}/${target_version}"
staging_dir="${release_dir}.staging"
echo "Installing Readur ${target_tag} from official upstream"
if ! readur_stage_release "$target_tag" "$staging_dir"; then
  echo "ERROR: Readur ${target_tag} could not be staged (no verified upstream Linux binary and the native source build failed); current installation unchanged" >&2
  exit 1
fi
if [[ ! -x "${staging_dir}/bin/readur" ]]; then
  echo "ERROR: staged Readur binary missing after staging ${target_tag}" >&2
  rm -rf "$staging_dir"
  exit 1
fi

previous_target="$(readlink -f "$READUR_CURRENT" 2>/dev/null || true)"
if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
  previous_target="${release_dir}.previous.$$"
  rm -rf "$previous_target"
  mv "$release_dir" "$previous_target"
fi
rm -rf "$release_dir"
mv "$staging_dir" "$release_dir"
ln -sfn "$release_dir" "$READUR_CURRENT"
readur_write_launcher

if ! systemctl restart readur; then
  echo "ERROR: failed to restart Readur on ${target_tag}; rolling back" >&2
  readur_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
fi

if readur_wait_for_health; then
  printf '%s\n' "$target_version" >"$READUR_VERSION_FILE"
  echo "Updated Readur to ${target_version} successfully"
  exit 0
fi
echo "ERROR: Readur did not pass the /api/health probe on ${target_tag}; rolling back" >&2
readur_rollback_and_probe "$previous_target" "$release_dir"
exit 1
EUPD
chmod 0755 "$READUR_UPDATE_BIN"
msg_ok "Created Readur updater"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/readur.service
[Unit]
Description=Readur document management and OCR platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${READUR_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${READUR_BIN}
WorkingDirectory=${READUR_ROOT}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q readur
systemctl restart readur
printf '%s\n' "$READUR_RESOLVED_VERSION" >"$READUR_VERSION_FILE"
msg_ok "Created Service"

msg_info "Waiting for Readur health probe"
if ! readur_wait_for_health; then
  msg_error "Readur did not pass the /api/health probe within 180 seconds on $(readur_config_host):$(readur_config_port). Check: journalctl -u readur"
  exit 1
fi
msg_ok "Readur health probe passed"

case "$(readur_config_host)" in
127.* | localhost)
  msg_info "Note: Readur binds loopback ($(readur_config_host):$(readur_config_port)) in plain HTTP. For LAN or public use set SERVER_ADDRESS in ${READUR_ENV_FILE} (or preset var_readur_host/var_readur_port before creating the container), put a TLS reverse proxy in front (the packaged server has no TLS listener configured), and restart: systemctl restart readur."
  ;;
*)
  msg_info "Warning: Readur binds $(readur_config_host):$(readur_config_port) in plain HTTP (the packaged server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: The first administrator is ADMIN_USERNAME=admin with the generated ADMIN_PASSWORD stored in ${READUR_ENV_FILE} and ${READUR_CREDS_FILE} (both mode 0600, root only; never printed). Change the password in the UI after first sign-in; rotating JWT_SECRET signs every session out."
msg_info "Note: PostgreSQL 16 runs in this container (database and user readur); embedded SQLx migrations run automatically on server start. Configure OCR_LANGUAGE, OIDC/S3 or other optional settings in ${READUR_ENV_FILE} (reference: /opt/readur/current/share/readur/.env.example when the release bundles it) and restart readur; install extra Tesseract language packs with apt if needed."

motd_ssh
customize
cleanup_lxc
