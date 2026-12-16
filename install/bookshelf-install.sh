#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pennydreadful/bookshelf

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Bookshelf settings. All values can be preset for unattended installs.
#   BOOKSHELF_VERSION       Tap package version (default:
#                           0.4.21.20260911032746-git3ac41f7, the version
#                           pinned by homebrew-tap pkg/packages.json and
#                           its formula). Keep the pin in step with the tap
#                           package; see the releases-shaped manifest note
#                           at tap_pkg_install below.
#   BOOKSHELF_HOST          Listen address written to the env file as
#                           Readarr__Server__BindAddress (default:
#                           var_bookshelf_host from the ct script, else
#                           127.0.0.1, the tap formula service bind. Set
#                           0.0.0.0 or a LAN address only behind a TLS
#                           reverse proxy: the Kestrel server speaks plain
#                           HTTP.)
#   BOOKSHELF_PORT          Listen port written as Readarr__Server__Port
#                           (default: var_bookshelf_port from the ct
#                           script, else 18153, the tap registry port;
#                           upstream's Docker default is 8787)
#   TAP_ARCH                Tap package arch (default: linux-x86_64, the
#                           only arch the standalone pipeline publishes
#                           for this package)
#   TAP_RELEASE_BASE        Tap release base override (default: the
#                           per-package bookshelf-latest rolling release)
# The tap package is a self-locating launcher plus the self-contained
# .NET 6 publish tree (Readarr executable, bundled runtime, UI and
# Readarr.Update). It uses the embedded SQLite databases under the data
# directory by default and needs the host to resolve libsqlite3.so.0 and
# ICU libraries through the system loader path; the installer installs
# libsqlite3-0 and libicu-dev so those sonames resolve in a bare LXC.
# No generated secrets are required at install time: the first-run wizard
# in the web UI requires configuring authentication, creates the operator
# account there, and the app writes its generated API key into
# config.xml inside the mode-0700 data directory. Keep the env file mode
# 0600 anyway (it is the place optional PostgreSQL credentials belong);
# never print its values.
BOOKSHELF_VERSION="${BOOKSHELF_VERSION:-0.4.21.20260911032746-git3ac41f7}"
BOOKSHELF_HOST="${BOOKSHELF_HOST:-${var_bookshelf_host:-127.0.0.1}}"
BOOKSHELF_PORT="${BOOKSHELF_PORT:-${var_bookshelf_port:-18153}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The standalone
# launcher default is <package>/var/bookshelf inside the version
# directory, which a tap update would orphan; BOOKSHELF_DATA_DIR pins the
# formula var/bookshelf layout to the stable path below instead.
BOOKSHELF_DATA_DIR="/opt/bookshelf/var/bookshelf"
BOOKSHELF_ENV_FILE="/opt/bookshelf/bookshelf.env"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
bookshelf_host_valid() {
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

bookshelf_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  ((port >= 1 && port <= 65535))
}

bookshelf_version_valid() {
  local version="$1"
  [[ "$version" != "latest" && "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$version" != *".."* ]]
}

if ! bookshelf_port_valid "$BOOKSHELF_PORT"; then
  msg_error "Invalid BOOKSHELF_PORT value: $BOOKSHELF_PORT (expected 1-65535)"
  exit 1
fi
if ! bookshelf_host_valid "$BOOKSHELF_HOST"; then
  msg_error "Invalid BOOKSHELF_HOST value: $BOOKSHELF_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! bookshelf_version_valid "$BOOKSHELF_VERSION"; then
  msg_error "Invalid BOOKSHELF_VERSION value: $BOOKSHELF_VERSION (expected an exact version such as 0.4.21.20260911032746-git3ac41f7)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values to
# the terminal. Callers pass only the fixed key names below.
bookshelf_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BOOKSHELF_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind/port from the env file (operator-editable after install),
# falling back to the validated install-time values.
bookshelf_env_host() {
  local host=""
  if [[ -s "$BOOKSHELF_ENV_FILE" ]]; then
    host="$(bookshelf_env_value Readarr__Server__BindAddress)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$BOOKSHELF_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

bookshelf_env_port() {
  local port=""
  if [[ -s "$BOOKSHELF_ENV_FILE" ]]; then
    port="$(bookshelf_env_value Readarr__Server__Port)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$BOOKSHELF_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$BOOKSHELF_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
bookshelf_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream liveness route. GET /ping is the
# anonymous liveness endpoint used by upstream's s6 check; it answers
# HTTP 200 with JSON {"status":"OK"} without touching metadata providers
# or download clients. The probe checks the 200 status and both tokens.
bookshelf_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"OK"'* ]]
}

bookshelf_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(bookshelf_probe_host "$(bookshelf_env_host)")"
  port="$(bookshelf_env_port)"
  probe_url="http://${probe_host}:${port}/ping"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if bookshelf_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Host sonames the self-contained publish dlopens/links at runtime.
bookshelf_runtime_ready() {
  local libs
  libs="$(ldconfig -p 2>/dev/null || true)"
  [[ "$libs" == *libsqlite3.so.0* && "$libs" == *libicu* ]]
}

# Create the stable state directory outside the versioned keg. Never
# removes or truncates existing config.xml/databases.
bookshelf_prepare_dirs() {
  mkdir -p "$BOOKSHELF_DATA_DIR"
  chmod 700 "$BOOKSHELF_DATA_DIR"
}

# Seed the editable service env once; an existing file is preserved
# verbatim across reinstalls (never truncated, never regenerated).
bookshelf_seed_env() {
  if [[ -L "$BOOKSHELF_ENV_FILE" ]]; then
    msg_error "${BOOKSHELF_ENV_FILE} must not be a symlink; refusing to continue"
    return 1
  fi
  mkdir -p "$(dirname -- "$BOOKSHELF_ENV_FILE")"
  if [[ -e "$BOOKSHELF_ENV_FILE" ]]; then
    chmod 600 "$BOOKSHELF_ENV_FILE"
    msg_info "Existing ${BOOKSHELF_ENV_FILE} preserved; operator settings not overwritten"
    return 0
  fi
  (
    umask 077
    {
      printf '# Bookshelf service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart bookshelf\n'
      printf '# No generated secrets are seeded here: the first-run wizard in the web\n'
      printf '# UI requires configuring authentication, and the app writes its API key\n'
      printf '# into <BOOKSHELF_DATA_DIR>/config.xml inside a mode-0700 directory.\n'
      printf 'Readarr__Server__BindAddress=%s\n' "$BOOKSHELF_HOST"
      printf 'Readarr__Server__Port=%s\n' "$BOOKSHELF_PORT"
      printf 'BOOKSHELF_DATA_DIR=%s\n' "$BOOKSHELF_DATA_DIR"
      printf 'METADATA_URL=https://hardcover.bookinfo.pro\n'
      printf 'HARDCOVER=true\n'
      printf '# Optional external PostgreSQL (not used while these stay commented):\n'
      printf '# create the readarr-main, readarr-log and readarr-cache databases and\n'
      printf '# set the password here; never paste it into config.xml or a commit.\n'
      printf '#Readarr__Postgres__Host=127.0.0.1\n'
      printf '#Readarr__Postgres__Port=5432\n'
      printf '#Readarr__Postgres__User=bookshelf\n'
      printf '#Readarr__Postgres__Password=replace-with-database-password\n'
      printf '#Readarr__Postgres__MainDb=readarr-main\n'
      printf '#Readarr__Postgres__LogDb=readarr-log\n'
      printf '#Readarr__Postgres__CacheDb=readarr-cache\n'
    } >"$BOOKSHELF_ENV_FILE"
  )
  chmod 600 "$BOOKSHELF_ENV_FILE"
  msg_ok "Seeded ${BOOKSHELF_ENV_FILE} (mode 0600; no secrets generated)"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libicu-dev \
  libsqlite3-0 \
  zstd
msg_ok "Installed Dependencies"

if ! bookshelf_runtime_ready; then
  msg_error "Bookshelf runtime libraries not found after installing dependencies (need libsqlite3.so.0 and libicu via ldconfig); refusing to enable a service that cannot start."
  exit 1
fi
msg_ok "Verified host libsqlite3.so.0 and ICU runtime libraries"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (bookshelf-latest / bookshelf-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the bookshelf standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/bookshelf-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Bookshelf from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"<version>":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install bookshelf "$BOOKSHELF_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of bookshelf failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=bookshelf); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/bookshelf/current/bin/bookshelf ]]; then
  msg_error "Tap package activated but /opt/bookshelf/current/bin/bookshelf is missing or not executable."
  exit 1
fi
ln -sf /opt/bookshelf/current/bin/bookshelf /usr/local/bin/bookshelf
msg_ok "Installed Bookshelf from the tap (version ${BOOKSHELF_VERSION})"

# A standalone package whose launcher still references a Homebrew prefix
# was not relocated for a bare LXC; fail closed instead of enabling a
# service that cannot start without Linuxbrew.
bookshelf_launcher="$(readlink -f /opt/bookshelf/current/libexec/bookshelf 2>/dev/null || true)"
if [[ -z "$bookshelf_launcher" || ! -f "$bookshelf_launcher" ]]; then
  msg_error "Bookshelf launcher /opt/bookshelf/current/libexec/bookshelf is missing; refusing to enable a dead service."
  exit 1
fi
if grep -Eq '(/home/linuxbrew|/opt/brew)' "$bookshelf_launcher"; then
  msg_error "Bookshelf launcher still references a Homebrew prefix; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
  exit 1
fi
unset bookshelf_launcher

msg_info "Preparing Bookshelf data directory and service environment"
bookshelf_prepare_dirs
msg_ok "Prepared ${BOOKSHELF_DATA_DIR} (mode 0700)"
if ! bookshelf_seed_env; then
  exit 1
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/bookshelf.service
[Unit]
Description=Bookshelf ebook and audiobook collection manager (Readarr revival)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${BOOKSHELF_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/bookshelf
WorkingDirectory=/opt/bookshelf
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q bookshelf
systemctl restart bookshelf
msg_ok "Created Service"

msg_info "Waiting for Bookshelf health probe"
if ! bookshelf_wait_for_health; then
  msg_error "Bookshelf did not pass the /ping probe within 180 seconds on $(bookshelf_env_host):$(bookshelf_env_port). Check: journalctl -u bookshelf"
  exit 1
fi
msg_ok "Bookshelf health probe passed"

case "$(bookshelf_env_host)" in
127.* | localhost)
  msg_info "Note: Bookshelf binds loopback ($(bookshelf_env_host):$(bookshelf_env_port)) in plain HTTP. For LAN or public use set Readarr__Server__BindAddress/Readarr__Server__Port in ${BOOKSHELF_ENV_FILE}, put a TLS reverse proxy in front (the Kestrel server has no TLS listener configured here), and restart: systemctl restart bookshelf."
  ;;
*)
  msg_info "Warning: Bookshelf binds $(bookshelf_env_host):$(bookshelf_env_port) in plain HTTP (no TLS listener configured here). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: complete the first-run wizard in the web UI immediately and configure authentication there; no default account or password is seeded, and the app generates its API key into ${BOOKSHELF_DATA_DIR}/config.xml itself. Back up ${BOOKSHELF_ENV_FILE} and ${BOOKSHELF_DATA_DIR} as one unit; both survive updates and rollbacks."
msg_info "Note: metadata defaults to Hardcover (METADATA_URL=https://hardcover.bookinfo.pro, HARDCOVER=true); edit those keys in ${BOOKSHELF_ENV_FILE} for the Goodreads softcover variant (https://api.bookinfo.pro with HARDCOVER=false) before first start. Embedded SQLite is used by default; optional PostgreSQL is external and requires creating readarr-main, readarr-log and readarr-cache and setting Readarr__Postgres__* in the env file."
msg_info "Note: licence GPL-3.0-only (upstream is a GPLv3 derivative of Readarr and Prowlarr). Updates use /usr/bin/update with the exact pinned version ${BOOKSHELF_VERSION}; the rolling bookshelf-latest release ships a releases-shaped manifest so latest resolution fails closed. Check the existing Readarr metadata compatibility note before pointing an old Readarr database at this release."

motd_ssh
customize
cleanup_lxc
