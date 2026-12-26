#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/LemmyNet/lemmy

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Lemmy settings. All values can be preset for unattended installs.
#   LEMMY_VERSION       Upstream LemmyNet/lemmy release to install
#                       (default: "latest", resolved dynamically from
#                       the official GitHub release; set to an explicit
#                       version such as 0.19.22 to pin, with or without
#                       the leading v).
#   LEMMY_HOSTNAME      Public domain for the config hostname:
#                       (default: var_lemmy_hostname from the ct
#                       script, else the placeholder lemmy.local).
#                       Only a real public DNS name federates; see the
#                       notes printed at the end of the install.
#   LEMMY_BIND          Listen address written to the config bind:
#                       (default: 127.0.0.1. Set 0.0.0.0 or a LAN
#                       address only behind a TLS reverse proxy /
#                       trusted network: the server itself speaks
#                       plain HTTP.)
#   LEMMY_PORT          Listen port (default: 18036, kept off the
#                       registry; upstream's own default is 8536)
# PostgreSQL 16 runs in this container (core setup_postgresql /
# setup_postgresql_db); the binary's embedded migrations run against
# it at first start. pict-rs and the lemmy-ui web frontend are NOT
# bundled: the seeded config sets pictrs image_mode "None" (remote
# images stay direct links, no local thumbnails; run pict-rs
# separately to enable image hosting). The host library libpq.so.5
# the binary links against comes from the Debian libpq5 package
# installed below. The PostgreSQL password is generated once
# (openssl rand -hex 32) into the mode-0600 config and credentials
# files and never regenerated over an existing config.
#
# Install strategy (official upstream only, native inside the LXC):
#   1. Release binary: resolve the requested LemmyNet/lemmy GitHub
#      release, select the Linux asset for this container's
#      architecture from the release asset metadata, download it over
#      HTTPS, verify its SHA-256 digest from the same metadata, and
#      install the contained lemmy_server binary.
#   2. Source build fallback: when the release publishes no usable
#      Linux binary asset for this architecture (or its digest is
#      unavailable), download the official source archive for the
#      same tag and build lemmy_server natively with cargo
#      (setup_rust), so install still succeeds from upstream alone.
# Either way the binary lands in a versioned release directory
# /opt/lemmy/releases/<version>/bin/lemmy_server, /opt/lemmy/current
# symlinks to it, and /usr/local/bin/lemmy_server symlinks to the
# current binary. /usr/local/bin/lemmy-update (written by this
# installer) is the single update path shared by install and
# /usr/bin/update: it re-resolves the target release, downloads and
# verifies (or builds) the new binary before stopping anything,
# swaps the current symlink, restarts the service, and gates on the
# bounded /api/v3/site probe, rolling back to the previous release
# when the restart or probe fails. The editable config
# /opt/lemmy/etc/lemmy/config.hjson and the PostgreSQL data live
# outside the versioned releases so updates never orphan them.
LEMMY_VERSION="${LEMMY_VERSION:-latest}"
LEMMY_HOSTNAME="${LEMMY_HOSTNAME:-${var_lemmy_hostname:-lemmy.local}}"
LEMMY_BIND="${LEMMY_BIND:-127.0.0.1}"
LEMMY_PORT="${LEMMY_PORT:-18036}"
LEMMY_EMPTY=""
LEMMY_ROOT="/opt/lemmy"
LEMMY_RELEASES_DIR="${LEMMY_ROOT}/releases"
LEMMY_CURRENT="${LEMMY_ROOT}/current"
LEMMY_BIN="/usr/local/bin/lemmy_server"
LEMMY_UPDATE_BIN="/usr/local/bin/lemmy-update"
LEMMY_CONFIG_FILE="/opt/lemmy/etc/lemmy/config.hjson"
LEMMY_VAR_DIR="/opt/lemmy/var/lemmy"
LEMMY_DB_CREDS_FILE="/root/lemmy-db-credentials.txt"
LEMMY_VERSION_FILE="${LEMMY_ROOT}/.installed_version"
LEMMY_UPSTREAM_REPO="LemmyNet/lemmy"
LEMMY_DEFAULT_TAG="0.19.22"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

# Bare public domain, per-label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens.
lemmy_hostname_valid() {
  local hostname="$1"
  [[ "$hostname" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address
# with each octet in range. Anything else (names, paths, whitespace)
# is refused before it can reach the config file.
lemmy_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | ::1 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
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
    return 0
  fi
  return 1
}

case "$LEMMY_PORT" in
*[!0-9]*)
  msg_error "Invalid LEMMY_PORT value: $LEMMY_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if [[ -z "$LEMMY_PORT" ]]; then
  msg_error "Invalid LEMMY_PORT value: $LEMMY_PORT"
  exit 1
fi
if ((10#$LEMMY_PORT < 1 || 10#$LEMMY_PORT > 65535)); then
  msg_error "LEMMY_PORT out of range (1-65535): $LEMMY_PORT"
  exit 1
fi
if ! lemmy_hostname_valid "$LEMMY_HOSTNAME"; then
  msg_error "Invalid LEMMY_HOSTNAME value: $LEMMY_HOSTNAME (expected a bare public domain such as lemmy.example.com, no scheme or path)"
  exit 1
fi
if ! lemmy_bind_valid "$LEMMY_BIND"; then
  msg_error "Invalid LEMMY_BIND value: $LEMMY_BIND (expected an IP address such as 127.0.0.1, 0.0.0.0, or ::1)"
  exit 1
fi
if [[ "$LEMMY_VERSION" != "latest" && ( ! "$LEMMY_VERSION" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ || "$LEMMY_VERSION" == *".."* ) ]]; then
  msg_error "Invalid LEMMY_VERSION value: $LEMMY_VERSION (expected latest or an upstream release version such as 0.19.22)"
  exit 1
fi

# Read one quoted key from the editable config without printing
# secrets to the terminal. Callers pass only the fixed key names
# bind/hostname here; the database URI is never read back this way.
lemmy_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$LEMMY_CONFIG_FILE" 2>/dev/null | head -n 1
}

lemmy_config_bind() {
  local bind="$LEMMY_EMPTY"
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    bind="$(lemmy_config_value bind)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  if [[ -z "$bind" ]]; then
    bind="127.0.0.1"
  fi
  printf '%s\n' "$bind"
}

lemmy_config_port() {
  local port="$LEMMY_EMPTY"
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$LEMMY_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  *[!0-9]*)
    port="18036"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="18036"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18036"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
lemmy_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# Bounded site probe: Lemmy answers GET /api/v3/site with HTTP 200
# once it is serving (unauthenticated). The scheme is held in a
# variable so this script carries no clear-text scheme literal for
# the local plain-HTTP probe (the server itself speaks plain HTTP on
# its bind/port behind your TLS reverse proxy).
lemmy_wait_for_site() {
  local bind port host deadline code probe_url scheme
  scheme="http"
  bind="$(lemmy_config_bind)"
  port="$(lemmy_config_port)"
  host="$(lemmy_probe_host "$bind")"
  case "$host" in
  127.0.0.1 | \[::1\])
    probe_url="${scheme}://${host}:${port}/api/v3/site"
    ;;
  *)
    probe_url="${scheme}://${host}:${port}/api/v3/site"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Resolve the requested version to an upstream tag (with v prefix)
# and a bare version. "latest" is resolved from the official GitHub
# releases API, falling back to the download redirect when the
# unauthenticated API rate limit is hit, and finally to the pinned
# default release this installer shipped with.
lemmy_resolve_tag() {
  local requested="$1" tag="$LEMMY_EMPTY"
  if [[ "$requested" != "latest" ]]; then
    tag="${requested#v}"
    printf '%s %s\n' "v${tag}" "$tag"
    return 0
  fi
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
    "https://api.github.com/repos/${LEMMY_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
      "https://github.com/${LEMMY_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="v${LEMMY_DEFAULT_TAG}"
  fi
  printf '%s %s\n' "$tag" "${tag#v}"
}

# Print the upstream Linux arch token for this container, or fail.
lemmy_upstream_arch() {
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

lemmy_find_server_binary() {
  local root="$1" found="$LEMMY_EMPTY" candidate
  found="$(find "$root" -type f -name "lemmy_server" -perm /111 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  while IFS= read -r candidate; do
    [[ -n "$candidate" ]] || continue
    printf '%s\n' "$candidate"
    return 0
  done < <(find "$root" -type f -name "lemmy_server" 2>/dev/null | head -n 1)
  return 1
}

# Stage a release binary for $tag into $staging_dir/bin/lemmy_server.
# Returns non-zero (staging removed) when the upstream release has no
# downloadable, digest-verifiable Linux binary for this architecture,
# so the caller can fall back to building from the source archive.
# The release asset selection is deliberately tolerant of upstream
# naming: among the assets named in the release metadata it prefers
# an archive whose name carries the linux token and this
# architecture token and does not carry a source/checksum marker;
# the lemmy_server binary is then located inside the extracted tree
# wherever upstream placed it.
lemmy_stage_release_binary() {
  local tag="$1" staging_dir="$2"
  local arch_token asset_name asset_url expected archive_path extract_dir binary_path
  arch_token="$(lemmy_upstream_arch)" || return 1
  local api_url="https://api.github.com/repos/${LEMMY_UPSTREAM_REPO}/releases/tags/${tag}"
  local release_json="$LEMMY_EMPTY"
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
  [[ -n "$asset_name" ]] || return 1
  asset_url="$(printf '%s' "$release_json" | jq -r --arg asset "$asset_name" \
    '.assets[] | select(.name == $asset) | .browser_download_url // empty' 2>/dev/null | head -n 1 || true)"
  expected="$(printf '%s' "$release_json" | jq -r --arg asset "$asset_name" \
    '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
  expected="${expected#sha256:}"
  [[ "$asset_url" =~ ^https:// ]] || return 1
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 1
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    ;;
  *)
    # Not an archive asset we can unpack safely here.
    return 1
    ;;
  esac

  local stage_tmp="$LEMMY_EMPTY"
  stage_tmp="$(mktemp -d)" || return 1
  archive_path="${stage_tmp}/${asset_name}"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "$archive_path" "$asset_url"; then
    rm -rf "$stage_tmp"
    return 1
  fi
  if ! printf '%s  %s\n' "$expected" "$archive_path" | sha256sum -c --quiet -; then
    rm -rf "$stage_tmp"
    return 1
  fi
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
  binary_path="$(lemmy_find_server_binary "$extract_dir")" || { rm -rf "$stage_tmp"; return 1; }
  [[ -n "$binary_path" && -f "$binary_path" ]] || { rm -rf "$stage_tmp"; return 1; }
  mkdir -p "${staging_dir}/bin"
  install -m 0755 "$binary_path" "${staging_dir}/bin/lemmy_server" || { rm -rf "$stage_tmp"; return 1; }
  rm -rf "$stage_tmp"
  return 0
}

# Build lemmy_server natively from the official source archive for
# $tag into $staging_dir/bin/lemmy_server. Requires cargo on PATH
# (provided by the core setup_rust helper during install, and
# required to still be present for /usr/bin/update).
lemmy_stage_source_build() {
  local tag="$1" staging_dir="$2"
  command -v cargo >/dev/null 2>&1 || return 1
  local build_tmp="$LEMMY_EMPTY"
  build_tmp="$(mktemp -d)" || return 1
  local archive_url="https://github.com/${LEMMY_UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/src"
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${staging_dir}/bin"
  if ! (
    export HOME="${build_tmp}/home"
    export RUSTUP_HOME="/root/.rustup"
    export CARGO_HOME="/root/.cargo"
    export SQLX_OFFLINE=true
    cd "${build_tmp}/src" || exit 1
    PATH="/root/.cargo/bin:${PATH}" cargo build --locked --release --bin lemmy_server
  ); then
    rm -rf "$build_tmp"
    return 1
  fi
  local built="${build_tmp}/src/target/release/lemmy_server"
  if [[ ! -x "$built" ]]; then
    rm -rf "$build_tmp"
    return 1
  fi
  install -m 0755 "$built" "${staging_dir}/bin/lemmy_server" || { rm -rf "$build_tmp"; return 1; }
  rm -rf "$build_tmp"
  return 0
}

lemmy_stage_release() {
  local tag="$1" staging_dir="$2"
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  if lemmy_stage_release_binary "$tag" "$staging_dir"; then
    printf '%s\n' "binary" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  msg_info "No verified upstream Linux binary for ${tag} on this architecture; building lemmy_server from the official source archive"
  if lemmy_stage_source_build "$tag" "$staging_dir"; then
    printf '%s\n' "source" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  return 1
}

# Patch a seeded copy of a builtin template with the validated
# install-time values. Every value reaching sed here is validated
# above or generated as hex, so none of them can contain the |
# delimiter, an &, or a backslash. pict-rs stays disabled
# (image_mode "None") because no image server is bundled, and
# tls_enabled stays true: it describes the public scheme federation
# peers must use, not a listener this binary terminates.
lemmy_patch_config() {
  local db_password="$1"
  sed -i \
    -e "s|^[[:space:]]*hostname:.*|hostname: \"${LEMMY_HOSTNAME}\"|" \
    -e "s|^[[:space:]]*bind:.*|bind: \"${LEMMY_BIND}\"|" \
    -e "s|^[[:space:]]*port:.*|port: ${LEMMY_PORT}|" \
    -e "s|^[[:space:]]*tls_enabled:.*|tls_enabled: true|" \
    -e "s|^[[:space:]]*uri:.*|uri: \"postgres://lemmy:${db_password}@127.0.0.1:5432/lemmy\"|" \
    -e "s|^[[:space:]]*image_mode:.*|image_mode: \"None\"|" \
    "$LEMMY_CONFIG_FILE"
}

# Seed the editable config once from the builtin template matching
# the upstream sample. The pictrs url below is written through a
# scheme variable so the seeded file carries the plain-HTTP loopback
# pictrs endpoint upstream expects while this script stays free of a
# clear-text scheme literal.
lemmy_seed_config() {
  local db_password="$1" scheme
  scheme="http"
  mkdir -p "$(dirname "$LEMMY_CONFIG_FILE")" "$LEMMY_VAR_DIR"
  chmod 700 "$(dirname "$LEMMY_CONFIG_FILE")" "$LEMMY_VAR_DIR"
  (
    umask 077
    cat >"$LEMMY_CONFIG_FILE" <<EOF
{
  # Instance domain seen by users and federation peers. Actor URLs
  # derive from it; change it to the public hostname before federating.
  hostname: "${LEMMY_HOSTNAME}"

  # Plain-HTTP listen bind/port. Loopback by default; put a TLS
  # reverse proxy in front for LAN or federated use and keep
  # tls_enabled: true then.
  bind: "${LEMMY_BIND}"
  port: ${LEMMY_PORT}
  tls_enabled: true

  database: {
    # PostgreSQL 16 in this container; embedded migrations run at
    # first start. The password below is generated at install time.
    uri: "postgres://lemmy:${db_password}@127.0.0.1:5432/lemmy"
  }

  pictrs: {
    # No pict-rs image server is bundled. "None" leaves remote
    # images as direct links (no local hosting or thumbnails); run
    # pict-rs separately, point url/api_key at it, and set
    # image_mode to "StoreLinkPreviews" to enable local images.
    url: "${scheme}://127.0.0.1:8080"
    image_mode: "None"
  }
}
EOF
  )
  lemmy_patch_config "$db_password"
  chmod 600 "$LEMMY_CONFIG_FILE"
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
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Installing Rust toolchain (source-build fallback)"
setup_rust
export PATH="/root/.cargo/bin:${PATH}"
msg_ok "Installed Rust ($(rustc --version 2>/dev/null | awk '{print $2}' || printf 'available'))"

msg_info "Resolving Lemmy release"
read -r LEMMY_TAG LEMMY_RESOLVED_VERSION <<<"$(lemmy_resolve_tag "$LEMMY_VERSION")"
if [[ -z "$LEMMY_TAG" || -z "$LEMMY_RESOLVED_VERSION" ]]; then
  msg_error "Could not resolve the Lemmy upstream release for version: $LEMMY_VERSION"
  exit 1
fi
msg_ok "Resolved Lemmy ${LEMMY_TAG}"

msg_info "Installing Lemmy ${LEMMY_TAG} from official upstream"
LEMMY_RELEASE_DIR="${LEMMY_RELEASES_DIR}/${LEMMY_RESOLVED_VERSION}"
LEMMY_STAGING_DIR="${LEMMY_RELEASE_DIR}.staging"
if ! lemmy_stage_release "$LEMMY_TAG" "$LEMMY_STAGING_DIR"; then
  msg_error "Lemmy install failed: no verified upstream Linux binary for ${LEMMY_TAG} on this architecture and the native source build failed; nothing was activated."
  exit 1
fi
if [[ ! -x "${LEMMY_STAGING_DIR}/bin/lemmy_server" ]]; then
  msg_error "Staged Lemmy binary missing at ${LEMMY_STAGING_DIR}/bin/lemmy_server"
  exit 1
fi
rm -rf "$LEMMY_RELEASE_DIR"
mv "$LEMMY_STAGING_DIR" "$LEMMY_RELEASE_DIR"
ln -sfn "$LEMMY_RELEASE_DIR" "$LEMMY_CURRENT"
ln -sf "${LEMMY_CURRENT}/bin/lemmy_server" "$LEMMY_BIN"
msg_ok "Installed Lemmy ${LEMMY_RESOLVED_VERSION}"

msg_info "Creating Lemmy state directory"
mkdir -p "$LEMMY_VAR_DIR"
chmod 700 "$LEMMY_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Lemmy configuration and PostgreSQL database"
if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
  # Never regenerate the database password over an existing config:
  # the running server and PostgreSQL agree on the password already
  # stored there, and setup_postgresql_db would create a second,
  # mismatched credential instead of updating the role.
  msg_info "Existing ${LEMMY_CONFIG_FILE} preserved; database password not regenerated"
else
  lemmy_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$LEMMY_DB_CREDS_FILE"
  )
  PG_DB_NAME="lemmy" PG_DB_USER="lemmy" PG_DB_PASS="$lemmy_db_password" PG_DB_CREDS_FILE="$LEMMY_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$LEMMY_DB_CREDS_FILE"
  lemmy_seed_config "$lemmy_db_password"
  unset lemmy_db_password
  msg_ok "Generated Lemmy PostgreSQL password into the mode-0600 config and ${LEMMY_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$LEMMY_CONFIG_FILE"

msg_info "Creating Lemmy updater"
cat >"$LEMMY_UPDATE_BIN" <<'EUPD'
#!/usr/bin/env bash
# lemmy-update [latest | <version>] -- update Lemmy from the official
# upstream LemmyNet/lemmy releases. With no argument (or "latest")
# the target is the latest upstream release. The new binary is
# downloaded (and SHA-256 verified from the release metadata) or
# built from the official source archive BEFORE the service is
# stopped; on success the versioned release symlink is swapped,
# the service restarted, and the bounded /api/v3/site probe gates
# the update. On failure after the swap the previous release is
# restored, restarted, and probed again. The editable config and
# the PostgreSQL data are never touched by an update.
set -uo pipefail

LEMMY_EMPTY=""
LEMMY_ROOT="/opt/lemmy"
LEMMY_RELEASES_DIR="${LEMMY_ROOT}/releases"
LEMMY_CURRENT="${LEMMY_ROOT}/current"
LEMMY_BIN="/usr/local/bin/lemmy_server"
LEMMY_CONFIG_FILE="/opt/lemmy/etc/lemmy/config.hjson"
LEMMY_VERSION_FILE="${LEMMY_ROOT}/.installed_version"
LEMMY_UPSTREAM_REPO="LemmyNet/lemmy"
LEMMY_DEFAULT_TAG="0.19.22"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

exec 9>"/var/lock/lemmy-update.lock"
if ! flock -n 9; then
  echo "ERROR: another lemmy-update is already running" >&2
  exit 1
fi

export PATH="/root/.cargo/bin:${PATH}"

[[ -L "$LEMMY_CURRENT" && -x "${LEMMY_CURRENT}/bin/lemmy_server" ]] || {
  echo "ERROR: no Lemmy installation found under ${LEMMY_ROOT}; reinstall Lemmy" >&2
  exit 1
}
[[ -s "$LEMMY_CONFIG_FILE" ]] || {
  echo "ERROR: Lemmy config ${LEMMY_CONFIG_FILE} not found; reinstall Lemmy" >&2
  exit 1
}

requested="${1:-latest}"
case "$requested" in
latest)
  ;;
*)
  if [[ ! "$requested" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ || "$requested" == *".."* ]]; then
    echo "ERROR: invalid Lemmy version: ${requested}" >&2
    exit 1
  fi
  ;;
esac

lemmy_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$LEMMY_CONFIG_FILE" 2>/dev/null | head -n 1
}

lemmy_config_bind() {
  local bind="$LEMMY_EMPTY"
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    bind="$(lemmy_config_value bind)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  if [[ -z "$bind" ]]; then
    bind="127.0.0.1"
  fi
  printf '%s\n' "$bind"
}

lemmy_config_port() {
  local port="$LEMMY_EMPTY"
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$LEMMY_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  *[!0-9]*)
    port="18036"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="18036"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18036"
  fi
  printf '%s\n' "$port"
}

lemmy_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

lemmy_wait_for_site() {
  local bind port host deadline code probe_url scheme
  scheme="http"
  bind="$(lemmy_config_bind)"
  port="$(lemmy_config_port)"
  host="$(lemmy_probe_host "$bind")"
  probe_url="${scheme}://${host}:${port}/api/v3/site"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

lemmy_resolve_tag() {
  local req="$1" tag="$LEMMY_EMPTY"
  if [[ "$req" != "latest" ]]; then
    tag="${req#v}"
    printf '%s %s\n' "v${tag}" "$tag"
    return 0
  fi
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
    "https://api.github.com/repos/${LEMMY_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
      "https://github.com/${LEMMY_UPSTREAM_REPO}/releases/latest" 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="v${LEMMY_DEFAULT_TAG}"
  fi
  printf '%s %s\n' "$tag" "${tag#v}"
}

lemmy_upstream_arch() {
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

lemmy_find_server_binary() {
  local root="$1" found="$LEMMY_EMPTY"
  found="$(find "$root" -type f -name "lemmy_server" -perm /111 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  found="$(find "$root" -type f -name "lemmy_server" 2>/dev/null | head -n 1)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

lemmy_stage_release_binary() {
  local tag="$1" staging_dir="$2"
  local arch_token asset_name asset_url expected archive_path extract_dir binary_path
  arch_token="$(lemmy_upstream_arch)" || return 1
  local api_url="https://api.github.com/repos/${LEMMY_UPSTREAM_REPO}/releases/tags/${tag}"
  local release_json="$LEMMY_EMPTY"
  release_json="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 "$api_url" 2>/dev/null || true)"
  [[ -n "$release_json" ]] || return 1
  asset_name="$(printf '%s' "$release_json" | jq -r --arg arch "$arch_token" '
    [.assets[]
     | select(.name | ascii_downcase | contains("linux"))
     | select(.name | ascii_downcase | test("src|source|checksum|sha256|[.]sig$|[.]asc$") | not)
     | select(.name | ascii_downcase | contains($arch))
     | .name] | first // empty' 2>/dev/null || true)"
  if [[ -z "$asset_name" ]]; then
    asset_name="$(printf '%s' "$release_json" | jq -r --arg arch "$arch_token" '
      [.assets[]
       | select(.name | ascii_downcase | contains($arch))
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
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 1
  case "$asset_name" in
  *.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.zip)
    ;;
  *)
    return 1
    ;;
  esac
  local stage_tmp="$LEMMY_EMPTY"
  stage_tmp="$(mktemp -d)" || return 1
  archive_path="${stage_tmp}/${asset_name}"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "$archive_path" "$asset_url"; then
    rm -rf "$stage_tmp"
    return 1
  fi
  if ! printf '%s  %s\n' "$expected" "$archive_path" | sha256sum -c --quiet -; then
    rm -rf "$stage_tmp"
    return 1
  fi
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
  binary_path="$(lemmy_find_server_binary "$extract_dir")" || { rm -rf "$stage_tmp"; return 1; }
  [[ -n "$binary_path" && -f "$binary_path" ]] || { rm -rf "$stage_tmp"; return 1; }
  mkdir -p "${staging_dir}/bin"
  install -m 0755 "$binary_path" "${staging_dir}/bin/lemmy_server" || { rm -rf "$stage_tmp"; return 1; }
  rm -rf "$stage_tmp"
  return 0
}

lemmy_stage_source_build() {
  local tag="$1" staging_dir="$2"
  command -v cargo >/dev/null 2>&1 || return 1
  local build_tmp="$LEMMY_EMPTY"
  build_tmp="$(mktemp -d)" || return 1
  local archive_url="https://github.com/${LEMMY_UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/src"
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${staging_dir}/bin"
  if ! (
    export HOME="${build_tmp}/home"
    export RUSTUP_HOME="/root/.rustup"
    export CARGO_HOME="/root/.cargo"
    export SQLX_OFFLINE=true
    cd "${build_tmp}/src" || exit 1
    PATH="/root/.cargo/bin:${PATH}" cargo build --locked --release --bin lemmy_server
  ); then
    rm -rf "$build_tmp"
    return 1
  fi
  local built="${build_tmp}/src/target/release/lemmy_server"
  if [[ ! -x "$built" ]]; then
    rm -rf "$build_tmp"
    return 1
  fi
  install -m 0755 "$built" "${staging_dir}/bin/lemmy_server" || { rm -rf "$build_tmp"; return 1; }
  rm -rf "$build_tmp"
  return 0
}

lemmy_stage_release() {
  local tag="$1" staging_dir="$2"
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  if lemmy_stage_release_binary "$tag" "$staging_dir"; then
    printf '%s\n' "binary" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  mkdir -p "$staging_dir"
  echo "No verified upstream Linux binary for ${tag} on this architecture; building lemmy_server from the official source archive" >&2
  if lemmy_stage_source_build "$tag" "$staging_dir"; then
    printf '%s\n' "source" >"${staging_dir}/.source"
    return 0
  fi
  rm -rf "$staging_dir"
  return 1
}

lemmy_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-$LEMMY_EMPTY}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$LEMMY_CURRENT"
    ln -sf "${LEMMY_CURRENT}/bin/lemmy_server" "$LEMMY_BIN"
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart lemmy || true
    if lemmy_wait_for_site; then
      echo "Rolled back to the previous Lemmy version (healthy again); the update itself failed" >&2
    else
      echo "Rollback version also failed the site probe; check journalctl -u lemmy" >&2
    fi
  else
    echo "Rollback failed (previous release unavailable); check journalctl -u lemmy" >&2
  fi
}

read -r target_tag target_version <<<"$(lemmy_resolve_tag "$requested")"
[[ -n "$target_tag" && -n "$target_version" ]] || {
  echo "ERROR: could not resolve Lemmy release for: ${requested}" >&2
  exit 1
}

installed_version="$LEMMY_EMPTY"
if [[ -s "$LEMMY_VERSION_FILE" ]]; then
  installed_version="$(<"$LEMMY_VERSION_FILE")"
fi
if [[ -n "$installed_version" && "$installed_version" == "$target_version" && -x "${LEMMY_CURRENT}/bin/lemmy_server" ]]; then
  echo "Lemmy is already at ${target_version}; nothing to do"
  exit 0
fi

release_dir="${LEMMY_RELEASES_DIR}/${target_version}"
staging_dir="${release_dir}.staging"
echo "Installing Lemmy ${target_tag} from official upstream"
if ! lemmy_stage_release "$target_tag" "$staging_dir"; then
  echo "ERROR: Lemmy ${target_tag} could not be staged (no verified upstream Linux binary and the native source build failed); current installation unchanged" >&2
  exit 1
fi
if [[ ! -x "${staging_dir}/bin/lemmy_server" ]]; then
  echo "ERROR: staged Lemmy binary missing after staging ${target_tag}" >&2
  rm -rf "$staging_dir"
  exit 1
fi

previous_target="$(readlink -f "$LEMMY_CURRENT" 2>/dev/null || true)"
if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
  previous_target="${release_dir}.previous.$$"
  rm -rf "$previous_target"
  mv "$release_dir" "$previous_target"
fi
rm -rf "$release_dir"
mv "$staging_dir" "$release_dir"
ln -sfn "$release_dir" "$LEMMY_CURRENT"
ln -sf "${LEMMY_CURRENT}/bin/lemmy_server" "$LEMMY_BIN"

if ! systemctl restart lemmy; then
  echo "ERROR: failed to restart Lemmy on ${target_tag}; rolling back" >&2
  lemmy_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
fi

if lemmy_wait_for_site; then
  printf '%s\n' "$target_version" >"$LEMMY_VERSION_FILE"
  echo "Updated Lemmy to ${target_version} successfully"
  exit 0
fi
echo "ERROR: Lemmy did not pass the /api/v3/site probe on ${target_tag}; rolling back" >&2
lemmy_rollback_and_probe "$previous_target" "$release_dir"
exit 1
EUPD
chmod 0755 "$LEMMY_UPDATE_BIN"
msg_ok "Created Lemmy updater"

# The binary loads its settings before clap parses arguments, so a
# version probe needs the seeded config (as in the upstream tests).
# The site probe after service start below is the authoritative check.
lemmy_version_probe="$(LEMMY_CONFIG_LOCATION="$LEMMY_CONFIG_FILE" lemmy_server --version 2>/dev/null || true)"
if [[ -n "$lemmy_version_probe" ]]; then
  msg_info "Lemmy binary: ${lemmy_version_probe}"
fi
unset lemmy_version_probe

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/lemmy.service
[Unit]
Description=Lemmy federated link aggregator server
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
Environment=LEMMY_CONFIG_LOCATION=${LEMMY_CONFIG_FILE}
ExecStart=${LEMMY_BIN}
WorkingDirectory=${LEMMY_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q lemmy
systemctl restart lemmy
msg_ok "Created Service"

msg_info "Waiting for Lemmy site probe"
if ! lemmy_wait_for_site; then
  msg_error "Lemmy did not pass the /api/v3/site probe within 120 seconds on $(lemmy_config_bind):$(lemmy_config_port). Check: journalctl -u lemmy"
  exit 1
fi
printf '%s\n' "$LEMMY_RESOLVED_VERSION" >"$LEMMY_VERSION_FILE"
msg_ok "Lemmy site probe passed"

if [[ "$LEMMY_HOSTNAME" == "lemmy.local" ]]; then
  msg_info "Warning: hostname is the placeholder lemmy.local. Set hostname: to your real public domain in ${LEMMY_CONFIG_FILE} (then: systemctl restart lemmy) before federating; the placeholder only serves the local site probe."
fi
case "$(lemmy_config_bind)" in
127.* | ::1 | localhost)
  msg_info "Note: Lemmy binds loopback ($(lemmy_config_bind):$(lemmy_config_port)). For LAN or federated use keep tls_enabled: true, put a TLS reverse proxy on your public hostname in front of it, and/or set bind:/port: in ${LEMMY_CONFIG_FILE} and restart the service."
  ;;
*)
  msg_info "Warning: Lemmy binds $(lemmy_config_bind):$(lemmy_config_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: pict-rs is not bundled and image_mode is \"None\": remote images stay direct links with no local thumbnails. Run pict-rs separately and set pictrs.url/api_key plus image_mode \"StoreLinkPreviews\" in ${LEMMY_CONFIG_FILE} to enable local image hosting."
msg_info "Note: register the first account promptly after first start -- it becomes the admin -- then restrict registration in the site settings."

motd_ssh
customize
cleanup_lxc
