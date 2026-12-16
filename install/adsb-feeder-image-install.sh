#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dirkhh/adsb-feeder-image

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ADS-B Feeder Image settings. All values can be preset for unattended
# installs.
#   ADSB_FEEDER_IMAGE_VERSION  Tap package version (default: 3.0.16, the
#                              version pinned by homebrew-tap pkg/packages.json
#                              and its formula. The per-package release
#                              manifest is releases-shaped, so tap-pkg "latest"
#                              resolution fails closed; keep this pin in step
#                              with the tap package)
#   ADSB_FEEDER_IMAGE_HOST     Service bind address written to the mode-0600
#                              env file (default: var_adsb_feeder_image_host
#                              from the ct script, else 127.0.0.1, the tap
#                              formula service bind. Set 0.0.0.0 or a LAN
#                              address only behind a TLS reverse proxy: the
#                              Flask setup UI speaks plain HTTP)
#   ADSB_FEEDER_IMAGE_PORT     Service bind port (default: var_adsb_feeder_image_port
#                              from the ct script, else 18103, the tap registry
#                              port; upstream app mode hardcodes 1099)
#   TAP_ARCH                   Tap package arch (default: linux-x86_64, the
#                              only arch the standalone pipeline publishes
#                              for this package)
#   TAP_RELEASE_BASE           Tap release base override (default: the
#                              per-package adsb-feeder-image-latest rolling
#                              release)
# The standalone package is a text keg mirroring upstream's Debian
# app-install tree (the Flask setup/management UI plus orchestration scripts
# and compose templates) and needs CPython 3.12 on PATH as python3.12
# (provisioned below via setup_uv; the packaged cryptography/cffi/Flask
# wheels are cp312 builds and the launcher refuses other minors). Docker
# Engine and the Compose plugin are provisioned with setup_docker because
# the setup UI drives upstream's ghcr.io feeder containers; those containers
# are not bundled, and actual reception also needs USB/network SDR hardware
# passed through to the container (LXC USB passthrough is not standard in
# Proxmox VE; the upstream-documented path is a VM). The runtime base is
# pinned to upstream's /opt/adsb path because many helper scripts and compose
# templates hardcode it. The installer seeds /opt/adsb/config/.env from the
# packaged share/adsb-feeder-image/env.sample only when absent; an existing
# env/config is preserved, never regenerated over.
ADSB_FEEDER_IMAGE_VERSION="${ADSB_FEEDER_IMAGE_VERSION:-${var_adsb_feeder_image_version:-3.0.16}}"
ADSB_FEEDER_IMAGE_HOST="${ADSB_FEEDER_IMAGE_HOST:-${var_adsb_feeder_image_host:-127.0.0.1}}"
ADSB_FEEDER_IMAGE_PORT="${ADSB_FEEDER_IMAGE_PORT:-${var_adsb_feeder_image_port:-18103}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (mode 0600).
ADSB_FEEDER_IMAGE_ENV_FILE="/opt/adsb-feeder-image/adsb-feeder-image.env"
ADSB_FEEDER_IMAGE_BASE="/opt/adsb"
ADSB_FEEDER_IMAGE_SAMPLE="/opt/adsb-feeder-image/current/share/adsb-feeder-image/env.sample"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file or the service unit.
adsb_feeder_image_host_valid() {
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

adsb_feeder_image_port_valid() {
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

if ! adsb_feeder_image_port_valid ADSB_FEEDER_IMAGE_PORT "$ADSB_FEEDER_IMAGE_PORT"; then
  exit 1
fi
if ! adsb_feeder_image_host_valid "$ADSB_FEEDER_IMAGE_HOST"; then
  msg_error "Invalid ADSB_FEEDER_IMAGE_HOST value: $ADSB_FEEDER_IMAGE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ADSB_FEEDER_IMAGE_VERSION" == "latest" || ! "$ADSB_FEEDER_IMAGE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ADSB_FEEDER_IMAGE_VERSION" == *".."* ]]; then
  msg_error "Invalid ADSB_FEEDER_IMAGE_VERSION value: $ADSB_FEEDER_IMAGE_VERSION (expected an exact version such as 3.0.16)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values.
# Callers pass only the fixed ADSB_FEEDER_IMAGE_* key names below.
adsb_feeder_image_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ADSB_FEEDER_IMAGE_ENV_FILE" 2>/dev/null | tail -n 1
}

adsb_feeder_image_env_host() {
  local host=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    host="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$ADSB_FEEDER_IMAGE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

adsb_feeder_image_env_port() {
  local port=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    port="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ADSB_FEEDER_IMAGE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ADSB_FEEDER_IMAGE_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
adsb_feeder_image_probe_host() {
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

# One bounded probe of the upstream liveness route. In upstream v3.0.16
# (adsb-setup/app.py route "running") GET /running answers HTTP 200 with
# plain body OK once the Flask setup UI is serving; with web auth enabled
# it redirects to /login (302), so a 302 also proves the UI is up.
adsb_feeder_image_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  if [[ "$code" == "302" ]]; then
    return 0
  fi
  [[ "$code" == "200" && "$body" == "OK" ]]
}

adsb_feeder_image_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(adsb_feeder_image_probe_host "$(adsb_feeder_image_env_host)")"
  port="$(adsb_feeder_image_env_port)"
  probe_url="http://${probe_host}:${port}/running"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if adsb_feeder_image_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3 \
  usbutils \
  zstd
msg_ok "Installed Dependencies"

# Docker Engine + Compose plugin are required by upstream's setup UI to pull
# and orchestrate the ghcr.io feeder containers (the containers themselves
# are NOT bundled; only the setup app/stack is in the tap package).
msg_info "Installing Docker"
setup_docker
msg_ok "Installed Docker"

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
adsb_feeder_image_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$adsb_feeder_image_python_bin" || ! -x "$adsb_feeder_image_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${adsb_feeder_image_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH; put
# the uv-managed interpreter there for the launcher and the service.
ln -sf "$adsb_feeder_image_python_bin" /usr/local/bin/python3.12
unset adsb_feeder_image_python_bin
adsb_feeder_image_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$adsb_feeder_image_python_minor" != "3.12" ]]; then
  msg_error "ADS-B Feeder Image requires CPython 3.12.x (found: ${adsb_feeder_image_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset adsb_feeder_image_python_minor
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (adsb-feeder-image-latest / adsb-feeder-image-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag unless the
# operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until
# the adsb-feeder-image standalone artifact is published this fails closed
# and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/adsb-feeder-image-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing ADS-B Feeder Image from the homebrew-tap standalone release"
if ! tap_pkg_install adsb-feeder-image "$ADSB_FEEDER_IMAGE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of adsb-feeder-image failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=adsb-feeder-image); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/adsb-feeder-image/current/bin/adsb-feeder-image ]]; then
  msg_error "Tap package activated but /opt/adsb-feeder-image/current/bin/adsb-feeder-image is missing or not executable."
  exit 1
fi
ln -sf /opt/adsb-feeder-image/current/bin/adsb-feeder-image /usr/local/bin/adsb-feeder-image

# Verify the standalone launcher was relocated for this host: it must
# resolve python3.12 from PATH (no baked Linuxbrew prefix) and its bundled
# Flask/requests/cryptography imports must succeed before we write a unit.
adsb_feeder_image_launcher_python="$(sed -n 's/^ADSB_FEEDER_IMAGE_PYTHON="\(.*\)"$/\1/p' "$(readlink -f /opt/adsb-feeder-image/current/bin/adsb-feeder-image)" | head -n 1)"
case "$adsb_feeder_image_launcher_python" in
node | "")
  msg_error "ADS-B Feeder Image launcher is missing ADSB_FEEDER_IMAGE_PYTHON; refusing to enable a dead service."
  exit 1
  ;;
python3.12)
  if ! command -v python3.12 >/dev/null 2>&1; then
    msg_error "ADS-B Feeder Image launcher Python runtime 'python3.12' is not on PATH."
    exit 1
  fi
  ;;
/*)
  if [[ ! -x "$adsb_feeder_image_launcher_python" ]]; then
    msg_error "ADS-B Feeder Image launcher points at nonexistent Python runtime ${adsb_feeder_image_launcher_python}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
*)
  if ! command -v "$adsb_feeder_image_launcher_python" >/dev/null 2>&1; then
    msg_error "ADS-B Feeder Image launcher Python runtime '${adsb_feeder_image_launcher_python}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset adsb_feeder_image_launcher_python
if ! /usr/local/bin/adsb-feeder-image --check >/dev/null 2>&1; then
  msg_error "ADS-B Feeder Image launcher --check failed (bundled Python imports); the package did not stage its wheels for CPython 3.12. Refusing to enable a dead service."
  exit 1
fi
msg_ok "Installed ADS-B Feeder Image from the tap ($(/usr/local/bin/adsb-feeder-image --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding ADS-B Feeder Image service environment"
if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
  msg_info "Existing ${ADSB_FEEDER_IMAGE_ENV_FILE} preserved; bind settings not regenerated"
else
  install -d -m 0700 /opt/adsb-feeder-image
  (
    umask 077
    cat >"$ADSB_FEEDER_IMAGE_ENV_FILE" <<EOF
# ADS-B Feeder Image service environment (systemd EnvironmentFile, mode 0600).
# Apply edits with: systemctl restart adsb-feeder-image
# The launcher passes ADSBIM_HOST/ADSBIM_PORT to the patched Flask setup app.
ADSB_FEEDER_IMAGE_HOST=${ADSB_FEEDER_IMAGE_HOST}
ADSB_FEEDER_IMAGE_PORT=${ADSB_FEEDER_IMAGE_PORT}
ADSB_FEEDER_IMAGE_BASE=${ADSB_FEEDER_IMAGE_BASE}
ADSB_BASE_DIR=${ADSB_FEEDER_IMAGE_BASE}
EOF
  )
  chmod 600 "$ADSB_FEEDER_IMAGE_ENV_FILE"
  msg_ok "Wrote ${ADSB_FEEDER_IMAGE_ENV_FILE} (mode 0600)"
fi
chmod 600 "$ADSB_FEEDER_IMAGE_ENV_FILE"

msg_info "Seeding ADS-B Feeder Image runtime base at ${ADSB_FEEDER_IMAGE_BASE}"
install -d -m 0755 "$ADSB_FEEDER_IMAGE_BASE"
if [[ ! -d "$ADSB_FEEDER_IMAGE_BASE/config" ]]; then
  install -d -m 0700 "$ADSB_FEEDER_IMAGE_BASE/config"
fi
if [[ ! -s "$ADSB_FEEDER_IMAGE_SAMPLE" ]]; then
  msg_error "Packaged env sample not found at ${ADSB_FEEDER_IMAGE_SAMPLE}; the tap package did not stage share/adsb-feeder-image/env.sample."
  exit 1
fi
if [[ -s "$ADSB_FEEDER_IMAGE_BASE/config/.env" ]]; then
  msg_info "Existing ${ADSB_FEEDER_IMAGE_BASE}/config/.env preserved; not overwritten"
else
  adsb_feeder_image_env_tmp="$(mktemp)"
  sed \
    -e "s/^AF_WEBPORT=.*/AF_WEBPORT=${ADSB_FEEDER_IMAGE_PORT}/" \
    -e "s/^_ADSBIM_BASE_VERSION=.*/_ADSBIM_BASE_VERSION=${ADSB_FEEDER_IMAGE_VERSION}/" \
    -e "s/^_ADSBIM_CONTAINER_VERSION=.*/_ADSBIM_CONTAINER_VERSION=${ADSB_FEEDER_IMAGE_VERSION}/" \
    "$ADSB_FEEDER_IMAGE_SAMPLE" >"$adsb_feeder_image_env_tmp"
  install -m 0600 "$adsb_feeder_image_env_tmp" "$ADSB_FEEDER_IMAGE_BASE/config/.env"
  rm -f "$adsb_feeder_image_env_tmp"
  unset adsb_feeder_image_env_tmp
  msg_ok "Seeded ${ADSB_FEEDER_IMAGE_BASE}/config/.env from the tap sample (mode 0600)"
fi
chmod 600 "$ADSB_FEEDER_IMAGE_BASE/config/.env"

# Upstream's app-install.sh writes these markers on a Debian host; the
# setup app uses app.adsb.feeder.image to select app mode (no image
# networking/hotspot/update-image UI) and reads the version for display.
printf '%s\n' "$ADSB_FEEDER_IMAGE_VERSION" >"$ADSB_FEEDER_IMAGE_BASE/adsb.im.version"
if [[ ! -f "$ADSB_FEEDER_IMAGE_BASE/adsb.im.previous-version" ]]; then
  printf 'app-install\n' >"$ADSB_FEEDER_IMAGE_BASE/adsb.im.previous-version"
fi
if [[ ! -f "$ADSB_FEEDER_IMAGE_BASE/feeder-image.name" ]]; then
  printf 'ADS-B Feeder app running on Debian GNU/Linux\n' >"$ADSB_FEEDER_IMAGE_BASE/feeder-image.name"
fi
touch "$ADSB_FEEDER_IMAGE_BASE/app.adsb.feeder.image"
msg_ok "Prepared runtime base markers (config/.env and app.adsb.feeder.image preserved across updates)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/adsb-feeder-image.service
[Unit]
Description=ADS-B Feeder Image setup web UI
Wants=network-online.target docker.service
After=network-online.target docker.service

[Service]
Type=simple
EnvironmentFile=${ADSB_FEEDER_IMAGE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/adsb-feeder-image
WorkingDirectory=/opt/adsb-feeder-image
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q adsb-feeder-image
systemctl restart adsb-feeder-image
msg_ok "Created Service"

msg_info "Waiting for ADS-B Feeder Image health probe"
if ! adsb_feeder_image_wait_for_health; then
  msg_error "ADS-B Feeder Image did not pass the /running probe within 180 seconds on $(adsb_feeder_image_env_host):$(adsb_feeder_image_env_port). Check: journalctl -u adsb-feeder-image"
  exit 1
fi
msg_ok "ADS-B Feeder Image health probe passed"

case "$(adsb_feeder_image_env_host)" in
127.* | localhost)
  msg_info "Note: ADS-B Feeder Image binds loopback ($(adsb_feeder_image_env_host):$(adsb_feeder_image_env_port)) in plain HTTP. For LAN or public use set ADSB_FEEDER_IMAGE_HOST/ADSB_FEEDER_IMAGE_PORT in ${ADSB_FEEDER_IMAGE_ENV_FILE}, put a TLS reverse proxy in front (the Flask setup UI has no TLS listener configured), and restart: systemctl restart adsb-feeder-image."
  ;;
*)
  msg_info "Warning: ADS-B Feeder Image binds $(adsb_feeder_image_env_host):$(adsb_feeder_image_env_port) in plain HTTP (the Flask setup UI has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the Flask setup UI configures upstream Docker Compose feeder containers (ghcr.io images, not bundled); Docker is installed in this container, but actual ADS-B reception also needs USB/network SDR hardware passed through to the container (LXC USB passthrough is not standard in Proxmox VE). Configuration lives in ${ADSB_FEEDER_IMAGE_BASE}/config/.env and config.json (preserved across updates); the setup app generates its own web-auth secret/password on first use. No default login credentials are installed."

motd_ssh
customize
cleanup_lxc
