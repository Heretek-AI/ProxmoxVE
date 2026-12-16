#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mrusse/soularr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Soularr settings. All values can be preset for unattended installs.
#   SOULARR_VERSION     Tap package version (default: 1.2.3, the
#                       version pinned by homebrew-tap Formula/soularr.rb;
#                       must be an exact version -- "latest" is rejected
#                       because the per-package release ships a
#                       releases-shaped manifest tap-pkg cannot resolve)
#   SOULARR_HOST        Loopback bind address written to the env file as
#                       SOULARR_HOST (default: var_soularr_host from the
#                       ct script, else 127.0.0.1, the tap formula service
#                       bind). The tap launcher refuses non-loopback hosts
#                       because the WebUI has no authentication and can
#                       read/rewrite config.ini (both API keys) and delete
#                       failed-import folders.
#   SOULARR_PORT        Listen port (default: var_soularr_port from the ct
#                       script, else 18047, the tap registry port;
#                       upstream's Docker default is 8265)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the only
#                       arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package soularr-latest rolling release)
# The standalone soularr package is not published yet (the tap formula
# notes Python runtime relocation is deferred), so tap_pkg_install fails
# closed here until the soularr-latest release exists; nothing is
# activated on failure. The packaged wheels are CPython 3.12 builds, so
# the installer provisions CPython 3.12 via the core setup_uv helper and
# puts python3.12 on PATH for the standalone launcher. Lidarr and Slskd
# are external services and are NOT bundled: both placeholder API keys
# and the shared download directory are edited in
# /opt/soularr/var/soularr/config.ini.
SOULARR_VERSION="${SOULARR_VERSION:-1.2.3}"
SOULARR_HOST="${SOULARR_HOST:-${var_soularr_host:-127.0.0.1}}"
SOULARR_PORT="${SOULARR_PORT:-${var_soularr_port:-18047}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services soularr.env). It
# holds only non-secret daemon settings, never API keys, so it is mode
# 0600 anyway (matching the formula env file).
SOULARR_ENV_FILE="/opt/soularr/soularr.env"
SOULARR_VAR_DIR="/opt/soularr/var/soularr"
SOULARR_CONFIG_FILE="${SOULARR_VAR_DIR}/config.ini"
SOULARR_SAMPLE_CONFIG="/opt/soularr/current/share/soularr/config.ini.sample"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback only: localhost, ::1/[::1], or a 127.0.0.0/8 dotted-quad
# IPv4 address with each octet in range (no leading-zero octets). The
# tap launcher's soularr_is_loopback rejects everything else, and the
# unauthenticated WebUI must never be exposed beyond loopback.
soularr_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  localhost | ::1 | "[::1]")
    return 0
    ;;
  *)
    # Anything else falls through to the 127.0.0.0/8 dotted-quad check.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if [[ "$octet" != "0" && "$octet" == 0* ]]; then
        return 1
      fi
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    ((10#${o1} == 127))
    return
  fi
  return 1
}

soularr_port_valid() {
  local port="$1"
  # Bounded decimal only: reject leading zeros, non-digits, and values
  # longer than five digits before arithmetic so Bash cannot treat the
  # value as octal or overflow it.
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  if ((10#$port > 65535)); then
    return 1
  fi
  return 0
}

# Exact version only: "latest" is refused because tap_pkg latest
# resolution cannot read the per-package releases-shaped manifest, and
# the path allowlist matches tap-pkg's own name validation.
soularr_version_valid() {
  local version="$1"
  [[ "$version" != "latest" ]] || return 1
  [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]] || return 1
  [[ "$version" != *".."* ]] || return 1
  return 0
}

if ! soularr_port_valid "$SOULARR_PORT"; then
  msg_error "Invalid SOULARR_PORT value: $SOULARR_PORT (expected 1-65535)"
  exit 1
fi
if ! soularr_host_valid "$SOULARR_HOST"; then
  msg_error "Invalid SOULARR_HOST value: $SOULARR_HOST (expected a loopback address such as 127.0.0.1, localhost, or ::1; the unauthenticated WebUI is loopback-only)"
  exit 1
fi
if ! soularr_version_valid "$SOULARR_VERSION"; then
  msg_error "Invalid SOULARR_VERSION value: $SOULARR_VERSION (expected an exact version such as 1.2.3)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values or
# executing the file, decoding the systemd EnvironmentFile quoting and
# escaping rules so quoted values match what the service receives.
# Callers pass only the fixed non-secret key names below.
soularr_env_value() {
  local key="$1" raw value ch nxt out="" i=0 n=0
  raw="$(sed -n "s/^${key}=//p" "$SOULARR_ENV_FILE" 2>/dev/null | tail -n 1)"
  # systemd discards leading/trailing space/tab/CR outside quotes.
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  case "$raw" in
  "'"*"'")
    value="${raw:1:${#raw}-2}"
    ;;
  '"'*'"')
    value="${raw:1:${#raw}-2}"
    n=${#value}
    while ((i < n)); do
      ch="${value:i:1}"
      if [[ "$ch" == "\\" ]] && ((i + 1 < n)); then
        nxt="${value:i+1:1}"
        case "$nxt" in
        '"' | "\\" | '`' | '$')
          out+="$nxt"
          ;;
        *)
          out+="\\$nxt"
          ;;
        esac
        i=$((i + 2))
      else
        out+="$ch"
        i=$((i + 1))
      fi
    done
    value="$out"
    ;;
  *)
    # Unquoted: backslash escapes the next character; quotes after the
    # first non-whitespace character stay literal.
    value="$raw"
    n=${#value}
    while ((i < n)); do
      ch="${value:i:1}"
      if [[ "$ch" == "\\" ]] && ((i + 1 < n)); then
        out+="${value:i+1:1}"
        i=$((i + 2))
      else
        out+="$ch"
        i=$((i + 1))
      fi
    done
    value="$out"
    ;;
  esac
  printf '%s\n' "$value"
}

# SOULARR_HOST/SOULARR_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
soularr_env_host() {
  local host=""
  if [[ -s "$SOULARR_ENV_FILE" ]]; then
    host="$(soularr_env_value SOULARR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$SOULARR_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

soularr_env_port() {
  local port=""
  if [[ -s "$SOULARR_ENV_FILE" ]]; then
    port="$(soularr_env_value SOULARR_PORT)"
  fi
  if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]]; then
    port="$SOULARR_PORT"
  elif ((10#$port > 65535)); then
    port="$SOULARR_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for the validated loopback bind.
soularr_probe_host() {
  local host="$1"
  case "$host" in
  ::1 | "[::1]")
    printf '%s\n' "[::1]"
    ;;
  localhost | 127.*)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "127.0.0.1"
    ;;
  esac
}

# Bounded WebUI probe: upstream serves the unauthenticated WebUI at /
# with HTTP 200 once Flask/Waitress is listening.
soularr_wait_for_health() {
  local host port deadline code probe_url
  host="$(soularr_probe_host "$(soularr_env_host)")"
  port="$(soularr_env_port)"
  case "$host" in
  "[::1]")
    probe_url="http://[::1]:${port}/"
    ;;
  *)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Seed the service env once. Existing env files are preserved as-is so
# operator edits (host, port, interval, WebUI toggle) survive reinstall
# and updates; the file is mode 0600 and never contains API keys.
soularr_seed_env() {
  mkdir -p "$(dirname "$SOULARR_ENV_FILE")" "$SOULARR_VAR_DIR"
  chmod 700 "$SOULARR_VAR_DIR"
  if [[ -s "$SOULARR_ENV_FILE" ]]; then
    msg_info "Existing ${SOULARR_ENV_FILE} preserved"
  else
    (
      umask 077
      {
        printf '# Soularr service environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Apply edits with: systemctl restart soularr\n'
        printf '# Non-secret daemon settings only. Lidarr/Slskd API keys belong in\n'
        printf '# %s (mode 0600), never in this file.\n' "$SOULARR_CONFIG_FILE"
        printf 'SOULARR_HOST=%s\n' "$SOULARR_HOST"
        printf 'SOULARR_PORT=%s\n' "$SOULARR_PORT"
        printf 'SOULARR_VAR=%s\n' "$SOULARR_VAR_DIR"
        printf 'SCRIPT_INTERVAL=300\n'
        printf 'WEBUI_ENABLED=true\n'
      } >"$SOULARR_ENV_FILE"
    )
    msg_ok "Wrote ${SOULARR_ENV_FILE} (mode 0600)"
  fi
  chmod 600 "$SOULARR_ENV_FILE"
}

# Seed the editable config once from the packaged pristine sample
# (share/soularr/config.ini.sample); never overwrite operator edits and
# never invent API-key placeholders. Mode 0600 because it holds both
# Lidarr and Slskd API keys.
soularr_seed_config() {
  mkdir -p "$(dirname "$SOULARR_CONFIG_FILE")"
  chmod 700 "$(dirname "$SOULARR_CONFIG_FILE")"
  if [[ -s "$SOULARR_CONFIG_FILE" ]]; then
    msg_info "Existing ${SOULARR_CONFIG_FILE} preserved"
  else
    if [[ ! -s "$SOULARR_SAMPLE_CONFIG" ]]; then
      msg_error "Packaged pristine sample not found at ${SOULARR_SAMPLE_CONFIG}; refusing to invent API-key configuration."
      return 1
    fi
    local tmp_config=""
    tmp_config="$(mktemp "${SOULARR_CONFIG_FILE}.tmp.XXXXXX")" || {
      msg_error "Failed to create a temporary file for ${SOULARR_CONFIG_FILE}"
      return 1
    }
    if ! (
      umask 077
      cp "$SOULARR_SAMPLE_CONFIG" "$tmp_config" && chmod 600 "$tmp_config"
    ); then
      rm -f -- "$tmp_config"
      msg_error "Failed to copy the packaged pristine sample to ${SOULARR_CONFIG_FILE}; refusing to leave a partial file."
      return 1
    fi
    if ! mv -f -- "$tmp_config" "$SOULARR_CONFIG_FILE"; then
      rm -f -- "$tmp_config"
      msg_error "Failed to activate seeded ${SOULARR_CONFIG_FILE}; refusing to leave a partial file."
      return 1
    fi
    msg_ok "Seeded ${SOULARR_CONFIG_FILE} (mode 0600) from the packaged sample"
  fi
  chmod 600 "$SOULARR_CONFIG_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
soularr_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$soularr_python_bin" || ! -x "$soularr_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${soularr_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$soularr_python_bin" /usr/local/bin/python3.12
unset soularr_python_bin
soularr_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$soularr_python_minor" != "3.12" ]]; then
  msg_error "Soularr requires CPython 3.12.x (found: ${soularr_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset soularr_python_minor
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"

# The standalone publish job creates per-package rolling/versioned
# releases (soularr-latest / soularr-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag BEFORE sourcing the
# helper: tap-pkg.func initializes an unset TAP_RELEASE_BASE to the
# repository-wide releases/latest/download default. Preserve an operator
# preset. Until the soularr standalone artifact is published this fails
# closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/soularr-latest"
  export TAP_RELEASE_BASE
fi
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

msg_info "Installing Soularr from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"1.2.3":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with the tap
# formula. The tap formula currently notes no standalone .tar.zst is
# published yet (Python runtime relocation deferred).
if ! tap_pkg_install soularr "$SOULARR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of soularr failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=soularr; the tap formula notes Python runtime relocation is still deferred); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/soularr/current/bin/soularr ]]; then
  msg_error "Tap package activated but /opt/soularr/current/bin/soularr is missing or not executable."
  exit 1
fi
ln -sf /opt/soularr/current/bin/soularr /usr/local/bin/soularr
msg_ok "Installed Soularr from the tap ($(soularr --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Soularr service environment and configuration"
soularr_seed_env
if ! soularr_seed_config; then
  exit 1
fi
msg_ok "Seeded Soularr runtime files (env and config are mode 0600, outside the versioned keg)"

msg_info "Creating Service"
# Deliberately no API keys in the unit or env file: Lidarr/Slskd keys
# live only in config.ini under SOULARR_VAR (mode 0600), read by the
# launcher from its working directory/var dir. EnvironmentFile carries
# only non-secret daemon settings and is operator-editable.
cat <<EOF >/etc/systemd/system/soularr.service
[Unit]
Description=Soularr Lidarr-to-Soulseek worker and WebUI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${SOULARR_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/soularr
WorkingDirectory=${SOULARR_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q soularr
systemctl restart soularr
msg_ok "Created Service"

msg_info "Waiting for Soularr WebUI probe"
if ! soularr_wait_for_health; then
  msg_error "Soularr did not pass the WebUI probe within 180 seconds on $(soularr_env_host):$(soularr_env_port). Check: journalctl -u soularr"
  exit 1
fi
msg_ok "Soularr WebUI probe passed"

msg_info "Note: Soularr binds loopback ($(soularr_env_host):$(soularr_env_port)) in plain HTTP by default (the tap launcher accepts loopback hosts only; the WebUI has no authentication and can read/rewrite config.ini and delete failed-import folders). Front it with your own authenticated TLS reverse proxy for remote access; never expose it raw."
msg_info "Note: edit ${SOULARR_CONFIG_FILE} (mode 0600) to replace both placeholder Lidarr/Slskd API keys and set host_url/download_dir for Lidarr and Slskd; all three must share the same Slskd download directory. Then restart: systemctl restart soularr."
msg_info "Note: Lidarr and Slskd are external services and are not bundled. The standalone soularr .tar.zst package is not published yet (tap formula: Python runtime relocation deferred); install and update fail closed until the homebrew-tap soularr-latest release exists."

motd_ssh
customize
cleanup_lxc
