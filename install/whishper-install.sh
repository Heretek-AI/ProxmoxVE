#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pluja/anysub

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Whishper (upstream pluja/anysub 4.4.0, formerly Whishper 3) settings.
# All values can be preset for unattended installs.
#   WHISHPER_VERSION  Tap package version (default: 4.4.0, the version
#                     pinned by the homebrew-tap formula and
#                     pkg/packages.json). Only an exact version is
#                     accepted: the per-package whishper-latest release
#                     ships a releases-shaped manifest, so tap-pkg
#                     "latest" resolution fails closed.
#   WHISHPER_HOST     Listen address written to the env file as
#                     WHISHPER_HOST (default: var_whishper_host from the
#                     ct script, else 127.0.0.1, the tap formula
#                     service bind). The packaged SvelteKit server has
#                     no TLS listener; set 0.0.0.0 or a LAN address only
#                     behind a TLS reverse proxy.
#   WHISHPER_PORT     Listen port (default: var_whishper_port from the
#                     ct script, else 18016, the tap registry port;
#                     upstream's Docker default is 5173).
#   TAP_ARCH          Tap package arch (default: linux-x86_64, the only
#                     arch the standalone pipeline publishes here).
#   TAP_RELEASE_BASE  Tap release base override (default: the
#                     per-package whishper-latest rolling release,
#                     which carries the pinned 4.4.0 artifact).
#
# The standalone package is a text keg with the prebuilt SvelteKit
# adapter-node web payload (build/, migrations/, scripts/ and the
# better-sqlite3 linux-x64 addon) plus the upstream Python worker
# source. It resolves node, python3.12, uv and ffmpeg from PATH.
# The Python/WhisperX runtime is NOT in the keg: the first
# runtime-creating invocation runs uv sync --locked --no-dev --extra
# speech --extra cpu and writes a Python 3.12 venv with PyTorch CPU
# wheels under the runtime root (about 2 GiB; outbound HTTPS network
# is required once, and the setup check needs at least 8 GiB free).
# This installer pins WHISHPER_VAR to /opt/whishper/var/whishper (the
# standalone launcher would otherwise place var inside the versioned
# tap keg and an update would orphan it), owns that tree by the
# non-root whishper system user, and runs whishper-setup once as that
# user before enabling the service so the bounded /api/health probe
# measures the server rather than a multi-minute download. Transcription
# models (tiny..large-v3-turbo) are not bundled and download on first
# transcription via Administration > Transcription. CPU transcription
# only: upstream ships CUDA as a separate container image and this tap
# build rejects ANYSUB_DEVICE=cuda. ffmpeg is the media decoder.
WHISHPER_VERSION="${WHISHPER_VERSION:-4.4.0}"
WHISHPER_HOST="${WHISHPER_HOST:-${var_whishper_host:-127.0.0.1}}"
WHISHPER_PORT="${WHISHPER_PORT:-${var_whishper_port:-18016}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
WHISHPER_USER="whishper"
# Stable runtime tree outside the versioned tap keg: runtime venv,
# uv cache, SQLite database (database/anysub.db), data/ and models/
# live here and survive current symlink swaps and rollbacks.
WHISHPER_VAR_DIR="/opt/whishper/var/whishper"
# Stable per-service runtime environment outside the versioned keg
# (mode 0600); systemd loads it before dropping to the whishper user.
WHISHPER_ENV_FILE="/opt/whishper/whishper.env"
WHISHPER_UV_PYTHON_DIR="/opt/uv-python"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. IPv6 literals are refused because the launcher
# builds BETTER_AUTH_URL as http://${HOST}:${PORT}, which would need
# bracketed IPv6; anything else (other names, paths, whitespace) never
# reaches the env file.
whishper_host_valid() {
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

whishper_port_valid() {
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

if ! whishper_port_valid WHISHPER_PORT "$WHISHPER_PORT"; then
  exit 1
fi
if ! whishper_host_valid "$WHISHPER_HOST"; then
  msg_error "Invalid WHISHPER_HOST value: $WHISHPER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$WHISHPER_VERSION" == "latest" || ! "$WHISHPER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$WHISHPER_VERSION" == *".."* ]]; then
  msg_error "Invalid WHISHPER_VERSION value: $WHISHPER_VERSION (expected an exact version such as 4.4.0; the per-package manifest is releases-shaped, so latest resolution fails closed)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values
# to the terminal. Callers pass only the fixed key names below.
whishper_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WHISHPER_ENV_FILE" 2>/dev/null | tail -n 1
}

# WHISHPER_HOST/PORT from the env file (operator-editable after
# install), falling back to the tap formula loopback bind
# 127.0.0.1:18016 when unset or malformed.
whishper_env_host() {
  local host=""
  if [[ -s "$WHISHPER_ENV_FILE" ]]; then
    host="$(whishper_env_value WHISHPER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

whishper_env_port() {
  local port=""
  if [[ -s "$WHISHPER_ENV_FILE" ]]; then
    port="$(whishper_env_value WHISHPER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18016" ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18016"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
whishper_probe_host() {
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

# One bounded probe of the upstream health route. In upstream 4.4.0
# (apps/web/src/routes/api/health/+server.ts) GET /api/health runs
# select 1 against the SQLite database and answers HTTP 200 with
# JSON {"status":"ok"}, or HTTP 503 {"status":"unavailable"} when the
# database query fails. The probe checks both the 200 status and the
# status/ok tokens in the body.
whishper_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

whishper_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(whishper_probe_host "$(whishper_env_host)")"
  port="$(whishper_env_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if whishper_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Relink every packaged launcher outside the versioned keg.
whishper_link_bins() {
  local name
  for name in whishper whishper-serve whishper-worker whishper-setup; do
    ln -sf "/opt/whishper/current/bin/${name}" "/usr/local/bin/${name}"
  done
}

# Run the packaged first-run runtime setup as the unprivileged service
# user (never as root: the formula's root refusal is relaxed only for
# standalone kegs, and the runtime tree belongs to the whishper user).
# WHISHPER_VAR is pinned to the stable tree outside the versioned keg;
# WHISHPER_HOST/PORT mirror the editable env file.
whishper_run_setup() {
  local host port
  host="$(whishper_env_host)"
  port="$(whishper_env_port)"
  runuser -u "$WHISHPER_USER" -- env \
    HOME=/opt/whishper/var/whishper \
    PATH="/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin" \
    WHISHPER_VAR=/opt/whishper/var/whishper \
    WHISHPER_HOST="$host" \
    WHISHPER_PORT="$port" \
    ANYSUB_DEVICE=cpu \
    /opt/whishper/current/bin/whishper-setup
}

# Seed the editable env file once (mode 0600) and never overwrite
# operator edits on reinstall. No secrets live here (the owner account
# is created in the web UI with the one-time setup code from the
# journal), but the file controls the bind and data path so it stays
# root-only.
whishper_seed_env() {
  if [[ -s "$WHISHPER_ENV_FILE" ]]; then
    msg_info "Existing ${WHISHPER_ENV_FILE} preserved; runtime settings not overwritten"
  else
    (
      umask 077
      {
        printf '# Whishper runtime/service environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Apply edits with: systemctl restart whishper\n'
        printf '# WHISHPER_VAR pins the runtime/data tree outside the versioned tap keg.\n'
        printf '# Transcription is CPU-only in this tap build; ANYSUB_DEVICE=cuda is rejected.\n'
        printf 'WHISHPER_VAR=%s\n' "$WHISHPER_VAR_DIR"
        printf 'WHISHPER_HOST=%s\n' "$WHISHPER_HOST"
        printf 'WHISHPER_PORT=%s\n' "$WHISHPER_PORT"
        printf 'ANYSUB_DEVICE=cpu\n'
      } >"$WHISHPER_ENV_FILE"
    )
    msg_ok "Seeded ${WHISHPER_ENV_FILE} (mode 0600)"
  fi
  chmod 600 "$WHISHPER_ENV_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  ffmpeg \
  jq \
  libgomp1 \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Creating ${WHISHPER_USER} service user and runtime directory"
if ! id -u "$WHISHPER_USER" >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "$WHISHPER_VAR_DIR" --no-create-home --shell /usr/sbin/nologin "$WHISHPER_USER"
fi
install -d -m 0750 "$WHISHPER_VAR_DIR"
# The runtime venv, uv cache, SQLite database and downloaded
# transcription models are written by the non-root service user.
chown -R "${WHISHPER_USER}:${WHISHPER_USER}" "$WHISHPER_VAR_DIR"
msg_ok "Created ${WHISHPER_USER} service user and ${WHISHPER_VAR_DIR}"

msg_info "Installing CPython 3.12 via uv"
# Keep the uv-managed interpreter out of /root so the non-root whishper
# service user can traverse it (the runtime venv links to it).
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-${WHISHPER_UV_PYTHON_DIR}}"
PYTHON_VERSION="3.12" setup_uv
whishper_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$whishper_python_bin" || ! -x "$whishper_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${whishper_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$whishper_python_bin" /usr/local/bin/python3.12
unset whishper_python_bin
whishper_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$whishper_python_minor" != "3.12" ]]; then
  msg_error "Whishper requires CPython 3.12.x (found: ${whishper_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset whishper_python_minor
if ! runuser -u "$WHISHPER_USER" -- env PATH="/usr/local/bin:/usr/bin:/bin" python3.12 --version >/dev/null 2>&1; then
  msg_error "CPython 3.12 at $(command -v python3.12) is not runnable by the ${WHISHPER_USER} service user; install uv's Python under a world-traversable directory such as ${WHISHPER_UV_PYTHON_DIR} and reinstall."
  exit 1
fi
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null))"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
whishper_node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$whishper_node_major" != "24" ]]; then
  msg_error "Whishper requires Node 24.x (the packaged SvelteKit/better-sqlite3 build; found: ${whishper_node_major:-none}); refusing to enable a service the package cannot run on."
  exit 1
fi
unset whishper_node_major
if ! command -v ffmpeg >/dev/null 2>&1; then
  msg_error "ffmpeg not found on PATH after apt install; the standalone worker needs it for media decoding."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v)) and ffmpeg"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (whishper-latest / whishper-<version>, never the
# repository-wide latest), so point tap-pkg at the rolling tag unless
# the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset
# value. The pin below bypasses tap-pkg latest resolution, which cannot
# read the releases-shaped per-package manifest.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/whishper-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Whishper from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"4.4.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json; a newer tap build is picked up when
# this script's pin is bumped.
if ! tap_pkg_install whishper "$WHISHPER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of whishper failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=whishper); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/whishper/current/bin/whishper ]]; then
  msg_error "Tap package activated but /opt/whishper/current/bin/whishper is missing or not executable."
  exit 1
fi
whishper_link_bins
msg_ok "Installed Whishper from the tap ($(whishper --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Whishper service environment"
whishper_seed_env

msg_info "Provisioning first-run Python/PyTorch runtime as ${WHISHPER_USER} (about 2 GiB download; outbound network required once, this can take several minutes)"
if ! whishper_run_setup; then
  msg_error "Whishper first-run runtime setup failed; see ${WHISHPER_VAR_DIR}/cpu/setup.log. The service was not enabled. Check outbound HTTPS access to PyPI/PyTorch/uv indexes and free space (at least 8 GiB under ${WHISHPER_VAR_DIR}), then re-run the installer (the setup is resumable and ${WHISHPER_ENV_FILE} is preserved)."
  exit 1
fi
msg_ok "Whishper Python 3.12/WhisperX CPU runtime ready under ${WHISHPER_VAR_DIR}/cpu"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/whishper.service
[Unit]
Description=Whishper (Anysub) transcription web UI and local worker
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${WHISHPER_USER}
Group=${WHISHPER_USER}
EnvironmentFile=${WHISHPER_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=HOME=${WHISHPER_VAR_DIR}
ExecStart=/usr/local/bin/whishper
WorkingDirectory=${WHISHPER_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q whishper
systemctl restart whishper
msg_ok "Created Service"

msg_info "Waiting for Whishper health probe"
if ! whishper_wait_for_health; then
  msg_error "Whishper did not pass the /api/health probe within 180 seconds on $(whishper_env_host):$(whishper_env_port). Check: journalctl -u whishper"
  exit 1
fi
msg_ok "Whishper health probe passed"

case "$(whishper_env_host)" in
127.* | localhost)
  msg_info "Note: Whishper binds loopback ($(whishper_env_host):$(whishper_env_port)) in plain HTTP. For LAN or public use set WHISHPER_HOST/WHISHPER_PORT in ${WHISHPER_ENV_FILE}, put a TLS reverse proxy in front (the packaged SvelteKit server has no TLS listener configured), and restart: systemctl restart whishper."
  ;;
*)
  msg_info "Warning: Whishper binds $(whishper_env_host):$(whishper_env_port) in plain HTTP (the packaged SvelteKit server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no default credentials are seeded. Open the web UI, read the one-time setup code from the service log (journalctl -u whishper), and create the owner account on /setup."
msg_info "Note: the first-run Python 3.12/WhisperX CPU runtime (PyTorch CPU wheels, about 2 GiB) was created under ${WHISHPER_VAR_DIR}/cpu by the non-root ${WHISHPER_USER} user during install (outbound HTTPS required once). Transcription models (tiny..large-v3-turbo) are not bundled and download on first transcription via Administration > Transcription; plan disk and network for the model you choose."
msg_info "Note: CPU transcription only. Upstream ships CUDA as a separate container image (ghcr.io/pluja/anysub-worker:4.4.0-cuda); this tap build rejects ANYSUB_DEVICE=cuda. Runtime data and the SQLite database live under ${WHISHPER_VAR_DIR}/app (data/, database/anysub.db, models/), owned by ${WHISHPER_USER}, outside the versioned tap keg so updates preserve them. Back that tree up with ${WHISHPER_ENV_FILE} (mode 0600)."
msg_info "Note: Whishper (upstream pluja/anysub) is licensed AGPL-3.0-only; review the upstream licence before modifying or network-exposing it."

motd_ssh
customize
cleanup_lxc
