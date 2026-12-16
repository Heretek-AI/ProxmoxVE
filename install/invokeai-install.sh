#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/invoke-ai/InvokeAI

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# InvokeAI settings. All values can be preset for unattended installs.
#   INVOKEAI_VERSION          Tap package version (default: 7.0.0, the
#                             version pinned by homebrew-tap
#                             pkg/packages.json and its formula). Keep the
#                             pin in step with the tap package; see the
#                             releases-shaped manifest note at
#                             tap_pkg_install below.
#   INVOKEAI_HOST             Listen address written to the env file as
#                             INVOKEAI_HOST (default: var_invokeai_host
#                             from the ct script, else 127.0.0.1, the tap
#                             formula service bind. Set 0.0.0.0 or a LAN
#                             address only behind a TLS reverse proxy: the
#                             uvicorn server speaks plain HTTP by default.)
#   INVOKEAI_PORT             Listen port (default: var_invokeai_port from
#                             the ct script, else 18122, the tap registry
#                             port; upstream's default is 9090)
#   INVOKEAI_TORCH_BACKEND    Torch backend installed by the first-run
#                             uv venv (default: var_invokeai_torch_backend
#                             from the ct script, else cpu; supported:
#                             cpu, cu130, xpu, rocm7.2). Non-cpu backends
#                             require operator-supplied host GPU drivers and
#                             device passthrough; this installer never
#                             configures GPU passthrough and upstream's
#                             ROCm 10 target-specific kernel builds are not
#                             automated.
#   TAP_ARCH                  Tap package arch (default: linux-x86_64, the
#                             only arch the standalone pipeline publishes
#                             for this package)
#   TAP_RELEASE_BASE          Tap release base override (default: the
#                             per-package invokeai-latest rolling release)
# The tap package is a text-only script keg around the pinned InvokeAI
# 7.0.0 PyPI wheel (both frontends and all application Python sources are
# inside the wheel). The first runtime-creating invocation creates a
# CPython 3.12 venv under the stable var tree /opt/invokeai/var/invokeai
# with uv and installs the wheel plus its torch closure; the installer
# runs that setup before enabling the service. CPython 3.12 comes from the
# core setup_uv helper and is symlinked into /usr/local/bin as python3.12
# (the standalone launcher resolves python3.12 and uv from PATH). There is
# no external database in this container: InvokeAI uses your SQLite
# database by default under /opt/invokeai/var/invokeai/data/databases (an
# optional external MySQL requires the upstream mysql extra, which is not
# installed), and models are not bundled -- download them into the data
# tree from the UI/CLI. No application credentials are seeded: multiuser
# auth is upstream's default, so the first visitor on the loopback bind
# completes "Set up Invoke" to create the administrator account. The env
# file /opt/invokeai/invokeai.env is mode 0600 and preserved across
# reinstalls/updates; it holds bind/backend/var settings and is where the
# operator may add optional TLS cert paths or non-secret configuration.
INVOKEAI_VERSION="${INVOKEAI_VERSION:-7.0.0}"
INVOKEAI_HOST="${INVOKEAI_HOST:-${var_invokeai_host:-127.0.0.1}}"
INVOKEAI_PORT="${INVOKEAI_PORT:-${var_invokeai_port:-18122}}"
INVOKEAI_TORCH_BACKEND="${INVOKEAI_TORCH_BACKEND:-${var_invokeai_torch_backend:-cpu}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. It keeps the tap
# package's var layout (runtime venv per backend plus data/) under a path
# that survives current swaps; INVOKEAI_VAR in the env file pins it for
# the standalone launcher (otherwise the package default is inside the
# version directory, which a tap update would orphan).
INVOKEAI_VAR_DIR="/opt/invokeai/var/invokeai"
INVOKEAI_ROOT_DIR="${INVOKEAI_VAR_DIR}/data"
INVOKEAI_ENV_FILE="/opt/invokeai/invokeai.env"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
invokeai_host_valid() {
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

invokeai_port_valid() {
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

invokeai_backend_valid() {
  case "$1" in
  cpu | cu130 | xpu | rocm7.2)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

if ! invokeai_port_valid INVOKEAI_PORT "$INVOKEAI_PORT"; then
  exit 1
fi
if ! invokeai_host_valid "$INVOKEAI_HOST"; then
  msg_error "Invalid INVOKEAI_HOST value: $INVOKEAI_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! invokeai_backend_valid "$INVOKEAI_TORCH_BACKEND"; then
  msg_error "Invalid INVOKEAI_TORCH_BACKEND value: $INVOKEAI_TORCH_BACKEND (supported: cpu, cu130, xpu, rocm7.2)"
  exit 1
fi
if [[ "$INVOKEAI_VERSION" == "latest" || ! "$INVOKEAI_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$INVOKEAI_VERSION" == *".."* ]]; then
  msg_error "Invalid INVOKEAI_VERSION value: $INVOKEAI_VERSION (expected an exact version such as 7.0.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
invokeai_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$INVOKEAI_ENV_FILE" 2>/dev/null | tail -n 1
}

# INVOKEAI_HOST/INVOKEAI_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
invokeai_env_host() {
  local host=""
  if [[ -s "$INVOKEAI_ENV_FILE" ]]; then
    host="$(invokeai_env_value INVOKEAI_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$INVOKEAI_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

invokeai_env_port() {
  local port=""
  if [[ -s "$INVOKEAI_ENV_FILE" ]]; then
    port="$(invokeai_env_value INVOKEAI_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$INVOKEAI_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$INVOKEAI_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
invokeai_probe_host() {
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

# One bounded probe of the upstream public app-version route
# (invokeai/app/api/routers/app_info.py, mounted at /api, prefix
# /v1/app: GET /api/v1/app/version returns HTTP 200 JSON
# {"version":"<version>"} without authentication). The probe checks
# both the 200 status and the version token in the body.
invokeai_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* ]]
}

invokeai_wait_for_health() {
  local probe_host host port deadline probe_url
  host="$(invokeai_env_host)"
  port="$(invokeai_env_port)"
  probe_host="$(invokeai_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" || "$probe_host" == "localhost" ]]; then
    probe_url="http://127.0.0.1:${port}/api/v1/app/version"
  else
    # Scheme-less for a specific LAN bind: curl defaults to plain HTTP
    # and avoids an http:// literal with a variable remote host.
    probe_url="${probe_host}:${port}/api/v1/app/version"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if invokeai_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the tap launcher's first-run runtime setup under the service env
# file (INVOKEAI_VAR/INVOKEAI_TORCH_BACKEND). The setup log lives at
# $INVOKEAI_VAR/<backend>/setup.log; never prints any env values.
invokeai_run_setup() {
  if [[ ! -s "$INVOKEAI_ENV_FILE" ]]; then
    msg_error "InvokeAI env file ${INVOKEAI_ENV_FILE} not found; reinstall InvokeAI."
    return 1
  fi
  (
    set -a
    # shellcheck source=/dev/null
    source "$INVOKEAI_ENV_FILE"
    set +a
    /usr/local/bin/invokeai-setup --quiet
  )
}

# Verify the standalone package was relocated for this host: python3.12
# and uv resolve from PATH (or exist as absolute paths), root execution is
# allowed for the LXC setup, and the pinned PyPI package spec is present.
# Fail closed instead of enabling a service that cannot bootstrap its runtime.
invokeai_check_launcher() {
  local version_file launcher_python launcher_uv
  version_file="$(dirname -- "$(readlink -f /opt/invokeai/current/bin/invokeai)")/invokeai-version"
  if [[ ! -f "$version_file" ]]; then
    msg_error "InvokeAI launcher version metadata missing (${version_file}); the standalone package is incomplete."
    return 1
  fi
  if ! grep -q '^INVOKEAI_ALLOW_ROOT=1$' "$version_file"; then
    msg_error "InvokeAI launcher does not set INVOKEAI_ALLOW_ROOT=1; the standalone package is not relocated for root/LXC use."
    return 1
  fi
  if ! grep -q '^INVOKEAI_PACKAGE_SPEC="invokeai==' "$version_file"; then
    msg_error "InvokeAI launcher is missing the pinned invokeai==<version> package spec; refusing to enable a dead service."
    return 1
  fi
  launcher_python="$(sed -n 's/^INVOKEAI_PYTHON="\(.*\)"$/\1/p' "$version_file" | head -n 1)"
  launcher_uv="$(sed -n 's/^INVOKEAI_UV="\(.*\)"$/\1/p' "$version_file" | head -n 1)"
  if [[ -z "$launcher_python" ]]; then
    msg_error "InvokeAI launcher is missing INVOKEAI_PYTHON; refusing to enable a dead service."
    return 1
  fi
  case "$launcher_python" in
  /*)
    if [[ ! -x "$launcher_python" ]]; then
      msg_error "InvokeAI launcher points at nonexistent Python runtime ${launcher_python}; the standalone package is not relocated for this host yet."
      return 1
    fi
    ;;
  *)
    if ! command -v "$launcher_python" >/dev/null 2>&1; then
      msg_error "InvokeAI launcher Python runtime '${launcher_python}' is not on PATH."
      return 1
    fi
    ;;
  esac
  if [[ -z "$launcher_uv" ]]; then
    msg_error "InvokeAI launcher is missing INVOKEAI_UV; refusing to enable a dead service."
    return 1
  fi
  case "$launcher_uv" in
  /*)
    if [[ ! -x "$launcher_uv" ]]; then
      msg_error "InvokeAI launcher points at nonexistent uv runtime ${launcher_uv}."
      return 1
    fi
    ;;
  *)
    if ! command -v "$launcher_uv" >/dev/null 2>&1; then
      msg_error "InvokeAI launcher uv runtime '${launcher_uv}' is not on PATH."
      return 1
    fi
    ;;
  esac
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libgl1 \
  libglib2.0-0 \
  libglx-mesa0 \
  libgomp1 \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
invokeai_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$invokeai_python_bin" || ! -x "$invokeai_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${invokeai_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$invokeai_python_bin" /usr/local/bin/python3.12
unset invokeai_python_bin
invokeai_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$invokeai_python_minor" != "3.12" ]]; then
  msg_error "InvokeAI requires CPython 3.12.x (found: ${invokeai_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset invokeai_python_minor
if ! command -v uv >/dev/null 2>&1; then
  msg_error "uv not found on PATH after setup_uv; the standalone InvokeAI launcher resolves uv from PATH to create its Python 3.12 venv."
  exit 1
fi
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null)) and uv ($(uv --version 2>/dev/null))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (invokeai-latest / invokeai-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the invokeai standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/invokeai-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing InvokeAI from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"7.0.0":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install invokeai "$INVOKEAI_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of invokeai failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=invokeai); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/invokeai/current/bin/invokeai ]] || [[ ! -x /opt/invokeai/current/bin/invokeai-web ]] || [[ ! -x /opt/invokeai/current/bin/invokeai-setup ]]; then
  msg_error "Tap package activated but /opt/invokeai/current/bin/invokeai, invokeai-web or invokeai-setup is missing or not executable."
  exit 1
fi
ln -sf /opt/invokeai/current/bin/invokeai /usr/local/bin/invokeai
ln -sf /opt/invokeai/current/bin/invokeai-web /usr/local/bin/invokeai-web
ln -sf /opt/invokeai/current/bin/invokeai-setup /usr/local/bin/invokeai-setup
if ! invokeai_check_launcher; then
  exit 1
fi
msg_ok "Installed InvokeAI from the tap ($(invokeai --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating InvokeAI state directory"
mkdir -p "$INVOKEAI_VAR_DIR" "$INVOKEAI_ROOT_DIR"
chmod 700 "$INVOKEAI_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding InvokeAI service environment"
if [[ -s "$INVOKEAI_ENV_FILE" ]]; then
  # Preserve the existing operator-edited env file across reinstalls and
  # never regenerate its values: INVOKEAI_VAR keeps the runtime and data
  # outside the versioned keg, and a backend/host/port change is an
  # explicit operator edit. No application passwords are generated here
  # (multiuser auth stores users in the SQLite database via the first-run
  # admin setup UI).
  msg_info "Existing ${INVOKEAI_ENV_FILE} preserved; values not regenerated"
else
  (
    umask 077
    {
      printf '# InvokeAI service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart invokeai\n'
      printf '# INVOKEAI_VAR keeps the launcher runtime venv per backend and the\n'
      printf '# data tree outside the versioned tap keg, so updates never orphan them.\n'
      printf 'INVOKEAI_VAR=%s\n' "$INVOKEAI_VAR_DIR"
      printf 'INVOKEAI_ROOT=%s\n' "$INVOKEAI_ROOT_DIR"
      printf 'INVOKEAI_HOST=%s\n' "$INVOKEAI_HOST"
      printf 'INVOKEAI_PORT=%s\n' "$INVOKEAI_PORT"
      printf '# Torch backend installed by the first-run uv venv (cpu default;\n'
      printf '# cu130/xpu/rocm7.2 require operator-supplied host GPU drivers and\n'
      printf '# device passthrough). Changing it requires a new setup run.\n'
      printf 'INVOKEAI_TORCH_BACKEND=%s\n' "$INVOKEAI_TORCH_BACKEND"
      printf '# Optional TLS listener paths (uvicorn speaks plain HTTP by default;\n'
      printf '# a TLS reverse proxy on the host is recommended instead):\n'
      printf '# INVOKEAI_SSL_CERTFILE=/path/fullchain.pem\n'
      printf '# INVOKEAI_SSL_KEYFILE=/path/privkey.pem\n'
      printf '# No default application credentials are seeded: open the UI on first\n'
      printf '# run and complete "Set up Invoke" to create the administrator account.\n'
    } >"$INVOKEAI_ENV_FILE"
  )
  msg_ok "Seeded ${INVOKEAI_ENV_FILE} (mode 0600, no generated passwords; admin account created via first-run UI)"
fi
chmod 600 "$INVOKEAI_ENV_FILE"

msg_info "Initializing InvokeAI Python 3.12 runtime and torch closure (backend ${INVOKEAI_TORCH_BACKEND}; network download, several GB)"
if ! invokeai_run_setup; then
  msg_error "InvokeAI runtime setup failed (nothing was enabled). The standalone package may not be published yet or the network/disk preflight failed; check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and the setup log at ${INVOKEAI_VAR_DIR}/${INVOKEAI_TORCH_BACKEND}/setup.log. The setup preflight requires at least 20 GiB free under ${INVOKEAI_VAR_DIR}."
  exit 1
fi
msg_ok "InvokeAI runtime ready under ${INVOKEAI_VAR_DIR}/${INVOKEAI_TORCH_BACKEND}"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/invokeai.service
[Unit]
Description=InvokeAI creative engine (image and video generation)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${INVOKEAI_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/invokeai-web
WorkingDirectory=/opt/invokeai
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q invokeai
systemctl restart invokeai
msg_ok "Created Service"

msg_info "Waiting for InvokeAI health probe"
if ! invokeai_wait_for_health; then
  msg_error "InvokeAI did not pass the /api/v1/app/version probe within 180 seconds on $(invokeai_env_host):$(invokeai_env_port). Check: journalctl -u invokeai"
  exit 1
fi
msg_ok "InvokeAI health probe passed"

case "$(invokeai_env_host)" in
127.* | localhost)
  msg_info "Note: InvokeAI binds loopback ($(invokeai_env_host):$(invokeai_env_port)) in plain HTTP. For LAN or public use set INVOKEAI_HOST/INVOKEAI_PORT in ${INVOKEAI_ENV_FILE}, put a TLS reverse proxy in front (the packaged uvicorn server has no TLS listener configured by default), and restart: systemctl restart invokeai."
  ;;
*)
  msg_info "Warning: InvokeAI binds $(invokeai_env_host):$(invokeai_env_port) in plain HTTP (the packaged uvicorn server has no TLS listener configured by default). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no default credentials are seeded. Open the UI on first start and complete \"Set up Invoke\" to create the administrator account; multiuser auth is upstream's default, so create that account before exposing the service beyond loopback."
msg_info "Note: data lives under ${INVOKEAI_ROOT_DIR} (SQLite invokeai.db/databases, models/, outputs/, custom_nodes/, HuggingFace cache). Models are not bundled -- download them from the UI or CLI into that tree; back up ${INVOKEAI_VAR_DIR} together with ${INVOKEAI_ENV_FILE}. No external database runs in this container; optional external MySQL needs the upstream mysql extra, which is not installed."
if [[ "$INVOKEAI_TORCH_BACKEND" != "cpu" ]]; then
  msg_info "Note: torch backend ${INVOKEAI_TORCH_BACKEND} was selected. It requires matching host GPU drivers and device passthrough supplied by the operator; this installer does not configure Proxmox GPU passthrough, and upstream ROCm 10 target-specific kernel builds are not automated (the launcher passes --torch-backend=${INVOKEAI_TORCH_BACKEND} to uv)."
fi
msg_info "Note: updates via /usr/bin/update use tap_pkg_update with the exact pinned version 7.0.0 (the per-package invokeai-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; bump the pin in ct/invokeai.sh together with homebrew-tap pkg/packages.json). Licence: Apache-2.0 application code; bundled LICENSE-* model-component terms and downloaded model weights keep their own upstream licences."

motd_ssh
customize
cleanup_lxc
