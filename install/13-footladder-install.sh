#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wasi-master/13ft

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# 13 Foot Ladder settings. All values can be preset for unattended installs.
#   THIRTEEN_FOOTLADDER_VERSION  Tap package version (default: 0.5.0, the
#                                version pinned by homebrew-tap pkg/packages.json
#                                and Formula/thirteen-footladder.rb; "latest"
#                                is refused because the per-package manifest is
#                                releases-shaped and tap-pkg latest resolution
#                                fails closed)
#   THIRTEEN_FOOTLADDER_HOST     Listen address written to the env file as
#                                THIRTEEN_FOOTLADDER_HOST (default:
#                                var_thirteen_footladder_host from the ct script,
#                                else 127.0.0.1, the tap formula service bind;
#                                plain HTTP, front with a TLS reverse proxy plus
#                                access control if exposed at all)
#   THIRTEEN_FOOTLADDER_PORT     Listen port (default: var_thirteen_footladder_port
#                                from the ct script, else 18156, the tap registry
#                                port; upstream Docker default is 5000)
#   THIRTEEN_FOOTLADDER_LOCALE   Upstream UI locale (default:
#                                var_thirteen_footladder_locale from the ct
#                                script, else en; packaged: en de es eu fr it ja
#                                ko pt ru zh)
#   TAP_ARCH                     Tap package arch (default: linux-x86_64, the
#                                only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE             Tap release base override (default: the
#                                per-package thirteen-footladder-latest rolling
#                                release)
# The tap package/formula key is thirteen-footladder because Homebrew formula
# class names cannot start with a digit; this ProxmoxVE script keeps the issue
# slug 13-footladder. The package is a Flask/gunicorn app with a CPython 3.13
# wheel closure; CPython 3.13 is provisioned via setup_uv and the launcher
# resolves python3.13 from PATH. There is no database, no auth, and no API
# key. The editable env file lives outside the versioned tap keg at
# /opt/thirteen-footladder/thirteen-footladder.env (mode 0600), is seeded only
# when absent, and is preserved across updates/reinstalls.
THIRTEEN_FOOTLADDER_VERSION="${THIRTEEN_FOOTLADDER_VERSION:-0.5.0}"
THIRTEEN_FOOTLADDER_HOST="${THIRTEEN_FOOTLADDER_HOST:-${var_thirteen_footladder_host:-127.0.0.1}}"
THIRTEEN_FOOTLADDER_PORT="${THIRTEEN_FOOTLADDER_PORT:-${var_thirteen_footladder_port:-18156}}"
THIRTEEN_FOOTLADDER_LOCALE="${THIRTEEN_FOOTLADDER_LOCALE:-${var_thirteen_footladder_locale:-en}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg; no secrets
# are stored here (the service has no auth/database/API credentials).
THIRTEEN_FOOTLADDER_ENV_FILE="/opt/thirteen-footladder/thirteen-footladder.env"
THIRTEEN_FOOTLADDER_VAR_DIR="/opt/thirteen-footladder/var"
THIRTEEN_FOOTLADDER_PKG_NAME="thirteen-footladder"

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace)
# never reaches the env file.
thirteen_footladder_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | :: | ::1 | localhost)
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

thirteen_footladder_port_valid() {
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

thirteen_footladder_locale_valid() {
  local locale="$1"
  case "$locale" in
  en | de | es | eu | fr | it | ja | ko | pt | ru | zh)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

if ! thirteen_footladder_port_valid THIRTEEN_FOOTLADDER_PORT "$THIRTEEN_FOOTLADDER_PORT"; then
  exit 1
fi
if ! thirteen_footladder_host_valid "$THIRTEEN_FOOTLADDER_HOST"; then
  msg_error "Invalid THIRTEEN_FOOTLADDER_HOST value: $THIRTEEN_FOOTLADDER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, ::1, or localhost)"
  exit 1
fi
if ! thirteen_footladder_locale_valid "$THIRTEEN_FOOTLADDER_LOCALE"; then
  msg_error "Invalid THIRTEEN_FOOTLADDER_LOCALE value: $THIRTEEN_FOOTLADDER_LOCALE (expected one of en de es eu fr it ja ko pt ru zh)"
  exit 1
fi
if [[ "$THIRTEEN_FOOTLADDER_VERSION" == "latest" || ! "$THIRTEEN_FOOTLADDER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$THIRTEEN_FOOTLADDER_VERSION" == *".."* ]]; then
  msg_error "Invalid THIRTEEN_FOOTLADDER_VERSION value: $THIRTEEN_FOOTLADDER_VERSION (expected an exact version such as 0.5.0; latest is refused because the per-package manifest is releases-shaped)"
  exit 1
fi

thirteen_footladder_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$THIRTEEN_FOOTLADDER_ENV_FILE" 2>/dev/null | tail -n 1
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
thirteen_footladder_env_host() {
  local host=""
  if [[ -s "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
    host="$(thirteen_footladder_env_value THIRTEEN_FOOTLADDER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$THIRTEEN_FOOTLADDER_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

thirteen_footladder_env_port() {
  local port=""
  if [[ -s "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
    port="$(thirteen_footladder_env_value THIRTEEN_FOOTLADDER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$THIRTEEN_FOOTLADDER_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$THIRTEEN_FOOTLADDER_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard/loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
thirteen_footladder_probe_host() {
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

# One bounded probe of the upstream main page: portable.py GET / renders
# the "13ft Ladder" HTML for the configured locale. The probe checks
# both HTTP 200 and that title token.
thirteen_footladder_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"13ft Ladder"* ]]
}

thirteen_footladder_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(thirteen_footladder_probe_host "$(thirteen_footladder_env_host)")"
  port="$(thirteen_footladder_env_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if thirteen_footladder_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.13 via uv"
PYTHON_VERSION="3.13" setup_uv
thirteen_footladder_python_bin="$(uv python find 3.13 2>/dev/null || true)"
if [[ -z "$thirteen_footladder_python_bin" || ! -x "$thirteen_footladder_python_bin" ]]; then
  msg_error "CPython 3.13 not found after setup_uv (uv python find 3.13 returned: ${thirteen_footladder_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
ln -sf "$thirteen_footladder_python_bin" /usr/local/bin/python3.13
unset thirteen_footladder_python_bin
thirteen_footladder_python_minor="$(python3.13 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$thirteen_footladder_python_minor" != "3.13" ]]; then
  msg_error "13 Foot Ladder requires CPython 3.13.x on PATH as python3.13 (found: ${thirteen_footladder_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset thirteen_footladder_python_minor
msg_ok "Installed CPython 3.13 ($(python3.13 --version 2>/dev/null))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (thirteen-footladder-latest / thirteen-footladder-<version>,
# never the repository-wide latest), so point tap-pkg at the rolling tag
# unless the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a
# preset value. Until the thirteen-footladder standalone artifact is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/thirteen-footladder-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing 13 Foot Ladder from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest, so
# resolving "latest" finds no entry and fails closed. Keep the pin in
# step with homebrew-tap pkg/packages.json.
if ! tap_pkg_install "$THIRTEEN_FOOTLADDER_PKG_NAME" "$THIRTEEN_FOOTLADDER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of thirteen-footladder failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=thirteen-footladder); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/thirteen-footladder/current/bin/thirteen-footladder ]]; then
  msg_error "Tap package activated but /opt/thirteen-footladder/current/bin/thirteen-footladder is missing or not executable."
  exit 1
fi
ln -sf /opt/thirteen-footladder/current/bin/thirteen-footladder /usr/local/bin/thirteen-footladder

# The launcher embeds its CPython runtime path. In the standalone
# package that is relocated to python3.13 from PATH; an absolute path
# that does not exist here means the package was not relocated for
# standalone hosts. Fail closed instead of writing a dead service.
thirteen_footladder_launcher_python="$(sed -n 's/^THIRTEEN_FOOTLADDER_PYTHON="\(.*\)"$/\1/p' "$(readlink -f /opt/thirteen-footladder/current/bin/thirteen-footladder)" | head -n 1)"
case "$thirteen_footladder_launcher_python" in
/*)
  if [[ ! -x "$thirteen_footladder_launcher_python" ]]; then
    msg_error "13 Foot Ladder launcher points at nonexistent Python runtime ${thirteen_footladder_launcher_python}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
python3.13 | "")
  if [[ -z "$thirteen_footladder_launcher_python" ]]; then
    msg_error "13 Foot Ladder launcher is missing THIRTEEN_FOOTLADDER_PYTHON; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v python3.13 >/dev/null 2>&1; then
    msg_error "13 Foot Ladder launcher Python runtime 'python3.13' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$thirteen_footladder_launcher_python" >/dev/null 2>&1; then
    msg_error "13 Foot Ladder launcher Python runtime '${thirteen_footladder_launcher_python}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset thirteen_footladder_launcher_python
msg_ok "Installed 13 Foot Ladder from the tap ($(thirteen-footladder --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding 13 Foot Ladder service environment"
mkdir -p /opt/thirteen-footladder "$THIRTEEN_FOOTLADDER_VAR_DIR"
chmod 700 /opt/thirteen-footladder "$THIRTEEN_FOOTLADDER_VAR_DIR"
if [[ -s "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
  # Preserve operator edits across reinstalls; never overwrite an
  # existing env file. No secrets live here (the service has no
  # auth/database/API credentials), so nothing is generated either.
  msg_info "Existing ${THIRTEEN_FOOTLADDER_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# 13 Foot Ladder service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart thirteen-footladder\n'
      printf '# No secrets, database, or admin credentials are required or generated.\n'
      printf 'THIRTEEN_FOOTLADDER_HOST=%s\n' "$THIRTEEN_FOOTLADDER_HOST"
      printf 'THIRTEEN_FOOTLADDER_PORT=%s\n' "$THIRTEEN_FOOTLADDER_PORT"
      printf 'THIRTEEN_FOOTLADDER_VAR=%s\n' "$THIRTEEN_FOOTLADDER_VAR_DIR"
      printf 'LOCALE=%s\n' "$THIRTEEN_FOOTLADDER_LOCALE"
    } >"$THIRTEEN_FOOTLADDER_ENV_FILE"
  )
  msg_ok "Seeded ${THIRTEEN_FOOTLADDER_ENV_FILE} (mode 0600)"
fi
chmod 600 "$THIRTEEN_FOOTLADDER_ENV_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/thirteen-footladder.service
[Unit]
Description=13 Foot Ladder (13ft) web UI and URL proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${THIRTEEN_FOOTLADDER_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/thirteen-footladder
WorkingDirectory=/opt/thirteen-footladder
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q thirteen-footladder
systemctl restart thirteen-footladder
msg_ok "Created Service"

msg_info "Waiting for 13 Foot Ladder main-page probe"
if ! thirteen_footladder_wait_for_health; then
  msg_error "13 Foot Ladder did not pass the main-page probe within 120 seconds on $(thirteen_footladder_env_host):$(thirteen_footladder_env_port). Check: journalctl -u thirteen-footladder"
  exit 1
fi
msg_ok "13 Foot Ladder main-page probe passed"

case "$(thirteen_footladder_env_host)" in
127.* | localhost)
  msg_info "Note: 13 Foot Ladder binds loopback ($(thirteen_footladder_env_host):$(thirteen_footladder_env_port)) in plain HTTP. For LAN or public use set THIRTEEN_FOOTLADDER_HOST/PORT in ${THIRTEEN_FOOTLADDER_ENV_FILE}, put your own TLS reverse proxy with access control in front (the packaged gunicorn service has no TLS listener), and restart: systemctl restart thirteen-footladder."
  ;;
*)
  msg_info "Warning: 13 Foot Ladder binds $(thirteen_footladder_env_host):$(thirteen_footladder_env_port) in plain HTTP (the packaged gunicorn service has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy plus access control and/or a host firewall on a trusted network."
  ;;
esac
msg_info "Warning: this service is an unauthenticated arbitrary-URL fetcher and 13ft paywall-bypass proxy (Googlebot User-Agent plus Freedium/archive fallbacks). Any client that can reach the port can make the host fetch URLs server-side; never expose it as an open proxy. The upstream code is MIT licensed, but fetched article content remains the publishers' and impersonating Googlebot/stripping paywalls may violate publishers' terms; review your legal/ToS position before use."
msg_info "Note: no secrets, database, or admin credentials are generated or required. Settings live in ${THIRTEEN_FOOTLADDER_ENV_FILE} (mode 0600); updates preserve the file and the var tree."

motd_ssh
customize
cleanup_lxc
