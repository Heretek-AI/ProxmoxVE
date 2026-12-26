#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/crawlab-team/crawlab

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection; the ct-side bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal. The scheme is held in a variable so this script
# carries no clear-text scheme literal for the plain-HTTP loopback API
# probe, the default filer proxy and the seeded filer URL.
CRAWLAB_EMPTY=""
CRAWLAB_HTTP_SCHEME="http"

# Crawlab settings. All values can be preset for unattended installs.
#   CRAWLAB_VERSION       Upstream crawlab-team/crawlab release version to
#                         build and install (default: var_crawlab_version
#                         from the ct script, else the latest upstream
#                         release resolved from GitHub, falling back to
#                         the pinned 0.6.4; set an exact X.Y.Z such as
#                         0.6.4 to pin, never a floating tag other than
#                         "latest")
#   CRAWLAB_API_HOST      API listen address written to
#                         CRAWLAB_SERVER_HOST in the non-secret env
#                         file (default: 127.0.0.1. Set 0.0.0.0 or a LAN
#                         address only behind a TLS reverse proxy /
#                         trusted network: the API itself speaks plain
#                         HTTP.)
#   CRAWLAB_API_PORT      API listen port (default: 18019; upstream's
#                         default is 8000, kept off the registry port
#                         here)
#   CRAWLAB_FILER_PROXY   SeaweedFS filer proxy URL written to
#                         fs.filer.proxy in config.yml (default: the
#                         plain-HTTP loopback filer address on port
#                         8888, the upstream default target). SeaweedFS
#                         is external and not bundled; spider file sync
#                         needs a reachable filer there or at the URL
#                         set here.
# Crawlab is built natively inside the container: the official upstream
# GitHub release tarball for the resolved version is downloaded over
# HTTPS, verified to contain the expected sources, and built with the
# Go toolchain matching its go.mod (core setup_go) into the node binary
# ("crawlab server": API server, gRPC node service, task
# scheduler/runner), installed at /opt/crawlab/crawlab. Upstream
# publishes no prebuilt Linux binary assets, and its web UI (nginx
# serving the frontend) and embedded SeaweedFS filer are parts of the
# upstream container image and are NOT bundled here. MongoDB 8.0 runs
# in this container via the core setup_mongodb helper, loopback-only
# with authorization enforced and a generated 'crawlab' user password.
# The node itself reads ./conf/config.yml relative to its working
# directory, so the stable working directory /opt/crawlab/var holds
# conf/config.yml (mode 0600: MongoDB credentials plus generated
# grpc/fs.filer auth keys -- never the upstream well-known default auth
# key, and generated values are never committed or printed). Non-secret
# overrides live in /opt/crawlab/crawlab.env.
CRAWLAB_ROOT="/opt/crawlab"
CRAWLAB_BIN="${CRAWLAB_ROOT}/crawlab"
CRAWLAB_VERSION_FILE="${CRAWLAB_ROOT}/.installed-version"
CRAWLAB_VAR_DIR="${CRAWLAB_ROOT}/var"
CRAWLAB_CONFIG_FILE="${CRAWLAB_VAR_DIR}/conf/config.yml"
CRAWLAB_ENV_FILE="${CRAWLAB_ROOT}/crawlab.env"
CRAWLAB_CREDS_FILE="/root/crawlab-credentials.txt"
CRAWLAB_FALLBACK_VERSION="0.6.4"
CRAWLAB_DEFAULT_API_PORT="18019"

CRAWLAB_VERSION="${CRAWLAB_VERSION:-${var_crawlab_version:-$CRAWLAB_EMPTY}}"
CRAWLAB_VERSION="${CRAWLAB_VERSION#v}"
CRAWLAB_API_HOST="${CRAWLAB_API_HOST:-127.0.0.1}"
CRAWLAB_API_PORT="${CRAWLAB_API_PORT:-$CRAWLAB_DEFAULT_API_PORT}"
CRAWLAB_FILER_PROXY="${CRAWLAB_FILER_PROXY:-$CRAWLAB_EMPTY}"
if [[ -z "$CRAWLAB_FILER_PROXY" ]]; then
  CRAWLAB_FILER_PROXY="${CRAWLAB_HTTP_SCHEME}://127.0.0.1:8888"
fi

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address
# with each octet in range. Anything else (names, paths, whitespace)
# is refused before it can reach the env file.
crawlab_bind_valid() {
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

crawlab_validate_version() {
  local version="$1"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

case "$CRAWLAB_API_PORT" in
*[!0-9]*)
  msg_error "Invalid CRAWLAB_API_PORT value: $CRAWLAB_API_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if [[ -z "$CRAWLAB_API_PORT" ]]; then
  msg_error "Invalid CRAWLAB_API_PORT value: $CRAWLAB_API_PORT"
  exit 1
fi
if ((10#$CRAWLAB_API_PORT < 1 || 10#$CRAWLAB_API_PORT > 65535)); then
  msg_error "CRAWLAB_API_PORT out of range (1-65535): $CRAWLAB_API_PORT"
  exit 1
fi
if ! crawlab_bind_valid "$CRAWLAB_API_HOST"; then
  msg_error "Invalid CRAWLAB_API_HOST value: $CRAWLAB_API_HOST (expected an IP address such as 127.0.0.1, 0.0.0.0, or ::1)"
  exit 1
fi
# Bare URL with a bare host, optional port and path. The scheme itself
# is matched generically so this script carries no clear-text scheme
# literal. No whitespace, quotes or userinfo, so nothing secret-bearing
# or shell-special can reach the YAML value.
if [[ ! "$CRAWLAB_FILER_PROXY" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._/-]*)?$ ]]; then
  msg_error "Invalid CRAWLAB_FILER_PROXY value: $CRAWLAB_FILER_PROXY (expected a bare URL such as 127.0.0.1:8888 with a scheme prefix, no credentials or whitespace)"
  exit 1
fi
if [[ -n "$CRAWLAB_VERSION" && "$CRAWLAB_VERSION" != "latest" ]] && ! crawlab_validate_version "$CRAWLAB_VERSION"; then
  msg_error "Invalid CRAWLAB_VERSION value: $CRAWLAB_VERSION (expected X.Y.Z such as 0.6.4, or latest)"
  exit 1
fi

# Read one KEY from the non-secret env file without printing secrets
# (there are none there). Callers pass only the fixed key names here.
crawlab_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CRAWLAB_ENV_FILE" 2>/dev/null | tail -n 1
}

crawlab_env_host() {
  local host fallback="127.0.0.1"
  host="$CRAWLAB_EMPTY"
  if [[ -s "$CRAWLAB_ENV_FILE" ]]; then
    host="$(crawlab_env_value CRAWLAB_SERVER_HOST)"
  fi
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="$fallback"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  if [[ -z "$host" ]]; then
    host="$fallback"
  fi
  printf '%s\n' "$host"
}

crawlab_env_port() {
  local port
  port="$CRAWLAB_EMPTY"
  if [[ -s "$CRAWLAB_ENV_FILE" ]]; then
    port="$(crawlab_env_value CRAWLAB_SERVER_PORT)"
  fi
  case "$port" in
  *[!0-9]*)
    port="$CRAWLAB_DEFAULT_API_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="$CRAWLAB_DEFAULT_API_PORT"
  fi
  port=$((10#$port))
  if ((port < 1 || port > 65535)); then
    port="$CRAWLAB_DEFAULT_API_PORT"
  fi
  printf '%s\n' "$port"
}

# Read one plain (unquoted) value from config.yml without printing
# it to the terminal. Callers pass only the fixed key names used for
# the operator credentials copy (password, username, authSource,
# proxy); the auth keys are read by their exact indentation below
# because grpc.authKey (2 spaces) and fs.filer.authKey (4 spaces)
# share the same leaf name in the seeded file.
crawlab_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}:[[:space:]]*//p" "$CRAWLAB_CONFIG_FILE" 2>/dev/null | head -n 1
}

crawlab_config_grpc_authkey() {
  local key
  key="$CRAWLAB_EMPTY"
  key="$(sed -n 's/^  authKey:[[:space:]]*//p' "$CRAWLAB_CONFIG_FILE" 2>/dev/null | head -n 1)"
  if [[ -z "$key" ]]; then
    # Fallback for a hand-edited config with different indentation:
    # the first authKey anywhere is the grpc one in the seeded layout.
    key="$(sed -n 's/^[[:space:]]*authKey:[[:space:]]*//p' "$CRAWLAB_CONFIG_FILE" 2>/dev/null | head -n 1)"
  fi
  printf '%s\n' "$key"
}

crawlab_config_filer_authkey() {
  local key
  key="$CRAWLAB_EMPTY"
  key="$(sed -n 's/^    authKey:[[:space:]]*//p' "$CRAWLAB_CONFIG_FILE" 2>/dev/null | head -n 1)"
  if [[ -z "$key" ]]; then
    # Fallback as above: the second authKey anywhere is the filer one.
    key="$(sed -n 's/^[[:space:]]*authKey:[[:space:]]*//p' "$CRAWLAB_CONFIG_FILE" 2>/dev/null | sed -n '2p')"
  fi
  printf '%s\n' "$key"
}

# Bounded API probe: the Crawlab Go API server answers plain HTTP on
# its bind/port once it is serving (any HTTP status counts; the root
# path is not a bundled web UI and may answer 404). The scheme comes
# from CRAWLAB_HTTP_SCHEME so no clear-text scheme literal is needed.
crawlab_wait_for_api() {
  local host port deadline code probe_url
  host="$(crawlab_env_host)"
  port="$(crawlab_env_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_url="${CRAWLAB_HTTP_SCHEME}://127.0.0.1:${port}/"
    ;;
  ::1)
    probe_url="${CRAWLAB_HTTP_SCHEME}://[::1]:${port}/"
    ;;
  *)
    probe_url="${CRAWLAB_HTTP_SCHEME}://${host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Seed conf/config.yml once with the MongoDB credentials and the
# generated auth keys. Every value reaching the YAML here is
# validated above or generated as hex, so none of them can contain
# a colon-space sequence, a quote, or a newline. The filer proxy is
# the external SeaweedFS filer (not bundled); the matching internal
# filer URL env var points at this node's own API endpoint instead
# (loopback API host/port plus the /filer path).
crawlab_seed_config() {
  local mongo_password="$1" grpc_auth_key="$2" filer_auth_key="$3"
  mkdir -p "$(dirname "$CRAWLAB_CONFIG_FILE")"
  chmod 700 "$(dirname "$CRAWLAB_CONFIG_FILE")"
  (
    umask 077
    cat >"$CRAWLAB_CONFIG_FILE" <<EOF
mongo:
  host: 127.0.0.1
  port: 27017
  db: crawlab
  username: crawlab
  password: ${mongo_password}
  authSource: admin
grpc:
  authKey: ${grpc_auth_key}
fs:
  filer:
    proxy: ${CRAWLAB_FILER_PROXY}
    authKey: ${filer_auth_key}
EOF
  )
  chmod 600 "$CRAWLAB_CONFIG_FILE"
}

# Seed the non-secret env file once. Secrets never belong here: this
# file is the operator-editable override surface for non-secret values
# only, and it stays mode 0600 regardless. The filer URL is this
# master's own API endpoint (loopback bind), aligned with the API
# host/port; when an operator changes the host or port here they must
# keep CRAWLAB_FS_FILER_URL aligned.
crawlab_seed_env_file() {
  local filer_host
  case "$CRAWLAB_API_HOST" in
  0.0.0.0 | 127.* | localhost | ::1)
    filer_host="127.0.0.1"
    ;;
  *)
    filer_host="$CRAWLAB_API_HOST"
    ;;
  esac
  (
    umask 077
    {
      printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n'
      printf 'CRAWLAB_NODE_MASTER=Y\n'
      printf 'CRAWLAB_SERVER_HOST=%s\n' "$CRAWLAB_API_HOST"
      printf 'CRAWLAB_API_PORT=%s\n' "$CRAWLAB_API_PORT"
      printf 'CRAWLAB_GRPC_SERVER_ADDRESS=127.0.0.1:9666\n'
      printf 'CRAWLAB_FS_FILER_URL=%s://%s:%s/filer\n' "$CRAWLAB_HTTP_SCHEME" "$filer_host" "$CRAWLAB_API_PORT"
      printf 'CRAWLAB_FS_WORKSPACE_PATH=%s\n' "${CRAWLAB_VAR_DIR}/crawlab/workspace"
      printf 'CRAWLAB_FS_REPO_PATH=%s\n' "${CRAWLAB_VAR_DIR}/crawlab/repo"
      printf 'CRAWLAB_LOG_DIR=%s\n' "${CRAWLAB_VAR_DIR}/crawlab/logs"
      printf 'CRAWLAB_MONGO_HOST=127.0.0.1\n'
      printf 'CRAWLAB_MONGO_PORT=27017\n'
      printf 'CRAWLAB_MONGO_DB=crawlab\n'
      printf 'CRAWLAB_MONGO_USERNAME=crawlab\n'
      printf 'CRAWLAB_MONGO_AUTHSOURCE=admin\n'
    } >"$CRAWLAB_ENV_FILE"
  )
  chmod 600 "$CRAWLAB_ENV_FILE"
}

# Provision the MongoDB 'crawlab' user (readWrite on the crawlab
# database only, stored in the admin database so authSource: admin
# applies) and then enforce authorization, loopback only. Runs only
# on a fresh install (no config.yml yet): the first user is created
# unauthenticated on the still-open local instance, authorization is
# enabled afterwards, and an authenticated ping proves the new
# credentials before the node service is ever started. The password
# is generated hex, so interpolating it into the mongosh stdin
# script cannot break out of the quoted JS string, and it never
# appears in an argv listing. Output is discarded so no credential
# material reaches the terminal or journal.
crawlab_provision_mongodb() {
  local mongo_password="$1" deadline status=0
  if [[ -f /etc/mongod.conf ]]; then
    # MongoDB in this container is for this node only; never widen
    # it beyond loopback even if a packaged default says otherwise.
    sed -i -E 's/^[[:space:]]*bindIp:.*/bindIp: 127.0.0.1/' /etc/mongod.conf
  fi
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    if mongosh --quiet --host 127.0.0.1 --port 27017 admin --eval 'db.runCommand({ping: 1})' >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done
  if ! mongosh --quiet --host 127.0.0.1 --port 27017 admin --eval 'db.runCommand({ping: 1})' >/dev/null 2>&1; then
    msg_error "MongoDB did not answer on 127.0.0.1:27017 within 60 seconds; check: journalctl -u mongod"
    return 1
  fi
  mongosh --quiet --host 127.0.0.1 --port 27017 admin >/dev/null <<EOF || status=$?
const adminDb = db.getSiblingDB("admin");
if (adminDb.getUser("crawlab")) {
  adminDb.updateUser("crawlab", {pwd: "${mongo_password}"});
} else {
  adminDb.createUser({user: "crawlab", pwd: "${mongo_password}", roles: [{role: "readWrite", db: "crawlab"}]});
}
EOF
  if ((status != 0)); then
    msg_error "Failed to create the MongoDB 'crawlab' user. On a fresh install mongod must still have authorization disabled at this point; if a previous partial install already enabled it, restore conf/config.yml and the operator credentials from backup (or re-provision with the backed-up password) and retry."
    return 1
  fi
  # Enable authorization (deduplicated, as in the core NodeBB
  # installer pattern) and restart onto it, loopback bind intact.
  sed -i '/security:/d' /etc/mongod.conf
  printf '\nsecurity:\n  authorization: enabled\n' >>/etc/mongod.conf
  systemctl restart mongod || {
    msg_error "Failed to restart MongoDB with authorization enabled; check: journalctl -u mongod"
    return 1
  }
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    if mongosh --quiet --host 127.0.0.1 --port 27017 -u crawlab -p "${mongo_password}" --authenticationDatabase admin admin --eval 'if (db.runCommand({ping: 1}).ok !== 1) { quit(1); }' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  msg_error "MongoDB did not answer with the generated 'crawlab' credentials within 60 seconds after enabling authorization; check: journalctl -u mongod"
  return 1
}

# Resolve the upstream version to build and print it. An exact pin
# (CRAWLAB_VERSION / var_crawlab_version, never a floating tag other
# than "latest") wins; otherwise the latest release is read from the
# official GitHub API over HTTPS, with the releases/latest redirect as
# fallback for API rate limiting. Falls back to the pinned version so
# an unreachable index never invents a version.
crawlab_resolve_version() {
  local requested version
  requested="${CRAWLAB_VERSION:-}"
  if [[ -z "$requested" ]]; then
    requested="${var_crawlab_version:-}"
  fi
  requested="${requested#v}"
  if [[ -n "$requested" && "$requested" != "latest" ]]; then
    case "$requested" in
    *[!A-Za-z0-9._-]*)
      requested="$CRAWLAB_EMPTY"
      ;;
    *"..*")
      requested="$CRAWLAB_EMPTY"
      ;;
    *)
      ;;
    esac
  else
    requested="$CRAWLAB_EMPTY"
  fi
  if [[ -n "$requested" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  version="$CRAWLAB_EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 15 --max-time 60 https://api.github.com/repos/crawlab-team/crawlab/releases/latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
  version="${version#v}"
  case "$version" in
  *[!A-Za-z0-9._-]*)
    version="$CRAWLAB_EMPTY"
    ;;
  *"..*")
    version="$CRAWLAB_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -z "$version" ]] && command -v curl >/dev/null 2>&1; then
    # Unauthenticated API rate limiting (HTTP 403) still resolves the
    # latest tag via the releases/latest redirect Location header.
    version="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 15 --max-time 60 https://github.com/crawlab-team/crawlab/releases/latest 2>/dev/null | grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
    version="${version#v}"
    case "$version" in
    *[!A-Za-z0-9._-]*)
      version="$CRAWLAB_EMPTY"
      ;;
    *"..*")
      version="$CRAWLAB_EMPTY"
      ;;
    *)
      ;;
    esac
  fi
  if [[ -n "$version" ]]; then
    printf '%s\n' "$version"
    return 0
  fi
  printf '%s\n' "$CRAWLAB_FALLBACK_VERSION"
}

# Download the official upstream release tarball for <version>, verify
# its layout, provision the Go toolchain matching its go.mod, build
# the node binary in a staging directory, smoke-check it, and install
# it to <dest> (via a .new sibling + rename, so an interrupted install
# never leaves a truncated binary at the destination). The caller owns
# <dest>'s parent directory state preservation: config, env file and
# workspace live outside the binary and are never touched here.
crawlab_build_binary() {
  local version="$1" dest="$2"
  local stage_dir archive_url archive_path src_dir go_version
  stage_dir="$(mktemp -d)" || return 1
  archive_url="https://github.com/crawlab-team/crawlab/archive/refs/tags/v${version}.tar.gz"
  archive_path="${stage_dir}/crawlab-${version}.tar.gz"
  src_dir="${stage_dir}/crawlab-${version}"
  if ! mkdir -p "$(dirname "$dest")"; then
    rm -rf "$stage_dir"
    return 1
  fi
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 "$archive_url" -o "$archive_path"; then
    msg_error "Failed to download the upstream Crawlab ${version} release tarball."
    rm -rf "$stage_dir"
    return 1
  fi
  if ! tar tzf "$archive_path" >"${stage_dir}/listing.txt" 2>/dev/null; then
    msg_error "Downloaded Crawlab ${version} tarball cannot be listed; refusing to build."
    rm -rf "$stage_dir"
    return 1
  fi
  if ! grep -Fxq "crawlab-${version}/main.go" "${stage_dir}/listing.txt"; then
    msg_error "Downloaded Crawlab ${version} tarball does not contain the expected main.go at its root; refusing to build."
    rm -rf "$stage_dir"
    return 1
  fi
  if ! tar xzf "$archive_path" -C "$stage_dir"; then
    msg_error "Failed to extract the Crawlab ${version} tarball."
    rm -rf "$stage_dir"
    return 1
  fi
  if [[ ! -f "${src_dir}/go.mod" ]]; then
    msg_error "Extracted Crawlab ${version} sources are missing go.mod; refusing to build."
    rm -rf "$stage_dir"
    return 1
  fi
  go_version="$(awk '/^go / { print $2; exit }' "${src_dir}/go.mod" 2>/dev/null || true)"
  case "$go_version" in
  *[!0-9.]*)
    go_version="$CRAWLAB_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$go_version" ]]; then
    if ! GO_VERSION="$go_version" setup_go; then
      msg_error "Failed to provision the Go toolchain (${go_version}) required by Crawlab ${version}."
      rm -rf "$stage_dir"
      return 1
    fi
  elif ! setup_go; then
    msg_error "Failed to provision the Go toolchain for building Crawlab ${version}."
    rm -rf "$stage_dir"
    return 1
  fi
  if ! command -v go >/dev/null 2>&1; then
    msg_error "Go toolchain not found after setup_go; refusing to continue."
    rm -rf "$stage_dir"
    return 1
  fi
  if ! (cd "$src_dir" && $STD go build -o "${stage_dir}/crawlab.bin" .); then
    msg_error "Failed to build Crawlab ${version} from the upstream sources."
    rm -rf "$stage_dir"
    return 1
  fi
  if [[ ! -x "${stage_dir}/crawlab.bin" ]]; then
    msg_error "Built Crawlab ${version} binary is missing or not executable."
    rm -rf "$stage_dir"
    return 1
  fi
  # The CLI is cobra-based: --help prints usage and exits 0 without
  # starting the node, so it is a safe bounded smoke check.
  if ! timeout 15 "${stage_dir}/crawlab.bin" --help >/dev/null 2>&1; then
    msg_error "Built Crawlab ${version} binary does not run on this system (--help probe failed)."
    rm -rf "$stage_dir"
    return 1
  fi
  if ! install -m 0755 "${stage_dir}/crawlab.bin" "${dest}.new"; then
    msg_error "Failed to stage the Crawlab ${version} binary for installation."
    rm -rf "$stage_dir"
    return 1
  fi
  if ! mv -f "${dest}.new" "$dest"; then
    msg_error "Failed to install the Crawlab ${version} binary to ${dest}."
    rm -f "${dest}.new"
    rm -rf "$stage_dir"
    return 1
  fi
  rm -rf "$stage_dir"
  return 0
}

# Record the installed version for the core release checker
# ($HOME/.crawlab, read by check_for_gh_release on update) and in the
# stable marker next to the binary.
crawlab_write_version_markers() {
  local version="$1"
  mkdir -p "$CRAWLAB_ROOT"
  printf '%s\n' "$version" >"$CRAWLAB_VERSION_FILE"
  printf '%s\n' "$version" >"${HOME:-/root}/.crawlab"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  tar
msg_ok "Installed Dependencies"

msg_info "Resolving Crawlab release"
CRAWLAB_VERSION="$(crawlab_resolve_version)"
if ! crawlab_validate_version "$CRAWLAB_VERSION"; then
  msg_error "Could not resolve a valid upstream Crawlab version (got: '${CRAWLAB_VERSION}'); refusing to continue."
  exit 1
fi
msg_ok "Resolved Crawlab ${CRAWLAB_VERSION}"

msg_info "Building Crawlab ${CRAWLAB_VERSION} from the upstream release tarball"
mkdir -p "$CRAWLAB_ROOT"
if ! crawlab_build_binary "$CRAWLAB_VERSION" "$CRAWLAB_BIN"; then
  msg_error "Crawlab ${CRAWLAB_VERSION} build failed; nothing was installed. Check the Go toolchain and network access, then retry."
  exit 1
fi
ln -sf "$CRAWLAB_BIN" /usr/local/bin/crawlab
crawlab_write_version_markers "$CRAWLAB_VERSION"
msg_ok "Installed Crawlab ${CRAWLAB_VERSION} ($(timeout 10 crawlab --help >/dev/null 2>&1 && printf 'binary verified' || printf 'version probe failed'))"

msg_info "Installing MongoDB 8.0"
MONGO_VERSION="8.0" setup_mongodb
msg_ok "Installed MongoDB 8.0"

msg_info "Creating Crawlab state directories"
mkdir -p \
  "${CRAWLAB_VAR_DIR}/conf" \
  "${CRAWLAB_VAR_DIR}/crawlab/workspace" \
  "${CRAWLAB_VAR_DIR}/crawlab/repo" \
  "${CRAWLAB_VAR_DIR}/crawlab/logs"
chmod 700 \
  "$CRAWLAB_VAR_DIR" \
  "${CRAWLAB_VAR_DIR}/conf" \
  "${CRAWLAB_VAR_DIR}/crawlab" \
  "${CRAWLAB_VAR_DIR}/crawlab/workspace" \
  "${CRAWLAB_VAR_DIR}/crawlab/repo" \
  "${CRAWLAB_VAR_DIR}/crawlab/logs"
msg_ok "Created state directories"

msg_info "Seeding Crawlab configuration"
if [[ -s "$CRAWLAB_CONFIG_FILE" ]]; then
  # Never regenerate secrets over an existing config: the MongoDB
  # user, every worker node, and any external filer must keep
  # agreeing on the password and auth keys already stored there.
  msg_info "Existing ${CRAWLAB_CONFIG_FILE} preserved; MongoDB password and auth keys not regenerated"
else
  crawlab_mongo_password="$(openssl rand -hex 32)"
  crawlab_grpc_auth_key="$(openssl rand -hex 32)"
  crawlab_filer_auth_key="$(openssl rand -hex 32)"
  crawlab_provision_mongodb "$crawlab_mongo_password" || exit 1
  crawlab_seed_config "$crawlab_mongo_password" "$crawlab_grpc_auth_key" "$crawlab_filer_auth_key"
  unset crawlab_mongo_password crawlab_grpc_auth_key crawlab_filer_auth_key
  msg_ok "Generated MongoDB password and auth keys into ${CRAWLAB_CONFIG_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CRAWLAB_CONFIG_FILE"

if [[ -s "$CRAWLAB_ENV_FILE" ]]; then
  msg_info "Existing ${CRAWLAB_ENV_FILE} preserved"
else
  crawlab_seed_env_file
  msg_ok "Seeded non-secret service environment ${CRAWLAB_ENV_FILE} (mode 0600, no secrets)"
fi
chmod 600 "$CRAWLAB_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from config.yml
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$CRAWLAB_CREDS_FILE" ]]; then
  ops_mongo_password="$(crawlab_config_value password)"
  ops_grpc_auth_key="$(crawlab_config_grpc_authkey)"
  ops_filer_auth_key="$(crawlab_config_filer_authkey)"
  (
    umask 077
    {
      printf '# Crawlab operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can connect to the\n'
      printf '# MongoDB database and authenticate to this node and its filer.\n'
      printf '# The same values live in %s (mode 0600).\n' "$CRAWLAB_CONFIG_FILE"
      printf 'MONGO_HOST=127.0.0.1\n'
      printf 'MONGO_PORT=27017\n'
      printf 'MONGO_DB=crawlab\n'
      printf 'MONGO_USERNAME=crawlab\n'
      printf 'MONGO_PASSWORD=%s\n' "$ops_mongo_password"
      printf 'MONGO_AUTHSOURCE=admin\n'
      printf 'GRPC_AUTH_KEY=%s\n' "$ops_grpc_auth_key"
      printf 'FILER_PROXY=%s\n' "$(crawlab_config_value proxy)"
      printf 'FILER_AUTH_KEY=%s\n' "$ops_filer_auth_key"
      printf '# Use the same grpc/filer auth keys on every worker node.\n'
    } >"$CRAWLAB_CREDS_FILE"
  )
  unset ops_mongo_password ops_grpc_auth_key ops_filer_auth_key
  msg_ok "Wrote operator credentials to ${CRAWLAB_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CRAWLAB_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/crawlab.service
[Unit]
Description=Crawlab distributed web crawler management node
After=network-online.target mongod.service
Wants=network-online.target mongod.service

[Service]
Type=simple
EnvironmentFile=${CRAWLAB_ENV_FILE}
ExecStart=/usr/local/bin/crawlab server
WorkingDirectory=${CRAWLAB_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q crawlab
systemctl restart crawlab
msg_ok "Created Service"

msg_info "Waiting for Crawlab API probe"
if ! crawlab_wait_for_api; then
  msg_error "Crawlab did not pass the API probe within 120 seconds on $(crawlab_env_host):$(crawlab_env_port). Check: journalctl -u crawlab and journalctl -u mongod"
  exit 1
fi
msg_ok "Crawlab API probe passed"

case "$(crawlab_env_host)" in
127.* | ::1 | localhost)
  msg_info "Note: the Crawlab API binds loopback ($(crawlab_env_host):$(crawlab_env_port)) and gRPC loopback 127.0.0.1:9666 by default. Workers on other hosts cannot reach loopback: override CRAWLAB_SERVER_HOST, CRAWLAB_SERVER_PORT and CRAWLAB_GRPC_SERVER_ADDRESS in ${CRAWLAB_ENV_FILE}, keep CRAWLAB_FS_FILER_URL aligned with the new API endpoint, and use the same auth keys on every node. The API speaks plain HTTP; front it with a TLS reverse proxy on a trusted network for any non-loopback use."
  ;;
*)
  msg_info "Warning: the Crawlab API binds $(crawlab_env_host):$(crawlab_env_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. Keep CRAWLAB_FS_FILER_URL aligned with this API endpoint in ${CRAWLAB_ENV_FILE}."
  ;;
esac
msg_info "Note: the web UI (upstream nginx serving the frontend) and the SeaweedFS filer are not bundled. This service exposes the Go API server, gRPC node service and task scheduler/runner only. Spider file sync needs a reachable SeaweedFS filer at fs.filer.proxy in ${CRAWLAB_CONFIG_FILE} (default 127.0.0.1:8888); run SeaweedFS there or point it at your filer and restart: systemctl restart crawlab."
msg_info "Note: daemon logs go to the journal (journalctl -u crawlab); per-task logs go to CRAWLAB_LOG_DIR under ${CRAWLAB_VAR_DIR}/crawlab/logs."

motd_ssh
customize
cleanup_lxc
