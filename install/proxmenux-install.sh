#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MacRimi/ProxMenux

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ProxMenux settings. All values can be preset for unattended installs.
#   PROXMENUX_VERSION    Tap package version (default: 1.2.9, the version
#                        pinned by homebrew-tap pkg/packages.json and its
#                        formula; "latest" is rejected because the
#                        per-package release manifest is releases-shaped)
#   PROXMENUX_HOST       Listen address written to the env file as
#                        PROXMENUX_MONITOR_HOST (default: var_proxmenux_host
#                        from the ct script, else 127.0.0.1, the tap
#                        formula service bind. Set 0.0.0.0 or a LAN address
#                        only behind a TLS reverse proxy: the monitor
#                        speaks plain HTTP.)
#   PROXMENUX_PORT       Listen port written as PROXMENUX_MONITOR_PORT
#                        (default: var_proxmenux_port from the ct script,
#                        else 18111, the tap registry port; upstream's
#                        AppImage hardcodes all-interfaces 8008)
#   TAP_ARCH             Tap package arch (default: linux-x86_64, the only
#                        arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE     Tap release base override (default: the
#                        per-package proxmenux-latest rolling release)
# ProxMenux is upstream MacRimi/ProxMenux: a Proxmox VE host-management
# toolkit plus the Monitor web dashboard. The tap package ships the
# upstream scripts/menu and a from-source build of the Monitor (Next.js
# static export + Flask backend with pinned CPython 3.13 wheels). This
# installer provisions CPython 3.13 via uv and the host tools the Monitor
# shells out to (borgbackup, ipmitool, lm-sensors, nut-client). Honest
# scope: host-management features need a real Proxmox VE host with root
# (/etc/pve, pvesh, qm/pct, systemd, kernel); inside this LXC only the
# Monitor dashboard and local menu parts work.
PROXMENUX_VERSION="${PROXMENUX_VERSION:-1.2.9}"
PROXMENUX_HOST="${PROXMENUX_HOST:-${var_proxmenux_host:-127.0.0.1}}"
PROXMENUX_PORT="${PROXMENUX_PORT:-${var_proxmenux_port:-18111}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
PROXMENUX_DIR="/opt/proxmenux"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services env file). It holds
# the first-visit setup code, so it is mode 0600.
PROXMENUX_ENV_FILE="${PROXMENUX_DIR}/proxmenux.env"
PROXMENUX_STATE_DIR="${PROXMENUX_DIR}/var/proxmenux"
PROXMENUX_CREDS_FILE="/root/proxmenux-credentials.txt"
PROXMENUX_DEFAULT_HOST="127.0.0.1"
PROXMENUX_DEFAULT_PORT="18111"
PROXMENUX_HEALTH_MARKER="<title>ProxMenux Monitor</title>"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace)
# never reaches the env file.
proxmenux_host_valid() {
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

proxmenux_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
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

if ! proxmenux_port_valid PROXMENUX_PORT "$PROXMENUX_PORT"; then
  exit 1
fi
if ! proxmenux_host_valid "$PROXMENUX_HOST"; then
  msg_error "Invalid PROXMENUX_HOST value: $PROXMENUX_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$PROXMENUX_VERSION" == "latest" || ! "$PROXMENUX_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ || "$PROXMENUX_VERSION" == *".."* ]]; then
  msg_error "Invalid PROXMENUX_VERSION value: $PROXMENUX_VERSION (expected an exact version such as 1.2.9)"
  exit 1
fi
if [[ ! "$TAP_ARCH" =~ ^[A-Za-z0-9._-]+$ ]]; then
  msg_error "Invalid TAP_ARCH value: $TAP_ARCH"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed key names below.
proxmenux_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PROXMENUX_ENV_FILE" 2>/dev/null | tail -n 1
}

# PROXMENUX_MONITOR_HOST/PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
proxmenux_env_host() {
  local host=""
  if [[ -s "$PROXMENUX_ENV_FILE" ]]; then
    host="$(proxmenux_env_value PROXMENUX_MONITOR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$PROXMENUX_HOST"
    ;;
  *)
    # A validated host token passes through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

proxmenux_env_port() {
  local port=""
  if [[ -s "$PROXMENUX_ENV_FILE" ]]; then
    port="$(proxmenux_env_value PROXMENUX_MONITOR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$PROXMENUX_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PROXMENUX_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
proxmenux_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$PROXMENUX_DEFAULT_HOST"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the public dashboard root. Flask serves the
# built Next.js index.html at GET / with HTTP 200 and the ProxMenux
# Monitor title; /api/health requires auth/setup selection (403/401),
# so the public root is the reliable liveness check.
proxmenux_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"$PROXMENUX_HEALTH_MARKER"* ]]
}

proxmenux_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(proxmenux_probe_host "$(proxmenux_env_host)")"
  port="$(proxmenux_env_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if proxmenux_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Write the mode-0600 service env file with the generated first-visit
# setup code. Called only when no env file exists yet so existing
# operator settings and secrets are never regenerated over.
proxmenux_write_env_file() {
  local setup_code="$1"
  (
    umask 077
    {
      printf '# ProxMenux Monitor service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart proxmenux\n'
      printf '# PROXMENUX_MONITOR_SETUP_CODE is the one-time first-visit code;\n'
      printf '# it is written to the monitor-setup-code file on first start and\n'
      printf '# never printed by the installer or launcher.\n'
      printf 'PROXMENUX_HOME=%s\n' "$PROXMENUX_STATE_DIR"
      printf 'PROXMENUX_MONITOR_HOST=%s\n' "$PROXMENUX_HOST"
      printf 'PROXMENUX_MONITOR_PORT=%s\n' "$PROXMENUX_PORT"
      printf 'PROXMENUX_MONITOR_SETUP_CODE=%s\n' "$setup_code"
    } >"$PROXMENUX_ENV_FILE"
  )
  chmod 600 "$PROXMENUX_ENV_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  borgbackup \
  ca-certificates \
  curl \
  dialog \
  git \
  ipmitool \
  jq \
  lm-sensors \
  nut-client \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.13 via uv"
PYTHON_VERSION="3.13" setup_uv
proxmenux_python_bin="$(uv python find 3.13 2>/dev/null || true)"
if [[ -z "$proxmenux_python_bin" || ! -x "$proxmenux_python_bin" ]]; then
  msg_error "CPython 3.13 not found after setup_uv (uv python find 3.13 returned: ${proxmenux_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.13 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$proxmenux_python_bin" /usr/local/bin/python3.13
unset proxmenux_python_bin
proxmenux_python_minor="$(python3.13 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$proxmenux_python_minor" != "3.13" ]]; then
  msg_error "ProxMenux Monitor requires CPython 3.13.x (found: ${proxmenux_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset proxmenux_python_minor
for proxmenux_tool in borg ipmitool sensors upsc; do
  if ! command -v "$proxmenux_tool" >/dev/null 2>&1; then
    msg_error "${proxmenux_tool} not found on PATH after apt install; the standalone package resolves host tools from PATH."
    exit 1
  fi
done
unset proxmenux_tool
msg_ok "Installed CPython 3.13 ($(python3.13 --version 2>/dev/null)) and host tools"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (proxmenux-latest / proxmenux-<version>, never the
# repository-wide latest), so point tap-pkg at the rolling tag unless
# the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset
# value. Until the proxmenux standalone artifact is published this fails
# closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/proxmenux-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing ProxMenux from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"1.2.9":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install proxmenux "$PROXMENUX_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of proxmenux failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=proxmenux); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/proxmenux/current/bin/proxmenux ]]; then
  msg_error "Tap package activated but /opt/proxmenux/current/bin/proxmenux is missing or not executable."
  exit 1
fi
ln -sf /opt/proxmenux/current/bin/proxmenux /usr/local/bin/proxmenux
msg_ok "Installed ProxMenux from the tap ($(proxmenux --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating ProxMenux state directory"
mkdir -p "$PROXMENUX_DIR" "$PROXMENUX_STATE_DIR"
chmod 700 "$PROXMENUX_STATE_DIR"
msg_ok "Created state directory ${PROXMENUX_STATE_DIR} (mode 0700)"

msg_info "Seeding ProxMenux service environment"
proxmenux_setup_code=""
if [[ -s "$PROXMENUX_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the first-visit
  # setup code is one-time and operator edits (bind/port, state home)
  # must survive reinstalls. The launcher/updater consume the existing
  # file as-is.
  msg_info "Existing ${PROXMENUX_ENV_FILE} preserved; secrets not regenerated"
else
  proxmenux_code_raw="$(openssl rand -hex 6 | tr '[:lower:]' '[:upper:]')"
  if [[ ${#proxmenux_code_raw} -ne 12 ]]; then
    msg_error "Could not generate the ProxMenux Monitor setup code."
    exit 1
  fi
  proxmenux_setup_code="${proxmenux_code_raw:0:4}-${proxmenux_code_raw:4:4}-${proxmenux_code_raw:8:4}"
  unset proxmenux_code_raw
  proxmenux_write_env_file "$proxmenux_setup_code"
  msg_ok "Generated ProxMenux service environment with first-visit setup code into ${PROXMENUX_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PROXMENUX_ENV_FILE"

# Operator copy of the generated setup code for root access inside the
# container; the value is read from the variable/env file and written
# without ever being printed to the terminal or journal.
if [[ ! -s "$PROXMENUX_CREDS_FILE" ]]; then
  proxmenux_creds_code="$proxmenux_setup_code"
  if [[ -z "$proxmenux_creds_code" ]]; then
    proxmenux_creds_code="$(proxmenux_env_value PROXMENUX_MONITOR_SETUP_CODE)"
  fi
  if [[ -n "$proxmenux_creds_code" ]]; then
    (
      umask 077
      {
        printf '# ProxMenux operator credentials (generated at install time, mode 0600).\n'
        printf '# Keep this file private: anyone who can read it can complete first-visit setup.\n'
        printf '# The same setup code lives in %s (mode 0600).\n' "$PROXMENUX_ENV_FILE"
        printf 'PROXMENUX_MONITOR_SETUP_CODE=%s\n' "$proxmenux_creds_code"
      } >"$PROXMENUX_CREDS_FILE"
    )
    msg_ok "Wrote operator credentials to ${PROXMENUX_CREDS_FILE} (mode 0600, never printed)"
  fi
  unset proxmenux_creds_code
fi
if [[ -f "$PROXMENUX_CREDS_FILE" ]]; then
  chmod 600 "$PROXMENUX_CREDS_FILE"
fi
unset proxmenux_setup_code

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/proxmenux.service
[Unit]
Description=ProxMenux Monitor web dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${PROXMENUX_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/proxmenux monitor
WorkingDirectory=/opt/proxmenux
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q proxmenux
systemctl restart proxmenux
msg_ok "Created Service"

msg_info "Waiting for ProxMenux Monitor dashboard probe"
if ! proxmenux_wait_for_health; then
  msg_error "ProxMenux Monitor did not pass the dashboard probe within 180 seconds on $(proxmenux_env_host):$(proxmenux_env_port). Check: journalctl -u proxmenux"
  exit 1
fi
msg_ok "ProxMenux Monitor dashboard probe passed"

case "$(proxmenux_env_host)" in
127.* | localhost)
  msg_info "Note: ProxMenux Monitor binds loopback ($(proxmenux_env_host):$(proxmenux_env_port)) in plain HTTP. For LAN or public use set PROXMENUX_MONITOR_HOST/PROXMENUX_MONITOR_PORT in ${PROXMENUX_ENV_FILE} (preset var_proxmenux_host / var_proxmenux_port before container creation only if you must bind beyond loopback), put your own TLS reverse proxy on your public hostname in front of it, and restart: systemctl restart proxmenux. Do not expose the plain-HTTP bind raw to the internet."
  ;;
*)
  msg_info "Warning: ProxMenux Monitor binds $(proxmenux_env_host):$(proxmenux_env_port) in plain HTTP (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the first-visit setup code is in ${PROXMENUX_ENV_FILE} (PROXMENUX_MONITOR_SETUP_CODE, mode 0600) and ${PROXMENUX_CREDS_FILE} (mode 0600, root only); it was never printed. State, auth.json and SQLite databases live under ${PROXMENUX_STATE_DIR} (PROXMENUX_HOME in the env file), outside the versioned tap keg, so updates preserve them. The upstream in-menu self-update is disabled (menu runs --offline)."
msg_info "Note: honest scope: ProxMenux is a Proxmox VE host-management toolkit. Inside this LXC only the Monitor dashboard and local menu parts work; host-management features require a real Proxmox VE host with root access to /etc/pve, pvesh, qm/pct, systemd and the host kernel. Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 1.2.9 (proxmenux-latest is a releases-shaped manifest, so 'latest' fails closed), restart, and gate on the bounded dashboard probe, rolling back on failure. License: GPL-3.0."

motd_ssh
customize
cleanup_lxc
