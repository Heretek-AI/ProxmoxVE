#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/stumpapp/stump

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Stump settings. All values can be preset for unattended installs.
#   STUMP_VERSION       Tap package version (default: 0.1.16, the
#                       version pinned by the homebrew-tap formula;
#                       "latest" resolves from the tap manifest)
#   STUMP_IP            Listen address (default: var_stump_ip from
#                       the ct script, else 127.0.0.1, the tap formula
#                       service bind. Set 0.0.0.0 or a LAN address
#                       only behind a TLS reverse proxy / trusted
#                       network: the server itself speaks plain HTTP.)
#   STUMP_PORT          Listen port (default: 18027, the tap registry
#                       port; upstream's own default is 10801)
#   STUMP_PDFIUM_PATH   Absolute path to a host-supplied libpdfium
#                       library file (default: var_stump_pdfium_path
#                       from the ct script, else empty). PDFium is NOT
#                       bundled: only upstream's Docker image ships
#                       libpdfium, the binary releases do not, so
#                       without it opening/rendering PDFs fails with
#                       PdfConfigurationError. This is an honest
#                       limitation of the packaged binary, not a
#                       missing install step: supply the library
#                       yourself and point PDFIUM_PATH at the file
#                       itself (example: /usr/local/lib/libpdfium.so).
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package stump-latest rolling release, or
#                       stump-<version> when a version is pinned)
# The server embeds its SQLite database (stump.db) in the config
# directory alongside Stump.toml, created on first run; no external
# database is bundled or required. Configuration loads Stump.toml
# from STUMP_CONFIG_DIR with STUMP_* environment variables taking
# precedence, so the service environment below pins the bind, port,
# config dir and client dir instead of relying on upstream defaults
# (0.0.0.0:10801 and a client directory relative to the working
# directory). The host loader path must resolve libstdc++.so.6,
# libgcc_s.so.1, libm.so.6 and libc.so.6; PDFium (PDFIUM_PATH above)
# is likewise host-supplied.
STUMP_VERSION="${STUMP_VERSION:-0.1.16}"
STUMP_IP="${STUMP_IP:-${var_stump_ip:-127.0.0.1}}"
STUMP_PORT="${STUMP_PORT:-18027}"
STUMP_PDFIUM_PATH="${STUMP_PDFIUM_PATH:-${var_stump_pdfium_path:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. It mirrors
# the formula var/stump layout (/opt/stump/var/stump) while surviving
# current swaps, which would orphan a config dir kept inside the keg.
# It holds stump.db (bcrypt password hashes), so it is mode 0700.
STUMP_CONFIG_DIR="/opt/stump/var/stump"
STUMP_ENV_FILE="/opt/stump/stump.env"

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address
# with each octet in range. Anything else (names, paths, whitespace)
# is refused before it can reach the service environment.
stump_ip_valid() {
  local ip="$1" o1 o2 o3 o4 octet
  case "$ip" in
  0.0.0.0 | ::1 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

case "$STUMP_PORT" in
*[!0-9]* | '')
  msg_error "Invalid STUMP_PORT value: $STUMP_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((STUMP_PORT < 1 || STUMP_PORT > 65535)); then
  msg_error "STUMP_PORT out of range (1-65535): $STUMP_PORT"
  exit 1
fi
if ! stump_ip_valid "$STUMP_IP"; then
  msg_error "Invalid STUMP_IP value: $STUMP_IP (expected an IP address such as 127.0.0.1, 0.0.0.0, or ::1)"
  exit 1
fi
if [[ "$STUMP_VERSION" != "latest" && (! "$STUMP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$STUMP_VERSION" == *".."*) ]]; then
  msg_error "Invalid STUMP_VERSION value: $STUMP_VERSION"
  exit 1
fi
if [[ -n "$STUMP_PDFIUM_PATH" ]]; then
  if [[ ! "$STUMP_PDFIUM_PATH" =~ ^/[A-Za-z0-9._/-]+$ || "$STUMP_PDFIUM_PATH" == *"//"* || "$STUMP_PDFIUM_PATH" == *"/../"* || "$STUMP_PDFIUM_PATH" == *"/./"* ]]; then
    msg_error "Invalid STUMP_PDFIUM_PATH value: $STUMP_PDFIUM_PATH (expected an absolute path to the libpdfium library file itself, for example /usr/local/lib/libpdfium.so)"
    exit 1
  fi
fi

# Read one KEY from the service env file without printing anything.
# Callers pass only the fixed key names STUMP_IP / STUMP_PORT here.
stump_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$STUMP_ENV_FILE" 2>/dev/null | tail -n 1
}

# Listen address from the env file (operator-editable after install),
# falling back to the validated install-time address.
stump_config_ip() {
  local ip=""
  if [[ -s "$STUMP_ENV_FILE" ]]; then
    ip="$(stump_env_value STUMP_IP)"
  fi
  case "$ip" in
  '' | *[!A-Za-z0-9.:-]*)
    ip="$STUMP_IP"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$ip"
}

# Listen port from the env file (operator-editable after install),
# falling back to the validated install-time port.
stump_config_port() {
  local port=""
  if [[ -s "$STUMP_ENV_FILE" ]]; then
    port="$(stump_env_value STUMP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$STUMP_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$STUMP_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
stump_probe_host() {
  local ip="$1"
  case "$ip" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$ip"
    ;;
  esac
}

# Bounded web UI probe: Stump serves its packaged client bundle at
# the root, so GET / answers a 2xx/3xx response once it is serving
# (an unclaimed instance may redirect into its setup flow).
stump_wait_for_ui() {
  local ip port host deadline code probe_url
  ip="$(stump_config_ip)"
  port="$(stump_config_port)"
  host="$(stump_probe_host "$ip")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2* | 3*)
      return 0
      ;;
    *)
      # Any other result keeps probing until the deadline.
      ;;
    esac
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libstdc++6 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (stump-latest / stump-<version>, both with --latest=false),
# so the repository-wide releases/latest/download default in
# tap-pkg.func never resolves to this package. Point the helper at
# the per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$STUMP_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/stump-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/stump-${STUMP_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Stump from the homebrew-tap standalone release"
if ! tap_pkg_install stump "$STUMP_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of stump failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=stump); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/stump/current/bin/stump_server ]]; then
  msg_error "Tap package activated but /opt/stump/current/bin/stump_server is missing or not executable."
  exit 1
fi
if [[ ! -s /opt/stump/current/share/stump/client/index.html ]]; then
  msg_error "Tap package activated but the packaged web client is missing at /opt/stump/current/share/stump/client/index.html (STUMP_CLIENT_DIR would be broken)."
  exit 1
fi
ln -sf /opt/stump/current/bin/stump_server /usr/local/bin/stump_server
msg_ok "Installed Stump from the tap"

msg_info "Creating Stump state directory"
mkdir -p "$STUMP_CONFIG_DIR"
chmod 700 "$STUMP_CONFIG_DIR"
msg_ok "Created state directory"

# The binary answers --version from clap before any server or
# database startup (the formula test relies on the same order), so
# this probe is safe before the service exists. The UI probe after
# service start below is the authoritative check.
stump_version_probe="$(STUMP_CONFIG_DIR="$STUMP_CONFIG_DIR" stump_server --version 2>/dev/null || true)"
if [[ -n "$stump_version_probe" ]]; then
  msg_info "Stump binary: ${stump_version_probe}"
fi
unset stump_version_probe

msg_info "Seeding Stump service environment"
if [[ -s "$STUMP_ENV_FILE" ]]; then
  # Never overwrite an existing env file: operator edits to the
  # bind, port or PDFIUM_PATH must survive a reinstall.
  msg_info "Existing ${STUMP_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf 'STUMP_IP=%s\n' "$STUMP_IP"
      printf 'STUMP_PORT=%s\n' "$STUMP_PORT"
      printf 'STUMP_CONFIG_DIR=%s\n' "$STUMP_CONFIG_DIR"
      printf 'STUMP_CLIENT_DIR=%s\n' "/opt/stump/current/share/stump/client"
      if [[ -n "$STUMP_PDFIUM_PATH" ]]; then
        printf 'PDFIUM_PATH=%s\n' "$STUMP_PDFIUM_PATH"
      fi
    } >"$STUMP_ENV_FILE"
  )
  msg_ok "Wrote ${STUMP_ENV_FILE} (mode 0600)"
fi
chmod 600 "$STUMP_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/stump.service
[Unit]
Description=Stump comics, manga and digital book server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${STUMP_ENV_FILE}
ExecStart=/usr/local/bin/stump_server
WorkingDirectory=${STUMP_CONFIG_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q stump
systemctl restart stump
msg_ok "Created Service"

msg_info "Waiting for Stump web UI probe"
if ! stump_wait_for_ui; then
  msg_error "Stump did not pass the web UI probe within 120 seconds on $(stump_config_ip):$(stump_config_port). Check: journalctl -u stump"
  exit 1
fi
msg_ok "Stump web UI probe passed"

case "$(stump_config_ip)" in
127.* | ::1 | localhost)
  msg_info "Note: Stump binds loopback ($(stump_config_ip):$(stump_config_port)). Reach it inside the container, through an SSH tunnel, or through your TLS reverse proxy; for LAN use set STUMP_IP in ${STUMP_ENV_FILE} (0.0.0.0 or a LAN address) and restart the service."
  ;;
*)
  msg_info "Warning: Stump binds $(stump_config_ip):$(stump_config_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ -z "$STUMP_PDFIUM_PATH" && -z "$(stump_env_value PDFIUM_PATH)" ]]; then
  msg_info "Warning: PDFium is not bundled (upstream binary releases ship none; only the Docker image does), so opening/rendering PDFs fails with PdfConfigurationError. To enable PDF support, supply libpdfium for this platform yourself and set PDFIUM_PATH to the library file itself in ${STUMP_ENV_FILE}, then: systemctl restart stump"
elif [[ -n "$(stump_env_value PDFIUM_PATH)" && ! -f "$(stump_env_value PDFIUM_PATH)" ]]; then
  msg_info "Warning: PDFIUM_PATH points at $(stump_env_value PDFIUM_PATH), which is not a file on this host yet; PDFs will fail with PdfConfigurationError until the library is placed there (or the path corrected in ${STUMP_ENV_FILE} and the service restarted)."
fi
msg_info "Note: register the first account immediately after first start -- an unclaimed server prompts for initialization and the first registered account becomes the server owner. Add libraries afterwards from the web UI; manage accounts from the CLI (stump_server account list / reset-password / reset-owner) with STUMP_CONFIG_DIR=${STUMP_CONFIG_DIR}."

motd_ssh
customize
cleanup_lxc
