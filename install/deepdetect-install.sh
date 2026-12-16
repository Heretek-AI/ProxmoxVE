#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jolibrain/deepdetect

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# DeepDetect settings. All values can be preset for unattended installs.
#   DEEPDETECT_VERSION  Tap package version (default: 0.30.2, the version
#                       pinned by homebrew-tap pkg/packages.json and the
#                       formula)
#   DEEPDETECT_HOST     Listen address written to DEEPDETECT_HOST in the
#                       env file (default: var_deepdetect_host from the ct
#                       script, else 127.0.0.1, the tap formula service
#                       bind. Must be loopback/wildcard/localhost or a
#                       dotted-quad IPv4 literal; the Python facade speaks
#                       plain HTTP.)
#   DEEPDETECT_PORT     Listen port (default: var_deepdetect_port from the
#                       ct script, else 18144, the tap registry port;
#                       upstream C++ dede defaults to localhost:8080)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the only
#                       arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE    Tap release base override (default: the per-package
#                       deepdetect-latest rolling release)
# The tap package is a text-only keg over the official deepdetect-cpu
# 0.30.2 cp312 Python wheel (pinned URL + verified SHA256) plus PyTorch
# 2.12.1 / torchvision 0.27.1 CPU wheels installed into a Python 3.12 venv
# under /opt/deepdetect/var/deepdetect. Upstream publishes no standalone
# Linux dede server binary (the C++ REST server is Docker-only); the wheel
# embeds the same runtime and ships the deepdetect CLI, while the package's
# deepdetect-serve is a loopback HTTP facade over that embedded runtime
# (/info, /services, /predict, /train). No secrets are needed (DeepDetect
# has no built-in auth); the env file is still mode 0600 and preserves
# operator edits across reinstalls. Models and datasets are not bundled:
# the convenience directory /opt/deepdetect/models is created for them.
DEEPDETECT_VERSION="${DEEPDETECT_VERSION:-0.30.2}"
DEEPDETECT_HOST="${DEEPDETECT_HOST:-${var_deepdetect_host:-127.0.0.1}}"
DEEPDETECT_PORT="${DEEPDETECT_PORT:-${var_deepdetect_port:-18144}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
DEEPDETECT_DIR="/opt/deepdetect"
DEEPDETECT_ENV_FILE="${DEEPDETECT_DIR}/deepdetect.env"
DEEPDETECT_VAR_DIR="${DEEPDETECT_DIR}/var/deepdetect"
DEEPDETECT_MODELS_DIR="${DEEPDETECT_DIR}/models"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names other than localhost, IPv6
# literals, paths, whitespace) never reaches the env file; the Python
# stdlib HTTP server binds IPv4 only.
deepdetect_host_valid() {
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

deepdetect_port_valid() {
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

if ! deepdetect_port_valid DEEPDETECT_PORT "$DEEPDETECT_PORT"; then
  exit 1
fi
if ! deepdetect_host_valid "$DEEPDETECT_HOST"; then
  msg_error "Invalid DEEPDETECT_HOST value: $DEEPDETECT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$DEEPDETECT_VERSION" == "latest" || ! "$DEEPDETECT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$DEEPDETECT_VERSION" == *".."* ]]; then
  msg_error "Invalid DEEPDETECT_VERSION value: $DEEPDETECT_VERSION (expected an exact version such as 0.30.2)"
  exit 1
fi

# Read one KEY from the per-service env file without printing it.
# Callers pass only the fixed key names below.
deepdetect_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DEEPDETECT_ENV_FILE" 2>/dev/null | tail -n 1
}

# DEEPDETECT_HOST/DEEPDETECT_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
deepdetect_env_host() {
  local host=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    host="$(deepdetect_env_value DEEPDETECT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="$DEEPDETECT_HOST"
    ;;
  *)
    # Hostname / IPv4-literal characters pass through; the install-time
    # value was already validated.
    ;;
  esac
  printf '%s\n' "$host"
}

deepdetect_env_port() {
  local port=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    port="$(deepdetect_env_value DEEPDETECT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$DEEPDETECT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$DEEPDETECT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
deepdetect_probe_host() {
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

# Bounded probe of the DeepDetect facade /info route. The Python facade
# answers HTTP 200 with {"status":{"code":200,...},"head":{"method":
# "/info",...}}; upstream dede's /info also carries head.method
# "/info". Check the 200 status and the method/code tokens.
deepdetect_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"code":200'* && "$body" == *'"method":"/info"'* ]]
}

deepdetect_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(deepdetect_probe_host "$(deepdetect_env_host)")"
  port="$(deepdetect_env_port)"
  probe_url="http://${probe_host}:${port}/info"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if deepdetect_health_once "$probe_url"; then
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
  libgomp1 \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
deepdetect_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$deepdetect_python_bin" || ! -x "$deepdetect_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${deepdetect_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$deepdetect_python_bin" /usr/local/bin/python3.12
unset deepdetect_python_bin
deepdetect_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$deepdetect_python_minor" != "3.12" ]]; then
  msg_error "DeepDetect requires CPython 3.12.x (found: ${deepdetect_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset deepdetect_python_minor
if ! command -v uv >/dev/null 2>&1; then
  msg_error "uv not found on PATH after setup_uv; the launcher needs it for the first-run Python venv."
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
# releases (deepdetect-latest / deepdetect-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the deepdetect standalone artifact is published
# this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/deepdetect-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing DeepDetect from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.30.2":{"linux-x86_64":{...}}}}), so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install deepdetect "$DEEPDETECT_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of deepdetect failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=deepdetect); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
for deepdetect_cmd in deepdetect deepdetect-serve deepdetect-setup; do
  if [[ ! -x "/opt/deepdetect/current/bin/${deepdetect_cmd}" ]]; then
    msg_error "Tap package activated but /opt/deepdetect/current/bin/${deepdetect_cmd} is missing or not executable."
    exit 1
  fi
  ln -sf "/opt/deepdetect/current/bin/${deepdetect_cmd}" "/usr/local/bin/${deepdetect_cmd}"
done
unset deepdetect_cmd
msg_ok "Installed DeepDetect from the tap ($(deepdetect --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating DeepDetect state and model directories"
mkdir -p "$DEEPDETECT_VAR_DIR" "$DEEPDETECT_MODELS_DIR"
chmod 700 "$DEEPDETECT_VAR_DIR" "$DEEPDETECT_MODELS_DIR"
msg_ok "Created ${DEEPDETECT_VAR_DIR} and ${DEEPDETECT_MODELS_DIR}"

msg_info "Seeding DeepDetect service environment"
if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
  # Preserve operator edits across reinstalls; the file has no secrets
  # but pins the stable var tree outside the versioned tap keg.
  msg_info "Existing ${DEEPDETECT_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# deepdetect service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart deepdetect\n'
      printf 'DEEPDETECT_VAR=%s\n' "$DEEPDETECT_VAR_DIR"
      printf 'DEEPDETECT_HOST=%s\n' "$DEEPDETECT_HOST"
      printf 'DEEPDETECT_PORT=%s\n' "$DEEPDETECT_PORT"
      printf '# Convenience models directory (paths in API requests are local to the server):\n'
      printf '# DEEPDETECT_MODELS=%s\n' "$DEEPDETECT_MODELS_DIR"
    } >"$DEEPDETECT_ENV_FILE"
  )
  msg_ok "Seeded ${DEEPDETECT_ENV_FILE} (mode 0600)"
fi
chmod 600 "$DEEPDETECT_ENV_FILE"

msg_info "Provisioning the DeepDetect Python 3.12 runtime (downloads the pinned deepdetect-cpu 0.30.2 wheel + PyTorch CPU wheels; several minutes)"
if ! $STD env DEEPDETECT_VAR="$DEEPDETECT_VAR_DIR" deepdetect-setup; then
  msg_error "DeepDetect first-run runtime setup failed (pinned wheel SHA256 verification, uv venv creation, or import check). See /opt/deepdetect/var/deepdetect/cpu/setup.log and retry deepdetect-setup."
  exit 1
fi
deepdetect_setup_status="$(DEEPDETECT_VAR="$DEEPDETECT_VAR_DIR" deepdetect-setup --status --json 2>/dev/null || true)"
if [[ "$deepdetect_setup_status" != *'"ready":true'* ]]; then
  msg_error "DeepDetect runtime status is not ready after setup: ${deepdetect_setup_status:-empty}. See /opt/deepdetect/var/deepdetect/cpu/setup.log."
  exit 1
fi
unset deepdetect_setup_status
msg_ok "Provisioned the DeepDetect runtime under ${DEEPDETECT_VAR_DIR}/cpu"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/deepdetect.service
[Unit]
Description=DeepDetect AI inference server (Python runtime HTTP facade)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${DEEPDETECT_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/deepdetect-serve
WorkingDirectory=${DEEPDETECT_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q deepdetect
systemctl restart deepdetect
msg_ok "Created Service"

msg_info "Waiting for DeepDetect health probe"
if ! deepdetect_wait_for_health; then
  msg_error "DeepDetect did not pass the /info probe within 180 seconds on $(deepdetect_env_host):$(deepdetect_env_port). Check: journalctl -u deepdetect"
  exit 1
fi
msg_ok "DeepDetect health probe passed"

case "$(deepdetect_env_host)" in
127.*)
  msg_info "Note: the server binds loopback ($(deepdetect_env_host):$(deepdetect_env_port)) in plain HTTP and has no authentication of its own. Front it with your own TLS reverse proxy for LAN or public use; do not expose the plain-HTTP port raw to the internet."
  ;;
*)
  msg_info "Warning: the server binds $(deepdetect_env_host):$(deepdetect_env_port) in plain HTTP with no authentication of its own (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: this package wraps the official deepdetect-cpu 0.30.2 Python wheel (embedded runtime + upstream deepdetect CLI) and serves a loopback HTTP facade over it (/info, /services, /predict, /train, /health). Upstream's C++ dede REST server is Docker-only and is not packaged; Swagger UI, service_start_list, the full dede error catalogue, GPU/CUDA/TensorRT and built-in auth/TLS are not available here. Use the upstream Docker image for those."
msg_info "Note: models, weights and datasets are not bundled. Store them under ${DEEPDETECT_MODELS_DIR} (or any path readable by the service) and pass those local paths in API requests; there is no database. Keep backups of that tree and of ${DEEPDETECT_VAR_DIR} (the venv is rebuildable with deepdetect-setup --repair). Status: deepdetect-setup --status; logs: journalctl -u deepdetect and ${DEEPDETECT_VAR_DIR}/cpu/setup.log."
msg_info "Note: configuration lives in ${DEEPDETECT_ENV_FILE} (mode 0600): DEEPDETECT_HOST, DEEPDETECT_PORT and DEEPDETECT_VAR. Apply edits with systemctl restart deepdetect. Updates run tap_pkg_update with the version pinned to the tap package (0.30.2), restart the service, and gate on the /info probe, rolling back to the previous version when the probe fails."

motd_ssh
customize
cleanup_lxc
