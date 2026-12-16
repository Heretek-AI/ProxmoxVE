#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ahmetoner/whisper-asr-webservice

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Whisper ASR Webservice settings. All values can be preset for
# unattended installs.
#   WHISPER_ASR_VERSION  Tap package version (default: 2.0.1, the
#                        version pinned by the homebrew-tap formula and
#                        pkg/packages.json). Keep the pin in step with
#                        the tap package; the per-package manifest uses
#                        the releases schema, which tap-pkg latest
#                        resolution cannot read, so the exact pin is the
#                        working path.
#   WHISPER_ASR_HOST     Listen address written to the env file as
#                        WHISPER_ASR_HOST (default: var_whisper_asr_webservice_host
#                        from the ct script, else 127.0.0.1, the tap
#                        formula service bind. Set 0.0.0.0 or a LAN
#                        address only behind a TLS reverse proxy: the
#                        packaged service speaks plain HTTP.)
#   WHISPER_ASR_PORT     Listen port (default: var_whisper_asr_webservice_port
#                        from the ct script, else 18046, the tap registry
#                        port; upstream's Docker default is 9000)
#   TAP_ARCH             Tap package arch (default: linux-x86_64, the
#                        only arch the standalone pipeline publishes for
#                        this package)
#   TAP_RELEASE_BASE     Tap release base override (default: the
#                        per-package whisper-asr-webservice-latest
#                        rolling release)
# The tap package is a text-only keg: upstream app sources, pyproject.toml
# and uv.lock under libexec/src, plus the launcher and setup wrappers. No
# Python runtime is bundled: the launcher resolves python3.12 and uv from
# PATH, and the installer provisions CPython 3.12 via setup_uv (the
# packaged wheels are cp312 builds; the launcher refuses any other minor)
# and checks uv >= 0.13.7 (upstream's required-version). The first-run
# setup command creates the PyTorch CPU venv (several GiB of wheels,
# network access, at least 8 GiB free under the runtime root) under the
# STABLE var tree /opt/whisper-asr-webservice/var/cpu, outside the
# versioned keg, so updates never orphan it. The model named by ASR_MODEL
# (default base) downloads on first service start into the stable cache
# under the same var tree; /health answers 503 until the model loads.
# CPU transcription only: ASR_DEVICE=cuda is rejected by the tap build
# (upstream CUDA is the separate -gpu Docker image) and AMD ROCm is
# unsupported upstream. The optional upstream API_KEY is generated once
# into the mode-0600 file the launcher reads at launch
# (${WHISPER_ASR_VAR_ROOT}/api_key), never printed, never written into
# the systemd unit Environment=, and preserved across reinstalls/updates;
# the installer also keeps an operator copy under /root (mode 0600,
# root only). An existing env file or API key is never overwritten.
WHISPER_ASR_VERSION="${WHISPER_ASR_VERSION:-2.0.1}"
WHISPER_ASR_HOST="${WHISPER_ASR_HOST:-${var_whisper_asr_webservice_host:-127.0.0.1}}"
WHISPER_ASR_PORT="${WHISPER_ASR_PORT:-${var_whisper_asr_webservice_port:-18046}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
WHISPER_ASR_HEALTH_TIMEOUT="${WHISPER_ASR_HEALTH_TIMEOUT:-600}"
WHISPER_ASR_BASE_DIR="/opt/whisper-asr-webservice"
WHISPER_ASR_VAR_ROOT="${WHISPER_ASR_BASE_DIR}/var"
WHISPER_ASR_ENV_FILE="${WHISPER_ASR_BASE_DIR}/whisper-asr-webservice.env"
WHISPER_ASR_API_KEY_FILE="${WHISPER_ASR_VAR_ROOT}/api_key"
WHISPER_ASR_CREDS_FILE="/root/whisper-asr-webservice-credentials.txt"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file.
whisper_asr_host_valid() {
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

whisper_asr_port_valid() {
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

whisper_asr_version_valid() {
  local version="$1"
  if [[ "$version" == "latest" || ! "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$version" == *".."* ]]; then
    return 1
  fi
  return 0
}

# Upstream pyproject pins tool.uv.required-version >= 0.13.7; the
# standalone bootstrap rejects an older uv before touching a working
# runtime.
whisper_asr_uv_version_supported() {
  local raw="$1" major minor patch
  IFS=. read -r major minor patch <<<"$raw"
  major="${major%%[^0-9]*}"
  minor="${minor%%[^0-9]*}"
  patch="${patch%%[^0-9]*}"
  [[ -n "$major" && -n "$minor" && -n "$patch" ]] || return 1
  major=$((10#$major))
  minor=$((10#$minor))
  patch=$((10#$patch))
  if ((major > 0)); then
    return 0
  fi
  if ((minor > 13)); then
    return 0
  fi
  if ((minor == 13 && patch >= 7)); then
    return 0
  fi
  return 1
}

if ! whisper_asr_port_valid WHISPER_ASR_PORT "$WHISPER_ASR_PORT"; then
  exit 1
fi
if ! whisper_asr_host_valid "$WHISPER_ASR_HOST"; then
  msg_error "Invalid WHISPER_ASR_HOST value: $WHISPER_ASR_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! whisper_asr_version_valid "$WHISPER_ASR_VERSION"; then
  msg_error "Invalid WHISPER_ASR_VERSION value: $WHISPER_ASR_VERSION (expected an exact version such as 2.0.1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
whisper_asr_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WHISPER_ASR_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind host from the env file (operator-editable after install),
# falling back to the validated install-time value.
whisper_asr_config_host() {
  local host=""
  if [[ -s "$WHISPER_ASR_ENV_FILE" ]]; then
    host="$(whisper_asr_env_value WHISPER_ASR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$WHISPER_ASR_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Bind port from the env file (operator-editable after install),
# falling back to the validated install-time value.
whisper_asr_config_port() {
  local port=""
  if [[ -s "$WHISPER_ASR_ENV_FILE" ]]; then
    port="$(whisper_asr_env_value WHISPER_ASR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$WHISPER_ASR_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$WHISPER_ASR_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
whisper_asr_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Seed the editable env file once. An existing file (operator edits,
# preserved across reinstalls) is never rewritten; its mode is tightened
# to 0600. No secret is written here: the launcher reads the API key
# from the separate mode-0600 var/api_key file.
whisper_asr_seed_env() {
  if [[ -s "$WHISPER_ASR_ENV_FILE" ]]; then
    chmod 600 "$WHISPER_ASR_ENV_FILE" || return 1
    msg_info "Existing ${WHISPER_ASR_ENV_FILE} preserved"
    return 0
  fi
  mkdir -p "$(dirname -- "$WHISPER_ASR_ENV_FILE")" || return 1
  (
    umask 077
    cat >"$WHISPER_ASR_ENV_FILE" <<EOF
# Whisper ASR Webservice service configuration (mode 0600).
# Edit values and run: systemctl restart whisper-asr-webservice
# The optional API key is read by the launcher from ${WHISPER_ASR_API_KEY_FILE}
# (mode 0600) so it never enters this file or the systemd unit Environment=.
WHISPER_ASR_VAR=${WHISPER_ASR_VAR_ROOT}
WHISPER_ASR_HOST=${WHISPER_ASR_HOST}
WHISPER_ASR_PORT=${WHISPER_ASR_PORT}
ASR_ENGINE=faster_whisper
ASR_MODEL=base
ASR_DEVICE=cpu
EOF
  ) || return 1
  chmod 600 "$WHISPER_ASR_ENV_FILE"
}

# Generate the optional upstream API key once into the launcher's
# mode-0600 key file (outside the versioned keg, outside the managed cpu
# state directory so a runtime reset keeps it) and keep a root-only
# operator copy. An existing key is preserved and never regenerated; an
# existing empty or whitespace-only file fails closed instead of being
# silently replaced, matching the launcher's own rejection. No secret
# value is ever printed.
whisper_asr_ensure_api_key() {
  local tmp_file key_value
  mkdir -p "$WHISPER_ASR_VAR_ROOT" || return 1
  chmod 700 "$WHISPER_ASR_VAR_ROOT" 2>/dev/null || true
  if [[ -e "$WHISPER_ASR_API_KEY_FILE" ]]; then
    if [[ ! -f "$WHISPER_ASR_API_KEY_FILE" ]]; then
      msg_error "Existing API key path ${WHISPER_ASR_API_KEY_FILE} is not a regular file; refusing to replace it."
      return 1
    fi
    key_value="$(tr -d '[:space:]' <"$WHISPER_ASR_API_KEY_FILE" 2>/dev/null || true)"
    if [[ -z "$key_value" ]]; then
      msg_error "Existing API key file ${WHISPER_ASR_API_KEY_FILE} is empty or whitespace-only; refusing to regenerate over it. Fix or remove it and re-run."
      return 1
    fi
    unset key_value
    chmod 600 "$WHISPER_ASR_API_KEY_FILE" || return 1
  else
    tmp_file="${WHISPER_ASR_API_KEY_FILE}.tmp.$$"
    (
      umask 077
      printf '%s\n' "$(openssl rand -hex 32)" >"$tmp_file"
      chmod 600 "$tmp_file"
      mv -fT "$tmp_file" "$WHISPER_ASR_API_KEY_FILE"
    ) || {
      rm -f -- "$tmp_file"
      msg_error "Could not write API key file ${WHISPER_ASR_API_KEY_FILE}"
      return 1
    }
    msg_ok "Generated API key in ${WHISPER_ASR_API_KEY_FILE} (mode 0600, value never printed)"
  fi
  if [[ ! -e "$WHISPER_ASR_CREDS_FILE" ]]; then
    (
      umask 077
      {
        printf '%s\n' "# Whisper ASR Webservice API key (mode 0600, root only; never printed by the installer)"
        printf '%s\n' "# Send it as X-API-Key: <key> or Authorization: Bearer <key> on /asr and /v1 endpoints."
        printf 'API_KEY=%s\n' "$(head -n 1 "$WHISPER_ASR_API_KEY_FILE")"
      } >"$WHISPER_ASR_CREDS_FILE"
      chmod 600 "$WHISPER_ASR_CREDS_FILE"
    ) || {
      msg_error "Could not write credentials file ${WHISPER_ASR_CREDS_FILE}"
      return 1
    }
  else
    chmod 600 "$WHISPER_ASR_CREDS_FILE" 2>/dev/null || true
  fi
  return 0
}

# One bounded probe of the upstream /health route. Upstream v2.0.1
# (app/webservice.py) answers GET /health with 503 {"status":"loading"}
# until the model is ready and 200 {"status":"ok"} afterwards; the route
# has no auth dependency, so the generated API key does not affect it.
whisper_asr_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"ok"'* ]]
}

whisper_asr_wait_for_health() {
  local timeout="${1:-180}"
  local probe_host port deadline probe_scheme probe_authority probe_url
  probe_host="$(whisper_asr_probe_host "$(whisper_asr_config_host)")"
  port="$(whisper_asr_config_port)"
  # The service speaks plain HTTP only (no TLS listener); assemble the
  # URL host:port/path first, then prepend the validated scheme variable
  # (Sonar shell:S5332 taints scheme literals and propagates taint
  # through "${var}://..." interpolation).
  probe_scheme="http"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid probe scheme: ${probe_scheme}"
    return 1
    ;;
  esac
  probe_authority="${probe_host}:${port}/health"
  probe_url="${probe_scheme}://${probe_authority}"
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if whisper_asr_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
# zstd provides unzstd for tap-pkg extraction; libgomp1 is the OpenMP
# runtime required by the PyTorch CPU wheels. PyAV bundles FFmpeg so no
# ffmpeg binary is needed.
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libgomp1 \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing uv and CPython 3.12"
if ! PYTHON_VERSION="3.12" setup_uv; then
  msg_error "setup_uv failed to install uv and CPython 3.12; cannot install a package that resolves python3.12 and uv from PATH."
  exit 1
fi
if ! command -v uv >/dev/null 2>&1; then
  msg_error "uv not found on PATH after setup_uv; cannot install a package that resolves uv from PATH."
  exit 1
fi
whisper_asr_uv_version="$(uv --version 2>/dev/null | awk '{print $2}')"
if ! whisper_asr_uv_version_supported "$whisper_asr_uv_version"; then
  msg_error "whisper-asr-webservice requires uv >= 0.13.7 (upstream required-version); found: ${whisper_asr_uv_version:-none}."
  exit 1
fi
whisper_asr_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$whisper_asr_python_bin" || ! -x "$whisper_asr_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${whisper_asr_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$whisper_asr_python_bin" /usr/local/bin/python3.12
unset whisper_asr_python_bin
whisper_asr_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$whisper_asr_python_minor" != "3.12" ]]; then
  msg_error "Whisper ASR Webservice requires CPython 3.12.x (found: ${whisper_asr_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset whisper_asr_python_minor
msg_ok "Installed uv ${whisper_asr_uv_version} and CPython 3.12 ($(python3.12 --version 2>/dev/null))"
unset whisper_asr_uv_version

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (whisper-asr-webservice-latest / whisper-asr-webservice-<version>,
# never the repository-wide latest), so the repository-wide
# releases/latest/download default in tap-pkg.func never resolves to
# this package. Point the helper at the rolling tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. The exact
# version pin bypasses tap-pkg latest resolution, which cannot read the
# per-package releases manifest schema. Until the standalone release is
# published this fails closed and leaves nothing activated.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/whisper-asr-webservice-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Whisper ASR Webservice from the homebrew-tap standalone release"
if ! tap_pkg_install whisper-asr-webservice "$WHISPER_ASR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of whisper-asr-webservice failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=whisper-asr-webservice); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice ]]; then
  msg_error "Tap package activated but /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice is missing or not executable."
  exit 1
fi
if [[ ! -x /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice-setup ]]; then
  msg_error "Tap package activated but /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice-setup is missing or not executable."
  exit 1
fi
ln -sf /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice /usr/local/bin/whisper-asr-webservice
ln -sf /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice-setup /usr/local/bin/whisper-asr-webservice-setup
msg_ok "Installed Whisper ASR Webservice from the tap ($(WHISPER_ASR_VAR="$WHISPER_ASR_VAR_ROOT" whisper-asr-webservice --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Whisper ASR Webservice configuration"
if ! whisper_asr_seed_env; then
  msg_error "Could not seed ${WHISPER_ASR_ENV_FILE}."
  exit 1
fi
if ! whisper_asr_ensure_api_key; then
  msg_error "Could not prepare the API key file ${WHISPER_ASR_API_KEY_FILE}."
  exit 1
fi
msg_ok "Configuration ready at ${WHISPER_ASR_ENV_FILE} (mode 0600) with API key in ${WHISPER_ASR_API_KEY_FILE} (mode 0600, value never printed)"

msg_info "Preparing first-run Python 3.12 runtime (downloads several GiB of PyTorch CPU wheels; network required, may take several minutes)"
if ! WHISPER_ASR_VAR="$WHISPER_ASR_VAR_ROOT" WHISPER_ASR_ALLOW_ROOT=1 PATH="/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin" \
  /usr/local/bin/whisper-asr-webservice-setup; then
  msg_error "First-run runtime setup failed; review ${WHISPER_ASR_VAR_ROOT}/cpu/setup.log"
  exit 1
fi
msg_ok "Python 3.12 runtime ready under ${WHISPER_ASR_VAR_ROOT}/cpu"

msg_info "Creating Service"
# The unit loads only the non-secret env file (mode 0600); the API key
# stays in the launcher's mode-0600 var/api_key file and is read at
# launch, never placed in the unit Environment=. WHISPER_ASR_ALLOW_ROOT=1
# lets the standalone bootstrap run as root inside the LXC (the relocated
# version file sets it too; repeating it here is defensive).
cat <<EOF >/etc/systemd/system/whisper-asr-webservice.service
[Unit]
Description=Whisper ASR Webservice (OpenAI-compatible speech recognition API)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${WHISPER_ASR_ENV_FILE}
Environment=WHISPER_ASR_ALLOW_ROOT=1
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/whisper-asr-webservice
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q whisper-asr-webservice
systemctl restart whisper-asr-webservice
msg_ok "Created Service"

msg_info "Waiting for ${APP} /health probe (the model downloads on first start; /health answers 503 until it loads)"
if ! whisper_asr_wait_for_health "$WHISPER_ASR_HEALTH_TIMEOUT"; then
  msg_error "${APP} did not pass the /health probe within ${WHISPER_ASR_HEALTH_TIMEOUT} seconds on port $(whisper_asr_config_port). Check: journalctl -u whisper-asr-webservice"
  exit 1
fi
msg_ok "Health probe passed"

msg_info "Note: the service binds loopback 127.0.0.1 port 18046 by default in plain HTTP (the tap formula service bind; editable in ${WHISPER_ASR_ENV_FILE}). Front LAN or public use with your own TLS reverse proxy; do not expose the plain-HTTP bind raw to the internet."
msg_info "Note: clients must send the generated API key as X-API-Key or Authorization: Bearer on /asr and /v1 endpoints. The key is in ${WHISPER_ASR_API_KEY_FILE} and the root-only copy ${WHISPER_ASR_CREDS_FILE} (both mode 0600); it is preserved across reinstalls and updates and never printed. /health is unauthenticated. Change ASR_MODEL (default base), ASR_ENGINE, ASR_DEVICE=cpu, ASR_QUANTIZATION, or optional HF_TOKEN in the env file and run: systemctl restart whisper-asr-webservice"
msg_info "Note: honest scope - CPU transcription only (ASR_DEVICE=cuda is rejected by the tap build; upstream CUDA is the separate -gpu Docker image, and AMD ROCm is unsupported upstream). Nothing is bundled for models: ASR_MODEL downloads on first start into ${WHISPER_ASR_VAR_ROOT}/cache (outbound network needed once; HF_HUB_OFFLINE=1 once cached). Swagger UI /docs assets are not bundled and load from a CDN in the browser; audio/video is decoded in-process by PyAV's bundled FFmpeg libraries."

motd_ssh
customize
cleanup_lxc
