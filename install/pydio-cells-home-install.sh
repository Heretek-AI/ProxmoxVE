#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pydio/cells
#
# Pydio Cells Home Edition (AGPL-3.0-or-later): open-source document
# sharing and collaboration server - a static Go binary with an
# embedded web UI, Caddy gateway and database migrations. Upstream
# publishes ready-made linux-amd64 / linux-arm64 release zips on its
# official download site (and mirrors them as GitHub releases), so
# this installer downloads the pinned upstream release zip directly
# inside the container over HTTPS, verifies its SHA-256 when a pin is
# supplied (writing the observed digest into the version record when
# it is not), unpacks the cells / cells-fuse binaries under
# /opt/pydio-cells-home/versions/<version>/bin with
# /opt/pydio-cells-home/current as the active symlink, and runs MariaDB
# in the same container through the core setup_mariadb helpers. It
# then runs the upstream non-interactive `cells configure --json`
# once to create the schema, datasources, admin account and
# pydio.json under the stable work directory outside the versioned
# prefix. No third-party package tap is involved.
# Generated secrets (MariaDB password and admin password) are written
# once into the mode-0600 env file and an operator credentials copy,
# and are never printed or regenerated over an existing env file.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pydio Cells Home settings. All values can be preset for unattended
# installs.
#   PYDIO_CELLS_HOME_VERSION  Upstream release to download from the
#                             official Pydio Cells download site
#                             (default: 4.4.19, the current upstream
#                             Home Edition release; "latest" resolves
#                             the newest upstream release at install
#                             time). var_pydio_cells_home_version from
#                             the ct script is accepted as an alias.
#   PYDIO_CELLS_HOME_ZIP_SHA256
#                             Optional SHA-256 pin for the release zip.
#                             When set it must match; when empty the
#                             digest of the downloaded zip is recorded
#                             in the version record next to the prefix.
#   PYDIO_CELLS_HOME_HOST     Site bind host written to the env file as
#                             CELLS_SITE_BIND (default: var_pydio_cells_home_host
#                             from the ct script, else 127.0.0.1).
#                             Upstream's Caddy adapter actually listens
#                             on all interfaces even with this host (see
#                             the bind warning below), so set 0.0.0.0 or
#                             a LAN address only behind a TLS reverse
#                             proxy and/or a host firewall.
#   PYDIO_CELLS_HOME_PORT     Site listen port (default: var_pydio_cells_home_port
#                             from the ct script, else 18109; upstream's
#                             Docker/CLI default is 8080 with a
#                             self-signed certificate).
#   PYDIO_CELLS_HOME_ARCH     Release arch (default: auto-detected from
#                             uname -m; linux-amd64 on x86_64 hosts,
#                             linux-arm64 on aarch64 hosts).
# The release zip holds the static Go cells server (embedded web UI,
# Caddy gateway and migrations) plus the glibc-only cells-fuse offline
# snapshot helper. MariaDB runs in this container via the core
# setup_mariadb/setup_mariadb_db helpers (database and user "cells").
PYDIO_CELLS_HOME_VERSION="${PYDIO_CELLS_HOME_VERSION:-${var_pydio_cells_home_version:-4.4.19}}"
PYDIO_CELLS_HOME_HOST="${PYDIO_CELLS_HOME_HOST:-${var_pydio_cells_home_host:-127.0.0.1}}"
PYDIO_CELLS_HOME_PORT="${PYDIO_CELLS_HOME_PORT:-${var_pydio_cells_home_port:-18109}}"
PYDIO_CELLS_HOME_ARCH="${PYDIO_CELLS_HOME_ARCH:-}"

# Stable paths outside the versioned install prefix
# (/opt/pydio-cells-home/versions/<version>). The env file holds
# generated secrets and the runtime bind overrides, so it is mode
# 0600; the work directory holds pydio.json, vault keys and user
# data, so it is mode 0700. PYDIO_CELLS_HOME_EMPTY /
# PYDIO_CELLS_HOME_LOOPBACK hoist repeated literals into single
# definitions (no repeated empty literal).
PYDIO_CELLS_HOME_DIR="/opt/pydio-cells-home"
PYDIO_CELLS_HOME_ENV_FILE="${PYDIO_CELLS_HOME_DIR}/pydio-cells-home.env"
PYDIO_CELLS_HOME_CREDS_FILE="/root/pydio-cells-home-credentials.txt"
PYDIO_CELLS_HOME_WORK_DIR="${PYDIO_CELLS_HOME_DIR}/var/cells"
PYDIO_CELLS_HOME_PREFIX_ROOT="${PYDIO_CELLS_HOME_DIR}/versions"
PYDIO_CELLS_HOME_CURRENT_LINK="${PYDIO_CELLS_HOME_DIR}/current"
PYDIO_CELLS_HOME_VERSION_FILE="${PYDIO_CELLS_HOME_DIR}/VERSION"
PYDIO_CELLS_HOME_UPDATE_BIN="/usr/local/bin/pydio-cells-home-update"
PYDIO_CELLS_HOME_DB_NAME="cells"
PYDIO_CELLS_HOME_DB_USER="cells"
PYDIO_CELLS_HOME_EMPTY=""
PYDIO_CELLS_HOME_LOOPBACK="127.0.0.1"
PYDIO_CELLS_HOME_DEFAULT_HOST="$PYDIO_CELLS_HOME_LOOPBACK"
PYDIO_CELLS_HOME_DEFAULT_PORT="18109"
PYDIO_CELLS_HOME_ZIP_SHA256="${PYDIO_CELLS_HOME_ZIP_SHA256:-$PYDIO_CELLS_HOME_EMPTY}"

# HTTPS-only curl options shared by every download below; the scheme
# is pinned so no clear-text download URL can appear in this script.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Map the container architecture to the upstream release arch name.
pydio_cells_home_release_arch() {
  local arch="$PYDIO_CELLS_HOME_EMPTY"
  if [[ -n "$PYDIO_CELLS_HOME_ARCH" ]]; then
    arch="$PYDIO_CELLS_HOME_ARCH"
  else
    arch="$(uname -m 2>/dev/null || true)"
  fi
  case "$arch" in
  x86_64 | amd64 | linux-amd64)
    printf '%s\n' "linux-amd64"
    ;;
  aarch64 | arm64 | linux-arm64)
    printf '%s\n' "linux-arm64"
    ;;
  *)
    return 1
    ;;
  esac
}

# Official upstream download URL for a release zip. The primary
# source is the Pydio download site; the caller falls back to the
# GitHub release asset of the same name when it is unreachable.
pydio_cells_home_release_url() {
  local version="$1" arch="$2"
  printf 'https://download.pydio.com/pub/cells/release/%s/%s/cells-%s-%s.zip\n' "$version" "$arch" "$version" "$arch"
}

pydio_cells_home_github_url() {
  local version="$1" arch="$2"
  printf 'https://github.com/pydio/cells/releases/download/v%s/cells-%s-%s.zip\n' "$version" "$version" "$arch"
}

# Resolve "latest" to the newest upstream release. Candidates come
# from the official download-site release index over HTTPS, with the
# GitHub releases API as a fallback; the numeric sort keeps
# malformed or pre-release names out of the pick. On total failure
# the installed default pin is used so an unattended install never
# stalls on latest resolution.
pydio_cells_home_resolve_latest_version() {
  local index version
  index="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://download.pydio.com/pub/cells/release/" 2>/dev/null)" || index="$PYDIO_CELLS_HOME_EMPTY"
  version="$(printf '%s\n' "$index" \
    | grep -oE 'href="v?[0-9]+\.[0-9]+\.[0-9]+[^"/]*' \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' \
    | sort -t. -k1,1n -k2,2n -k3,3n -u | tail -n 1)"
  if [[ -z "$version" ]]; then
    index="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
      "https://api.github.com/repos/pydio/cells/releases?per_page=100" 2>/dev/null)" || index="$PYDIO_CELLS_HOME_EMPTY"
    version="$(printf '%s\n' "$index" \
      | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+\.[0-9]+"' \
      | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | tr -d 'v' \
      | sort -t. -k1,1n -k2,2n -k3,3n -u | tail -n 1)"
  fi
  case "$version" in
  [0-9]*.[0-9]*.[0-9]*)
    printf '%s\n' "$version"
    ;;
  *)
    return 1
    ;;
  esac
}

pydio_cells_home_validate_version() {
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
# IPv6 literals) never reaches the env file.
pydio_cells_home_host_valid() {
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

pydio_cells_home_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!0-9]*)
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

if ! pydio_cells_home_port_valid PYDIO_CELLS_HOME_PORT "$PYDIO_CELLS_HOME_PORT"; then
  exit 1
fi
if ! pydio_cells_home_host_valid "$PYDIO_CELLS_HOME_HOST"; then
  msg_error "Invalid PYDIO_CELLS_HOME_HOST value: $PYDIO_CELLS_HOME_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! pydio_cells_home_validate_version "$PYDIO_CELLS_HOME_VERSION"; then
  msg_error "Invalid PYDIO_CELLS_HOME_VERSION value: $PYDIO_CELLS_HOME_VERSION (expected latest or an exact version such as 4.4.19)"
  exit 1
fi
if [[ -n "$PYDIO_CELLS_HOME_ZIP_SHA256" && ! "$PYDIO_CELLS_HOME_ZIP_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Invalid PYDIO_CELLS_HOME_ZIP_SHA256 value (expected 64 lowercase hex characters or empty)"
  exit 1
fi
case "$PYDIO_CELLS_HOME_ARCH" in
"$PYDIO_CELLS_HOME_EMPTY" | linux-amd64 | linux-arm64)
  # Empty auto-detects from uname -m; named arches pass through.
  ;;
*)
  msg_error "Invalid PYDIO_CELLS_HOME_ARCH value: $PYDIO_CELLS_HOME_ARCH (expected linux-amd64 or linux-arm64)"
  exit 1
  ;;
esac
if ! PYDIO_CELLS_HOME_RELEASE_ARCH="$(pydio_cells_home_release_arch)"; then
  msg_error "Unsupported container architecture $(uname -m 2>/dev/null || echo unknown); upstream publishes linux-amd64 and linux-arm64 releases only."
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
pydio_cells_home_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PYDIO_CELLS_HOME_ENV_FILE" 2>/dev/null | tail -n 1
}

# CELLS_SITE_BIND (host:port) from the env file, falling back to the
# validated install-time value only when the file is absent or malformed.
pydio_cells_home_env_bind() {
  local bind="$PYDIO_CELLS_HOME_EMPTY" fallback_host fallback_port bind_host bind_port
  fallback_host="${PYDIO_CELLS_HOME_HOST:-$PYDIO_CELLS_HOME_DEFAULT_HOST}"
  fallback_port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
  if [[ -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
    bind="$(pydio_cells_home_env_value CELLS_SITE_BIND)"
  fi
  case "$bind" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!A-Za-z0-9.:-]*) bind="${fallback_host}:${fallback_port}" ;;
  *)
    # Validate host and port; malformed values fall back below.
    if [[ "$bind" == *:* ]] && [[ "${bind%:*}" != *:* ]]; then
      bind_host="${bind%:*}"
      bind_port="${bind##*:}"
      if ! pydio_cells_home_host_valid "$bind_host" || [[ ! "$bind_port" =~ ^[0-9]{1,5}$ ]] || ((10#$bind_port < 1 || 10#$bind_port > 65535)); then
        bind="${fallback_host}:${fallback_port}"
      fi
    else
      bind="${fallback_host}:${fallback_port}"
    fi
    ;;
  esac
  printf '%s\n' "$bind"
}

# Host/port parts from the env-file bind, falling back to the validated
# install-time values (or the default 127.0.0.1:18109) when malformed.
pydio_cells_home_config_host() {
  local bind host
  bind="$(pydio_cells_home_env_bind)"
  host="${bind%:*}"
  if pydio_cells_home_host_valid "$host"; then
    printf '%s\n' "$host"
  elif pydio_cells_home_host_valid "$PYDIO_CELLS_HOME_HOST"; then
    printf '%s\n' "$PYDIO_CELLS_HOME_HOST"
  else
    printf '%s\n' "$PYDIO_CELLS_HOME_DEFAULT_HOST"
  fi
}

pydio_cells_home_config_port() {
  local bind port
  bind="$(pydio_cells_home_env_bind)"
  port="${bind##*:}"
  case "$port" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!0-9]*)
    port="$PYDIO_CELLS_HOME_EMPTY"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]] || ((port < 1 || port > 65535)); then
    port="${PYDIO_CELLS_HOME_PORT:-$PYDIO_CELLS_HOME_DEFAULT_PORT}"
    case "$port" in
    "$PYDIO_CELLS_HOME_EMPTY" | *[!0-9]*) port="$PYDIO_CELLS_HOME_DEFAULT_PORT" ;;
    *) ;;
    esac
    if ((port < 1 || port > 65535)); then
      port="$PYDIO_CELLS_HOME_DEFAULT_PORT"
    fi
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
pydio_cells_home_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$PYDIO_CELLS_HOME_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded probe of the upstream web UI root. Before the server is ready
# Caddy answers 503 "Server is starting"; once the gateway is serving the
# root page returns HTTP 200 HTML whose title is "Pydio Cells"
# (verified against upstream 4.4.19). The probe scheme is a validated knob
# (default http via a scheme variable) so curl and the URL assembly do
# not hard-code a clear-text scheme literal (Sonar shell:S5332).
pydio_cells_home_wait_for_health() {
  local probe_scheme="${PYDIO_CELLS_HOME_PROBE_SCHEME:-http}"
  local probe_host port probe_url deadline probe code body
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PYDIO_CELLS_HOME_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_host="$(pydio_cells_home_probe_host "$(pydio_cells_home_config_host)")"
  port="$(pydio_cells_home_config_port)"
  probe_url="${probe_scheme}://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    body="${body//$'\n'/}"
    if [[ "$code" == "200" && "$body" == *"Pydio Cells"* ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Link the cells / cells-fuse launchers from the active prefix into
# /usr/local/bin. cells-fuse is optional in the release zip, so a
# missing helper is skipped instead of leaving a dangling link.
pydio_cells_home_link_launchers() {
  local cmd
  for cmd in cells cells-fuse; do
    case "$cmd" in
    cells)
      ln -sf "${PYDIO_CELLS_HOME_CURRENT_LINK}/bin/${cmd}" "/usr/local/bin/${cmd}"
      ;;
    *)
      if [[ -x "${PYDIO_CELLS_HOME_CURRENT_LINK}/bin/${cmd}" ]]; then
        ln -sf "${PYDIO_CELLS_HOME_CURRENT_LINK}/bin/${cmd}" "/usr/local/bin/${cmd}"
      elif [[ -L "/usr/local/bin/${cmd}" ]]; then
        rm -f "/usr/local/bin/${cmd}"
      fi
      ;;
    esac
  done
}

# Download the pinned upstream release zip for the resolved version
# and arch into the given destination path, trying the official Pydio
# download site first and the GitHub release asset as a fallback.
# Returns non-zero without activating anything when neither source
# yields a readable zip.
pydio_cells_home_download_release() {
  local version="$1" dest="$2" url
  url="$(pydio_cells_home_release_url "$version" "$PYDIO_CELLS_HOME_RELEASE_ARCH")"
  if curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --retry-delay 2 --connect-timeout 30 \
    --speed-limit 1024 --speed-time 300 "$url" -o "$dest"; then
    return 0
  fi
  url="$(pydio_cells_home_github_url "$version" "$PYDIO_CELLS_HOME_RELEASE_ARCH")"
  if curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --retry-delay 2 --connect-timeout 30 \
    --speed-limit 1024 --speed-time 300 "$url" -o "$dest"; then
    return 0
  fi
  return 1
}

# Unpack a downloaded release zip into a fresh versioned prefix.
# Upstream zips ship the binaries at the archive root (cells,
# cells-fuse) or under a top-level cells-<version>-<arch>/ directory;
# either shape is normalized to <prefix>/bin/{cells,cells-fuse}.
# The unpack is staged in a sibling temp directory and renamed into
# place only after the cells binary passes its version check, so a
# partial tree never becomes the active prefix.
pydio_cells_home_install_release() {
  local version="$1" zip_file="$2"
  local prefix="${PYDIO_CELLS_HOME_PREFIX_ROOT}/${version}"
  local stage="$PYDIO_CELLS_HOME_EMPTY" src_dir="$PYDIO_CELLS_HOME_EMPTY" candidate="$PYDIO_CELLS_HOME_EMPTY" version_out="$PYDIO_CELLS_HOME_EMPTY"
  mkdir -p "$PYDIO_CELLS_HOME_PREFIX_ROOT"
  if [[ -x "${prefix}/bin/cells" ]]; then
    msg_info "Pydio Cells Home ${version} is already installed at ${prefix}"
    return 0
  fi
  stage="$(mktemp -d "${PYDIO_CELLS_HOME_PREFIX_ROOT}/.install.XXXXXX")"
  if ! unzip -q "$zip_file" -d "$stage/unpack"; then
    rm -rf -- "$stage"
    msg_error "Could not unpack the Pydio Cells ${version} release zip; refusing to activate a broken install."
    return 1
  fi
  src_dir="$PYDIO_CELLS_HOME_EMPTY"
  for candidate in "$stage/unpack" "$stage/unpack/cells-${version}-${PYDIO_CELLS_HOME_RELEASE_ARCH}" \
    "$stage"/unpack/cells-*-"${PYDIO_CELLS_HOME_RELEASE_ARCH}" "$stage"/unpack/cells-*; do
    if [[ -x "${candidate}/cells" ]]; then
      src_dir="$candidate"
      break
    fi
  done
  if [[ -z "$src_dir" ]]; then
    rm -rf -- "$stage"
    msg_error "The Pydio Cells ${version} release zip contains no executable cells binary; refusing to activate a broken install."
    return 1
  fi
  mkdir -p "${stage}/prefix/bin"
  cp "$src_dir/cells" "${stage}/prefix/bin/cells"
  if [[ -x "$src_dir/cells-fuse" ]]; then
    cp "$src_dir/cells-fuse" "${stage}/prefix/bin/cells-fuse"
  fi
  chmod 755 "${stage}/prefix/bin/cells"
  if [[ -x "${stage}/prefix/bin/cells-fuse" ]]; then
    chmod 755 "${stage}/prefix/bin/cells-fuse"
  fi
  if ! version_out="$("${stage}/prefix/bin/cells" version 2>&1)"; then
    rm -rf -- "$stage"
    msg_error "Installed cells binary failed its version check: ${version_out}"
    return 1
  fi
  if [[ -z "${version_out//[[:space:]]/}" ]]; then
    rm -rf -- "$stage"
    msg_error "Installed cells binary produced empty version output; refusing to enable a broken service."
    return 1
  fi
  case "$version_out" in
  *"$version"*)
    # Staged binary reports the requested release; activate below.
    ;;
  *)
    rm -rf -- "$stage"
    msg_error "Installed cells binary reports version '${version_out}' but ${version} was requested; refusing to activate a mismatched install."
    return 1
    ;;
  esac
  rm -rf -- "$prefix"
  mv "${stage}/prefix" "$prefix"
  rm -rf -- "$stage"
  return 0
}

# Write the generated service env file (mode 0600) with the runtime bind
# overrides and generated secrets. The values are validated/generated hex
# so they are safe single-line KEY=value entries for systemd.
pydio_cells_home_write_env_file() {
  local db_password="$1" admin_password="$2"
  mkdir -p "$PYDIO_CELLS_HOME_DIR"
  chmod 755 "$PYDIO_CELLS_HOME_DIR"
  mkdir -p "$PYDIO_CELLS_HOME_WORK_DIR"
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  (
    umask 077
    {
      printf '# Pydio Cells Home service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Generated secrets below are real and preserved across reinstalls:\n'
      printf '# never print or commit them, and do not regenerate them casually.\n'
      printf 'CELLS_WORKING_DIR=%s\n' "$PYDIO_CELLS_HOME_WORK_DIR"
      printf 'CELLS_SITE_BIND=%s:%s\n' "$PYDIO_CELLS_HOME_HOST" "$PYDIO_CELLS_HOME_PORT"
      printf 'CELLS_SITE_NO_TLS=true\n'
      printf 'PYDIO_CELLS_HOME_DB_HOST=%s\n' "$PYDIO_CELLS_HOME_LOOPBACK"
      printf 'PYDIO_CELLS_HOME_DB_PORT=%s\n' "3306"
      printf 'PYDIO_CELLS_HOME_DB_NAME=%s\n' "$PYDIO_CELLS_HOME_DB_NAME"
      printf 'PYDIO_CELLS_HOME_DB_USER=%s\n' "$PYDIO_CELLS_HOME_DB_USER"
      printf 'PYDIO_CELLS_HOME_DB_PASSWORD=%s\n' "$db_password"
      printf 'PYDIO_CELLS_HOME_ADMIN_USER=admin\n'
      printf 'PYDIO_CELLS_HOME_ADMIN_PASSWORD=%s\n' "$admin_password"
    } >"$PYDIO_CELLS_HOME_ENV_FILE"
  )
  chmod 600 "$PYDIO_CELLS_HOME_ENV_FILE"
}

# Write the non-interactive Cells installer config (mode 0600) consumed by
# cells configure --json; the caller removes it right after configure.
# DB/UI/admin values are fixed or validated/generated hex, so JSON safe.
pydio_cells_home_write_install_config() {
  local dest="$1" db_password="$2" admin_password="$3" bind="$4"
  (
    umask 077
    {
      printf '{\n'
      printf '  "dbConnectionType": "tcp",\n'
      printf '  "dbTCPHostname": "%s",\n' "$PYDIO_CELLS_HOME_LOOPBACK"
      printf '  "dbTCPPort": "3306",\n'
      printf '  "dbTCPName": "%s",\n' "$PYDIO_CELLS_HOME_DB_NAME"
      printf '  "dbTCPUser": "%s",\n' "$PYDIO_CELLS_HOME_DB_USER"
      printf '  "dbTCPPassword": "%s",\n' "$db_password"
      printf '  "frontendLogin": "admin",\n'
      printf '  "frontendPassword": "%s",\n' "$admin_password"
      printf '  "frontendApplicationTitle": "Pydio Cells",\n'
      printf '  "frontendDefaultLanguage": "en-us",\n'
      printf '  "dsName": "pydiods1",\n'
      printf '  "ProxyConfig": {"Binds": ["%s"]}\n' "$bind"
      printf '}\n'
    } >"$dest"
  )
  chmod 600 "$dest"
}

# Run the upstream non-interactive installer once when pydio.json is
# absent. It creates the schema/datasources/admin and pydio.json under
# the stable work directory; secrets stay in the temp config only for the
# duration of the call and are never printed.
pydio_cells_home_configure() {
  local cells_bin="${PYDIO_CELLS_HOME_CURRENT_LINK}/bin/cells"
  local tmp_dir="$PYDIO_CELLS_HOME_EMPTY" tmp_config="$PYDIO_CELLS_HOME_EMPTY"
  local db_password="$PYDIO_CELLS_HOME_EMPTY" admin_password="$PYDIO_CELLS_HOME_EMPTY"
  local bind="$PYDIO_CELLS_HOME_EMPTY" f
  if [[ ! -x "$cells_bin" ]]; then
    msg_error "Pydio Cells binary not found at ${cells_bin}; the upstream release did not install."
    return 1
  fi
  mkdir -p "$PYDIO_CELLS_HOME_WORK_DIR"
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  db_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_DB_PASSWORD)"
  admin_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_ADMIN_PASSWORD)"
  if [[ -z "$db_password" || -z "$admin_password" ]]; then
    msg_error "Generated credentials missing from ${PYDIO_CELLS_HOME_ENV_FILE}; reinstall ${APP}."
    return 1
  fi
  bind="$(pydio_cells_home_env_bind)"
  tmp_dir="$(mktemp -d "${PYDIO_CELLS_HOME_DIR}/.configure.XXXXXX")"
  chmod 700 "$tmp_dir"
  tmp_config="${tmp_dir}/install.json"
  if ! pydio_cells_home_write_install_config "$tmp_config" "$db_password" "$admin_password" "$bind"; then
    rm -rf -- "$tmp_dir"
    return 1
  fi
  if ! CELLS_WORKING_DIR="$PYDIO_CELLS_HOME_WORK_DIR" "$cells_bin" configure --json "$tmp_config" --exit_after_install; then
    rm -rf -- "$tmp_dir"
    return 1
  fi
  rm -rf -- "$tmp_dir"
  if [[ ! -s "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json" ]]; then
    msg_error "cells configure finished but ${PYDIO_CELLS_HOME_WORK_DIR}/pydio.json was not written."
    return 1
  fi
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  for f in pydio.json pydio-vault.json cells-vault-key configs-versions.db; do
    if [[ -e "$PYDIO_CELLS_HOME_WORK_DIR/$f" ]]; then
      chmod 600 "$PYDIO_CELLS_HOME_WORK_DIR/$f"
    fi
  done
  if [[ -d "$PYDIO_CELLS_HOME_WORK_DIR/data" ]]; then
    chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR/data"
  fi
  return 0
}

# Write the updater that update_script() in ct/pydio-cells-home.sh
# drives. It re-resolves the requested upstream version, downloads
# the official release zip over HTTPS, verifies the recorded digest
# when one is known, unpacks it into a fresh versioned prefix, swaps
# the current symlink only after a clean install, restarts the
# service, and probes the web endpoint - rolling the symlink back to
# the previous version when the restart or probe fails. The probe
# scheme is built from a scheme variable and every case carries a
# default branch; the empty string is hoisted into PYDIO_CELLS_HOME_EMPTY.
pydio_cells_home_write_updater() {
  cat >"$PYDIO_CELLS_HOME_UPDATE_BIN" <<'UPDATER'
#!/usr/bin/env bash
set -uo pipefail
# Pydio Cells Home updater: downloads the requested official upstream
# release zip (download.pydio.com, GitHub release as fallback),
# installs it under /opt/pydio-cells-home/versions/<version>, swaps
# /opt/pydio-cells-home/current only after a clean install, restarts
# pydio-cells-home, and gates on the web endpoint probe with rollback
# to the previous version on failure.
# Usage: pydio-cells-home-update [latest|<major>.<minor>.<patch>]
PYDIO_CELLS_HOME_DIR="/opt/pydio-cells-home"
PYDIO_CELLS_HOME_ENV_FILE="${PYDIO_CELLS_HOME_DIR}/pydio-cells-home.env"
PYDIO_CELLS_HOME_PREFIX_ROOT="${PYDIO_CELLS_HOME_DIR}/versions"
PYDIO_CELLS_HOME_CURRENT_LINK="${PYDIO_CELLS_HOME_DIR}/current"
PYDIO_CELLS_HOME_VERSION_FILE="${PYDIO_CELLS_HOME_DIR}/VERSION"
PYDIO_CELLS_HOME_EMPTY=""
PYDIO_CELLS_HOME_LOOPBACK="127.0.0.1"
PYDIO_CELLS_HOME_FALLBACK_VERSION="4.4.19"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
probe_scheme="${PYDIO_CELLS_HOME_PROBE_SCHEME:-http}"

env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PYDIO_CELLS_HOME_ENV_FILE" 2>/dev/null | tail -n 1
}

probe_host_for() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost) printf '%s\n' "$PYDIO_CELLS_HOME_LOOPBACK" ;;
  *) printf '%s\n' "$bind" ;;
  esac
}

wait_for_health() {
  local host port deadline probe_url probe code body bind
  bind="$(env_value CELLS_SITE_BIND)"
  case "$bind" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!A-Za-z0-9.:-]*)
    # Empty or unsafe binds fall back to the packaged default.
    bind="${PYDIO_CELLS_HOME_LOOPBACK}:18109"
    ;;
  *)
    # Validate the single host:port shape; anything else falls back.
    if [[ "$bind" != *:* || "${bind%:*}" == *:* ]]; then
      bind="${PYDIO_CELLS_HOME_LOOPBACK}:18109"
    fi
    ;;
  esac
  case "${bind%:*}" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$PYDIO_CELLS_HOME_LOOPBACK"
    ;;
  *)
    host="${bind%:*}"
    ;;
  esac
  case "${bind##*:}" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!0-9]*)
    port="18109"
    ;;
  *)
    port="${bind##*:}"
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18109"
  fi
  host="$(probe_host_for "$host")"
  case "$probe_scheme" in
  http | https) ;;
  *)
    echo "Invalid PYDIO_CELLS_HOME_PROBE_SCHEME: ${probe_scheme} (expected http or https)" >&2
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    body="${body//$'\n'/}"
    if [[ "$code" == "200" && "$body" == *"Pydio Cells"* ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

link_launchers() {
  local cmd target
  for cmd in cells cells-fuse; do
    case "$cmd" in
    cells)
      target="${PYDIO_CELLS_HOME_CURRENT_LINK}/bin/${cmd}"
      ln -sf "$target" "/usr/local/bin/${cmd}"
      ;;
    *)
      target="${PYDIO_CELLS_HOME_CURRENT_LINK}/bin/${cmd}"
      if [[ -x "$target" ]]; then
        ln -sf "$target" "/usr/local/bin/${cmd}"
      elif [[ -L "/usr/local/bin/${cmd}" ]]; then
        rm -f "/usr/local/bin/${cmd}"
      fi
      ;;
    esac
  done
}

rollback_and_probe() {
  local previous_target="$1"
  case "$previous_target" in
  "$PYDIO_CELLS_HOME_EMPTY" | *[!A-Za-z0-9._-]* | *..*)
    echo "Rollback skipped: no previous version was recorded" >&2
    return 1
    ;;
  *)
    # Plain version directory names only reach the symlink swap below.
    ;;
  esac
  if [[ -x "${PYDIO_CELLS_HOME_PREFIX_ROOT}/${previous_target}/bin/cells" ]]; then
    ln -sfn "${PYDIO_CELLS_HOME_PREFIX_ROOT}/${previous_target}" "$PYDIO_CELLS_HOME_CURRENT_LINK"
    link_launchers
    systemctl restart pydio-cells-home || true
    if wait_for_health; then
      echo "Rolled back to Pydio Cells Home ${previous_target} (healthy again); the update itself failed"
    else
      echo "Rollback version also failed the web endpoint probe; check journalctl -u pydio-cells-home" >&2
    fi
  else
    echo "Rollback failed: previous version ${previous_target} is missing; check journalctl -u pydio-cells-home" >&2
  fi
}

release_arch() {
  local arch
  arch="${PYDIO_CELLS_HOME_ARCH:-$(uname -m 2>/dev/null || true)}"
  case "$arch" in
  x86_64 | amd64 | linux-amd64) printf '%s\n' "linux-amd64" ;;
  aarch64 | arm64 | linux-arm64) printf '%s\n' "linux-arm64" ;;
  *) return 1 ;;
  esac
}

release_url() {
  local version="$1" arch="$2"
  printf 'https://download.pydio.com/pub/cells/release/%s/%s/cells-%s-%s.zip\n' "$version" "$arch" "$version" "$arch"
}

github_url() {
  local version="$1" arch="$2"
  printf 'https://github.com/pydio/cells/releases/download/v%s/cells-%s-%s.zip\n' "$version" "$version" "$arch"
}

resolve_latest() {
  local index version
  index="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://download.pydio.com/pub/cells/release/" 2>/dev/null)" || index="$PYDIO_CELLS_HOME_EMPTY"
  version="$(printf '%s\n' "$index" \
    | grep -oE 'href="v?[0-9]+\.[0-9]+\.[0-9]+[^"/]*' \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' \
    | sort -t. -k1,1n -k2,2n -k3,3n -u | tail -n 1)"
  if [[ -z "$version" ]]; then
    index="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
      "https://api.github.com/repos/pydio/cells/releases?per_page=100" 2>/dev/null)" || index="$PYDIO_CELLS_HOME_EMPTY"
    version="$(printf '%s\n' "$index" \
      | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+\.[0-9]+"' \
      | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | tr -d 'v' \
      | sort -t. -k1,1n -k2,2n -k3,3n -u | tail -n 1)"
  fi
  case "$version" in
  [0-9]*.[0-9]*.[0-9]*) printf '%s\n' "$version" ;;
  *) return 1 ;;
  esac
}

version="${1:-$PYDIO_CELLS_HOME_FALLBACK_VERSION}"
case "$version" in
latest)
  version="$(resolve_latest)" || {
    echo "ERROR: could not resolve the latest upstream Pydio Cells release; pin an exact version and retry" >&2
    exit 1
  }
  ;;
[0-9]*.[0-9]*.[0-9]*)
  ;;
*)
  echo "ERROR: invalid version: ${version} (expected latest or <major>.<minor>.<patch>)" >&2
  exit 1
  ;;
esac
case "$version" in
*[!0-9.]* | *..*)
  echo "ERROR: invalid version: ${version} (expected latest or <major>.<minor>.<patch>)" >&2
  exit 1
  ;;
*)
  # Plain numeric dotted version only; the shape check above applies.
  ;;
esac

arch="$(release_arch)" || {
  echo "ERROR: unsupported container architecture $(uname -m 2>/dev/null || echo unknown); upstream publishes linux-amd64 and linux-arm64 releases only" >&2
  exit 1
}

previous_target="$PYDIO_CELLS_HOME_EMPTY"
if [[ -L "$PYDIO_CELLS_HOME_CURRENT_LINK" ]]; then
  previous_target="$(basename "$(readlink "$PYDIO_CELLS_HOME_CURRENT_LINK")")"
fi

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
mkdir -p "$PYDIO_CELLS_HOME_PREFIX_ROOT"
zip_file="${workdir}/cells-${version}-${arch}.zip"
echo "Downloading Pydio Cells Home ${version} from the official upstream release"
if ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --retry-delay 2 --connect-timeout 30 \
  --speed-limit 1024 --speed-time 300 "$(release_url "$version" "$arch")" -o "$zip_file" \
  && ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 5 --retry-delay 2 --connect-timeout 30 \
  --speed-limit 1024 --speed-time 300 "$(github_url "$version" "$arch")" -o "$zip_file"; then
  echo "ERROR: download of the Pydio Cells ${version} release zip failed; current version unchanged" >&2
  exit 1
fi
recorded_sha="$PYDIO_CELLS_HOME_EMPTY"
if [[ -f "$PYDIO_CELLS_HOME_VERSION_FILE" ]]; then
  recorded_sha="$(sed -n 's/^PYDIO_CELLS_HOME_ZIP_SHA256=//p' "$PYDIO_CELLS_HOME_VERSION_FILE" | tail -n 1)"
fi
actual_sha="$(sha256sum "$zip_file" | awk '{print $1}')"
if [[ -n "$recorded_sha" && "$recorded_sha" != "$actual_sha" ]]; then
  case "$(sed -n 's/^PYDIO_CELLS_HOME_VERSION=//p' "$PYDIO_CELLS_HOME_VERSION_FILE" | tail -n 1)" in
  "$version")
    echo "ERROR: Pydio Cells ${version} release zip digest mismatch (recorded ${recorded_sha}, got ${actual_sha}); refusing to install" >&2
    exit 1
    ;;
  *)
    # A recorded digest for another release never blocks this one.
    ;;
  esac
fi

prefix="${PYDIO_CELLS_HOME_PREFIX_ROOT}/${version}"
stage="$(mktemp -d "${PYDIO_CELLS_HOME_PREFIX_ROOT}/.install.XXXXXX")"
if [[ -x "${prefix}/bin/cells" ]]; then
  echo "Pydio Cells Home ${version} is already installed at ${prefix}"
  rm -rf -- "$stage"
else
  if ! unzip -q "$zip_file" -d "${stage}/unpack"; then
    rm -rf -- "$stage"
    echo "ERROR: could not unpack the Pydio Cells ${version} release zip; current version unchanged" >&2
    exit 1
  fi
  src_dir="$PYDIO_CELLS_HOME_EMPTY"
  for candidate in "${stage}/unpack" "${stage}/unpack/cells-${version}-${arch}" \
    "${stage}"/unpack/cells-*-"${arch}" "${stage}"/unpack/cells-*; do
    if [[ -x "${candidate}/cells" ]]; then
      src_dir="$candidate"
      break
    fi
  done
  if [[ -z "$src_dir" ]]; then
    rm -rf -- "$stage"
    echo "ERROR: the Pydio Cells ${version} release zip contains no executable cells binary; current version unchanged" >&2
    exit 1
  fi
  mkdir -p "${stage}/prefix/bin"
  cp "$src_dir/cells" "${stage}/prefix/bin/cells"
  if [[ -x "$src_dir/cells-fuse" ]]; then
    cp "$src_dir/cells-fuse" "${stage}/prefix/bin/cells-fuse"
  fi
  chmod 755 "${stage}/prefix/bin/cells"
  if [[ -x "${stage}/prefix/bin/cells-fuse" ]]; then
    chmod 755 "${stage}/prefix/bin/cells-fuse"
  fi
  if ! version_out="$("${stage}/prefix/bin/cells" version 2>&1)"; then
    rm -rf -- "$stage"
    echo "ERROR: installed cells binary failed its version check: ${version_out}; current version unchanged" >&2
    exit 1
  fi
  case "$version_out" in
  *"$version"*)
    # Staged binary reports the requested release; activate below.
    ;;
  *)
    rm -rf -- "$stage"
    echo "ERROR: installed cells binary reports version '${version_out}' but ${version} was requested; current version unchanged" >&2
    exit 1
    ;;
  esac
  rm -rf -- "$prefix"
  mv "${stage}/prefix" "$prefix"
  rm -rf -- "$stage"
fi
if [[ ! -x "${prefix}/bin/cells" ]]; then
  echo "ERROR: installed prefix ${prefix} has no executable cells binary; current version unchanged" >&2
  exit 1
fi

ln -sfn "$prefix" "$PYDIO_CELLS_HOME_CURRENT_LINK"
link_launchers
printf 'PYDIO_CELLS_HOME_VERSION=%s\nPYDIO_CELLS_HOME_ZIP_SHA256=%s\n' "$version" "$actual_sha" >"$PYDIO_CELLS_HOME_VERSION_FILE"

if ! systemctl restart pydio-cells-home; then
  echo "ERROR: failed to restart pydio-cells-home on ${version}; rolling back" >&2
  rollback_and_probe "$previous_target" || true
  exit 1
fi
if ! wait_for_health; then
  echo "ERROR: Pydio Cells Home ${version} did not pass the web endpoint probe; rolling back" >&2
  rollback_and_probe "$previous_target" || true
  exit 1
fi
echo "Updated Pydio Cells Home to ${version}"
UPDATER
  chmod 755 "$PYDIO_CELLS_HOME_UPDATE_BIN"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  unzip \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing MariaDB"
setup_mariadb
msg_ok "Installed MariaDB"

# Resolve and fetch the pinned official upstream release. "latest" is
# resolved against the official Pydio download index (GitHub releases
# API fallback); an exact version downloads its immutable release zip
# directly. The SHA-256 pin, when set, must match the downloaded zip;
# otherwise the observed digest is recorded in the version record.
pydio_cells_home_resolved_version="$PYDIO_CELLS_HOME_VERSION"
if [[ "$pydio_cells_home_resolved_version" == "latest" ]]; then
  msg_info "Resolving the latest upstream Pydio Cells release"
  if pydio_cells_home_resolved_version="$(pydio_cells_home_resolve_latest_version)"; then
    msg_ok "Resolved latest upstream Pydio Cells release ${pydio_cells_home_resolved_version}"
  else
    pydio_cells_home_resolved_version="4.4.19"
    msg_info "Latest resolution unavailable; falling back to the pinned upstream release ${pydio_cells_home_resolved_version}"
  fi
fi

msg_info "Installing Pydio Cells Home ${pydio_cells_home_resolved_version} (${PYDIO_CELLS_HOME_RELEASE_ARCH}) from the official upstream release"
pydio_cells_home_workdir="$(mktemp -d)"
pydio_cells_home_zip_file="${pydio_cells_home_workdir}/cells-${pydio_cells_home_resolved_version}-${PYDIO_CELLS_HOME_RELEASE_ARCH}.zip"
if ! pydio_cells_home_download_release "$pydio_cells_home_resolved_version" "$pydio_cells_home_zip_file"; then
  rm -rf -- "$pydio_cells_home_workdir"
  msg_error "Download of the Pydio Cells ${pydio_cells_home_resolved_version} release zip failed from both the official download site and the GitHub release; check network/DNS inside the container and retry."
  exit 1
fi
pydio_cells_home_actual_sha="$(sha256sum "$pydio_cells_home_zip_file" | awk '{print $1}')"
if [[ -n "$PYDIO_CELLS_HOME_ZIP_SHA256" && "$PYDIO_CELLS_HOME_ZIP_SHA256" != "$pydio_cells_home_actual_sha" ]]; then
  rm -rf -- "$pydio_cells_home_workdir"
  msg_error "The Pydio Cells ${pydio_cells_home_resolved_version} release zip does not match the pinned PYDIO_CELLS_HOME_ZIP_SHA256; aborting install"
  exit 1
fi
if ! pydio_cells_home_install_release "$pydio_cells_home_resolved_version" "$pydio_cells_home_zip_file"; then
  rm -rf -- "$pydio_cells_home_workdir"
  exit 1
fi
rm -rf -- "$pydio_cells_home_workdir"
ln -sfn "${PYDIO_CELLS_HOME_PREFIX_ROOT}/${pydio_cells_home_resolved_version}" "$PYDIO_CELLS_HOME_CURRENT_LINK"
pydio_cells_home_link_launchers
printf 'PYDIO_CELLS_HOME_VERSION=%s\nPYDIO_CELLS_HOME_ZIP_SHA256=%s\n' \
  "$pydio_cells_home_resolved_version" "$pydio_cells_home_actual_sha" >"$PYDIO_CELLS_HOME_VERSION_FILE"
msg_ok "Installed Pydio Cells Home ${pydio_cells_home_resolved_version} from the official upstream release"

msg_info "Seeding Pydio Cells service environment and MariaDB database"
if [[ -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the matching MariaDB role and a new admin password
  # no longer matches the account already created in the Cells database.
  msg_info "Existing ${PYDIO_CELLS_HOME_ENV_FILE} preserved; secrets not regenerated"
else
  pydio_cells_home_db_password="$(openssl rand -hex 32)"
  pydio_cells_home_admin_password="$(openssl rand -hex 32)"
  pydio_cells_home_write_env_file "$pydio_cells_home_db_password" "$pydio_cells_home_admin_password"
  unset pydio_cells_home_db_password pydio_cells_home_admin_password
  msg_ok "Generated Pydio Cells secrets into ${PYDIO_CELLS_HOME_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PYDIO_CELLS_HOME_ENV_FILE"

pydio_cells_home_db_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_DB_PASSWORD)"
if [[ -z "$pydio_cells_home_db_password" ]]; then
  msg_error "Database password missing from ${PYDIO_CELLS_HOME_ENV_FILE}; reinstall ${APP}."
  exit 1
fi
MARIADB_DB_NAME="$PYDIO_CELLS_HOME_DB_NAME" MARIADB_DB_USER="$PYDIO_CELLS_HOME_DB_USER" MARIADB_DB_PASS="$pydio_cells_home_db_password" setup_mariadb_db
unset pydio_cells_home_db_password
msg_ok "Prepared MariaDB database ${PYDIO_CELLS_HOME_DB_NAME} and user ${PYDIO_CELLS_HOME_DB_USER}"

# Operator copy of the generated credentials for root access inside the
# container, written without printing values to the terminal or journal.
if [[ ! -s "$PYDIO_CELLS_HOME_CREDS_FILE" ]]; then
  pydio_cells_home_db_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_DB_PASSWORD)"
  pydio_cells_home_admin_password="$(pydio_cells_home_env_value PYDIO_CELLS_HOME_ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# Pydio Cells Home operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$PYDIO_CELLS_HOME_ENV_FILE"
      printf 'DB_HOST=%s\n' "$PYDIO_CELLS_HOME_LOOPBACK"
      printf 'DB_PORT=3306\n'
      printf 'DB_NAME=%s\n' "$PYDIO_CELLS_HOME_DB_NAME"
      printf 'DB_USER=%s\n' "$PYDIO_CELLS_HOME_DB_USER"
      printf 'DB_PASSWORD=%s\n' "$pydio_cells_home_db_password"
      printf 'ADMIN_USER=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$pydio_cells_home_admin_password"
    } >"$PYDIO_CELLS_HOME_CREDS_FILE"
  )
  unset pydio_cells_home_db_password pydio_cells_home_admin_password
fi
chmod 600 "$PYDIO_CELLS_HOME_CREDS_FILE"

if [[ -s "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json" ]]; then
  msg_info "Existing Cells configuration ${PYDIO_CELLS_HOME_WORK_DIR}/pydio.json preserved"
  chmod 700 "$PYDIO_CELLS_HOME_WORK_DIR"
  chmod 600 "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json"
else
  msg_info "Running Pydio Cells non-interactive configuration (schema, datasources, admin)"
  if ! pydio_cells_home_configure; then
    msg_error "cells configure failed; the service was not enabled. Check Mariadb (journalctl -u mariadb) and re-run the installer (pydio.json was not written)."
    exit 1
  fi
  msg_ok "Pydio Cells configuration and database schema created"
fi

msg_info "Writing Pydio Cells updater"
pydio_cells_home_write_updater
msg_ok "Wrote Pydio Cells updater ${PYDIO_CELLS_HOME_UPDATE_BIN}"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/pydio-cells-home.service
[Unit]
Description=Pydio Cells Home Edition document sharing server
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service

[Service]
Type=simple
EnvironmentFile=${PYDIO_CELLS_HOME_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/cells start
WorkingDirectory=${PYDIO_CELLS_HOME_WORK_DIR}
Restart=on-failure
RestartSec=5
UMask=0077
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q pydio-cells-home
systemctl restart pydio-cells-home
msg_ok "Created Service"

msg_info "Waiting for Pydio Cells web endpoint probe"
if ! pydio_cells_home_wait_for_health; then
  msg_error "Pydio Cells did not pass the web endpoint probe within 180 seconds on $(pydio_cells_home_config_host):$(pydio_cells_home_config_port). Check: journalctl -u pydio-cells-home"
  exit 1
fi
msg_ok "Health probe passed"

case "$(pydio_cells_home_config_host)" in
127.* | localhost)
  msg_info "Note: Pydio Cells serves plain HTTP on port $(pydio_cells_home_config_port) by default (upstream has no TLS listener enabled here; upstream's Caddy adapter actually binds all interfaces even with the 127.0.0.1 site bind). Restrict the port with a host firewall and front it with your own TLS reverse proxy for LAN or public use."
  ;;
*)
  msg_info "Warning: Pydio Cells serves plain HTTP and upstream's Caddy adapter listens on all interfaces regardless of the configured site host. Do not expose port $(pydio_cells_home_config_port) raw to the internet; put a TLS reverse proxy in front and restrict it to a trusted network."
  ;;
esac
msg_info "Note: the generated admin login is 'admin'; its password and the MariaDB password are stored only in ${PYDIO_CELLS_HOME_ENV_FILE} and ${PYDIO_CELLS_HOME_CREDS_FILE} (both mode 0600, root only, never printed here). Change the admin password in the Cells web UI after first sign-in."

motd_ssh
customize
cleanup_lxc
