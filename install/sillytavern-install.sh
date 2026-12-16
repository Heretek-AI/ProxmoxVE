#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SillyTavern/SillyTavern

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# SillyTavern settings. All values can be preset for unattended installs.
#   SILLYTAVERN_VERSION  Tap package version (default: 1.19.1, matching
#                        homebrew-tap Formula/sillytavern.rb and
#                        pkg/packages.json; the per-package release tag
#                        is sillytavern-latest with a releases-shaped
#                        manifest, so the exact version is pinned below
#                        and tap_pkg_update latest fails closed).
#   SILLYTAVERN_HOST     IPv4 listen address written to the seeded
#                        config as listenAddress.ipv4 (default:
#                        var_sillytavern_host from ct/sillytavern.sh,
#                        else 127.0.0.1, the tap formula loopback bind;
#                        "localhost" normalizes to 127.0.0.1. The
#                        template keeps listen: true so upstream's
#                        basic-auth middleware stays active.)
#   SILLYTAVERN_PORT     Listen port (default: var_sillytavern_port
#                        from the ct script, else 18134, the tap
#                        registry port; upstream Docker default 8000)
#   TAP_ARCH             Tap package arch (default: linux-x86_64, the
#                        only arch the standalone pipeline publishes
#                        for this package)
#   TAP_RELEASE_BASE     Tap release base override (default: the
#                        per-package sillytavern-latest rolling release)
# The tap package is a pure-JS Node app tree plus a self-locating shell
# launcher. Node 24 is provisioned below via setup_nodejs; the launcher
# enforces major 24. No database or external service is required:
# config lives at /opt/sillytavern/config/config.yaml (mode 0600,
# outside the versioned tap keg) and data/backups/extensions under
# /opt/sillytavern/var (mode 0700). The installer generates one 64-hex
# basic-auth password for user admin once into the config and never
# regenerates it over an existing file; values are never printed. LLM
# backends and API keys are configured in the web UI, never bundled.
SILLYTAVERN_VERSION="${SILLYTAVERN_VERSION:-1.19.1}"
SILLYTAVERN_HOST="${SILLYTAVERN_HOST:-${var_sillytavern_host:-127.0.0.1}}"
SILLYTAVERN_PORT="${SILLYTAVERN_PORT:-${var_sillytavern_port:-18134}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
readonly SILLYTAVERN_DEFAULT_HOST="127.0.0.1"
readonly SILLYTAVERN_DEFAULT_PORT="18134"
readonly SILLYTAVERN_ROOT="/opt/sillytavern"
SILLYTAVERN_CONFIG_FILE="${SILLYTAVERN_ROOT}/config/config.yaml"
SILLYTAVERN_ENV_FILE="${SILLYTAVERN_ROOT}/sillytavern.env"
SILLYTAVERN_VAR_DIR="${SILLYTAVERN_ROOT}/var"
SILLYTAVERN_DATA_DIR="${SILLYTAVERN_VAR_DIR}/data"
SILLYTAVERN_CREDS_FILE="/root/sillytavern-credentials.txt"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the config file.
sillytavern_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  127.0.0.1 | 0.0.0.0 | localhost)
    return 0
    ;;
  *)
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

sillytavern_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! sillytavern_port_valid SILLYTAVERN_PORT "$SILLYTAVERN_PORT"; then
  exit 1
fi
if ! sillytavern_host_valid "$SILLYTAVERN_HOST"; then
  msg_error "Invalid SILLYTAVERN_HOST value: $SILLYTAVERN_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$SILLYTAVERN_VERSION" == "latest" || ! "$SILLYTAVERN_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$SILLYTAVERN_VERSION" == *".."* ]]; then
  msg_error "Invalid SILLYTAVERN_VERSION value: $SILLYTAVERN_VERSION (expected an exact version such as 1.19.1)"
  exit 1
fi

# Read one KEY or quoted YAML scalar from the editable config without
# printing secrets to the terminal. Callers pass only the fixed keys
# below; the password is never echoed by the installer.
sillytavern_config_bind() {
  local bind=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    bind="$(sed -n 's/^  ipv4:[[:space:]]*//p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
    bind="${bind%\"}"
    bind="${bind#\"}"
    bind="${bind%\'}"
    bind="${bind#\'}"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*)
    bind="$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$bind"
}

sillytavern_config_port() {
  local port=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$SILLYTAVERN_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$SILLYTAVERN_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

sillytavern_config_username() {
  local user=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    user="$(sed -n 's/^  username:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$user" in
  '' | *[!A-Za-z0-9._-]*)
    user="admin"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$user"
}

sillytavern_config_password() {
  local pass=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    pass="$(sed -n 's/^  password:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  printf '%s\n' "$pass"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
sillytavern_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream /version route. Upstream enables
# its basic-auth middleware only while listen: true, and every route
# (including /version) sits behind it, so the probe authenticates with
# the config's basicAuthUser credentials passed to curl through stdin
# config (-K -), never on the command line or in the journal. The
# response must be HTTP 200 with the pkgVersion JSON key.
sillytavern_health_once() {
  local probe_url="$1" user pass result code body
  user="$(sillytavern_config_username)"
  pass="$(sillytavern_config_password)"
  if [[ -z "$pass" ]]; then
    return 1
  fi
  case "${user}${pass}" in
  *\"* | *\\* | *$'\n'*)
    return 1
    ;;
  *)
    ;;
  esac
  result="$(printf 'user = "%s:%s"\n' "$user" "$pass" | curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -K - -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${result##*$'\n'}"
  body="${result%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"pkgVersion"'* ]]
}

sillytavern_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(sillytavern_probe_host "$(sillytavern_config_bind)")"
  port="$(sillytavern_config_port)"
  probe_url="http://${probe_host}:${port}/version"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if sillytavern_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Render the seed template into a mode-0600 config at $2, substituting
# the validated bind/port and generated password. Values reaching sed
# are validated or hex, so none can contain the | delimiter or sed
# metacharacters; every marker is checked gone before the file is
# installed. The caller must only invoke this when $2 does not exist.
sillytavern_render_config() {
  local template="$1" out="$2" bind="$3" port="$4" password="$5"
  local bind_value="$bind" tmp
  case "$bind_value" in
  localhost)
    bind_value="$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    ;;
  esac
  umask 077
  tmp="$(mktemp "${out}.tmp.XXXXXX")"
  if ! cp -- "$template" "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! sed -i \
    -e "s|__SILLYTAVERN_BIND__|${bind_value}|g" \
    -e "s|__SILLYTAVERN_PORT__|${port}|g" \
    -e "s|__SILLYTAVERN_PASSWORD__|${password}|g" \
    "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if grep -q '__SILLYTAVERN_' "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod 600 "$tmp"
  if ! mv -n -- "$tmp" "$out"; then
    rm -f -- "$tmp"
    return 1
  fi
  if [[ -e "$tmp" || -L "$tmp" ]]; then
    rm -f -- "$tmp"
    return 1
  fi
  return 0
}

# Seed the editable config once; never overwrite an existing file, so
# the generated basic-auth password and operator edits persist across
# reinstalls and tap updates.
sillytavern_seed_config() {
  local config_dir sample password
  config_dir="$(dirname -- "$SILLYTAVERN_CONFIG_FILE")"
  mkdir -p -- "$config_dir"
  chmod 700 "$config_dir"
  if [[ -e "$SILLYTAVERN_CONFIG_FILE" || -L "$SILLYTAVERN_CONFIG_FILE" ]]; then
    msg_info "Existing ${SILLYTAVERN_CONFIG_FILE} preserved; basic-auth password not regenerated"
    chmod 600 "$SILLYTAVERN_CONFIG_FILE" 2>/dev/null || true
    return 0
  fi
  sample="${SILLYTAVERN_ROOT}/current/share/sillytavern/config.yaml"
  if [[ ! -f "$sample" ]]; then
    msg_error "SillyTavern seed template missing at ${sample}; the tap package did not stage it."
    return 1
  fi
  password="$(openssl rand -hex 32)"
  if [[ ${#password} -ne 64 ]]; then
    msg_error "Failed to generate the SillyTavern basic-auth password"
    return 1
  fi
  if ! sillytavern_render_config "$sample" "$SILLYTAVERN_CONFIG_FILE" "$SILLYTAVERN_HOST" "$SILLYTAVERN_PORT" "$password"; then
    unset password
    msg_error "Failed to render ${SILLYTAVERN_CONFIG_FILE} from ${sample}"
    return 1
  fi
  unset password
  msg_ok "Seeded ${SILLYTAVERN_CONFIG_FILE} (mode 0600, generated basic-auth password for admin, never printed)"
}

# Stable launcher environment file (systemd EnvironmentFile). It holds
# only paths and NODE_ENV; the generated password stays in the mode-0600
# YAML config. Existing files are preserved.
sillytavern_seed_env_file() {
  if [[ -e "$SILLYTAVERN_ENV_FILE" || -L "$SILLYTAVERN_ENV_FILE" ]]; then
    msg_info "Existing ${SILLYTAVERN_ENV_FILE} preserved"
  else
    (
      umask 077
      {
        printf '# SillyTavern launcher environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Paths live outside the versioned tap keg; apply edits with: systemctl restart sillytavern\n'
        printf 'SILLYTAVERN_VAR=%s\n' "$SILLYTAVERN_VAR_DIR"
        printf 'SILLYTAVERN_CONFIG=%s\n' "$SILLYTAVERN_CONFIG_FILE"
        printf 'SILLYTAVERN_DATA=%s\n' "$SILLYTAVERN_DATA_DIR"
        printf 'NODE_ENV=production\n'
      } >"$SILLYTAVERN_ENV_FILE"
    )
    msg_ok "Wrote ${SILLYTAVERN_ENV_FILE} (mode 0600)"
  fi
  chmod 600 "$SILLYTAVERN_ENV_FILE"
}

# Operator copy of the generated credentials for root access inside
# the container (never printed to the terminal or journal). Written
# once; an existing copy is preserved.
sillytavern_write_credentials() {
  local user pass
  if [[ ! -e "$SILLYTAVERN_CREDS_FILE" && ! -L "$SILLYTAVERN_CREDS_FILE" ]]; then
    user="$(sillytavern_config_username)"
    pass="$(sillytavern_config_password)"
    if [[ -n "$pass" ]]; then
      (
        umask 077
        {
          printf '# SillyTavern operator credentials (generated at install time, mode 0600).\n'
          printf '# Keep this file private: anyone who can read it can access this instance.\n'
          printf '# The same values live in %s (mode 0600).\n' "$SILLYTAVERN_CONFIG_FILE"
          printf 'username=%s\n' "$user"
          printf 'password=%s\n' "$pass"
        } >"$SILLYTAVERN_CREDS_FILE"
      )
      msg_ok "Wrote operator credentials to ${SILLYTAVERN_CREDS_FILE} (mode 0600, never printed)"
    fi
    unset pass
  fi
  chmod 600 "$SILLYTAVERN_CREDS_FILE" 2>/dev/null || true
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "$node_major" != "24" ]]; then
  msg_error "SillyTavern requires Node 24.x (found: ${node_major:-none}); refusing to enable a service the packaged build targets."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (sillytavern-latest / sillytavern-<version>), so point
# tap-pkg at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# sillytavern standalone artifact is published this fails closed.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/sillytavern-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing SillyTavern from the homebrew-tap standalone release"
# The version is pinned deliberately: tap_pkg_install's "latest"
# resolution reads a top-level packages/artifacts manifest array, while
# the per-package tap release ships a releases-shaped manifest, so
# resolving latest fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install sillytavern "$SILLYTAVERN_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of sillytavern failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=sillytavern); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x "${SILLYTAVERN_ROOT}/current/bin/sillytavern" ]]; then
  msg_error "Tap package activated but ${SILLYTAVERN_ROOT}/current/bin/sillytavern is missing or not executable."
  exit 1
fi
ln -sf "${SILLYTAVERN_ROOT}/current/bin/sillytavern" /usr/local/bin/sillytavern
msg_ok "Installed SillyTavern from the tap ($(sillytavern --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its Node runtime path. In the standalone package
# that is relocated to "node" from PATH; an absolute path that does not
# exist here means the package was not relocated for standalone hosts.
# Fail closed instead of writing a service that cannot start.
sillytavern_launcher_node="$(sed -n 's/^SILLYTAVERN_NODE="\(.*\)"$/\1/p' "$(readlink -f "${SILLYTAVERN_ROOT}/current/bin/sillytavern")" | head -n 1)"
case "$sillytavern_launcher_node" in
/*)
  if [[ ! -x "$sillytavern_launcher_node" ]]; then
    msg_error "SillyTavern launcher points at nonexistent Node runtime ${sillytavern_launcher_node}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
node)
  if ! command -v node >/dev/null 2>&1; then
    msg_error "SillyTavern launcher Node runtime 'node' is not on PATH."
    exit 1
  fi
  ;;
"")
  msg_error "SillyTavern launcher is missing SILLYTAVERN_NODE; refusing to enable a dead service."
  exit 1
  ;;
*)
  if ! command -v "$sillytavern_launcher_node" >/dev/null 2>&1; then
    msg_error "SillyTavern launcher Node runtime '${sillytavern_launcher_node}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset sillytavern_launcher_node

msg_info "Creating SillyTavern state directories"
mkdir -p "$SILLYTAVERN_VAR_DIR" "$SILLYTAVERN_DATA_DIR" \
  "$SILLYTAVERN_VAR_DIR/backups" "$SILLYTAVERN_VAR_DIR/extensions/third-party"
chmod 700 "$SILLYTAVERN_VAR_DIR" "$SILLYTAVERN_DATA_DIR" \
  "$SILLYTAVERN_VAR_DIR/backups" "$SILLYTAVERN_VAR_DIR/extensions" \
  "$SILLYTAVERN_VAR_DIR/extensions/third-party"
msg_ok "Created SillyTavern state directories (mode 0700)"

msg_info "Seeding SillyTavern configuration and launcher environment"
if ! sillytavern_seed_config; then
  exit 1
fi
sillytavern_seed_env_file
sillytavern_write_credentials

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/sillytavern.service
[Unit]
Description=SillyTavern LLM roleplay web UI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${SILLYTAVERN_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/sillytavern
WorkingDirectory=${SILLYTAVERN_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q sillytavern
systemctl restart sillytavern
msg_ok "Created Service"

msg_info "Waiting for SillyTavern health probe"
if ! sillytavern_wait_for_health; then
  msg_error "SillyTavern did not pass the /version probe within 180 seconds on $(sillytavern_probe_host "$(sillytavern_config_bind)"):$(sillytavern_config_port). Check: journalctl -u sillytavern"
  exit 1
fi
msg_ok "SillyTavern health probe passed"

case "$(sillytavern_config_bind)" in
127.* | localhost)
  msg_info "Note: SillyTavern binds loopback ($(sillytavern_config_bind):$(sillytavern_config_port)) in plain HTTP with basic auth enabled. For LAN or public use, edit listenAddress.ipv4/port in ${SILLYTAVERN_CONFIG_FILE} (or preset var_sillytavern_host/var_sillytavern_port before creating the container), put a TLS reverse proxy in front, and restart: systemctl restart sillytavern."
  ;;
*)
  msg_info "Warning: SillyTavern binds $(sillytavern_config_bind):$(sillytavern_config_port) in plain HTTP (no TLS listener is enabled). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: LLM backends (OpenRouter, Ollama, OpenAI, Anthropic, and others) and their API keys are configured in the SillyTavern web UI and are not bundled. The generated basic-auth credentials are in ${SILLYTAVERN_CONFIG_FILE} (mode 0600) and ${SILLYTAVERN_CREDS_FILE} (root only); they are never printed by the installer and are preserved across updates."
msg_info "Note: the standalone release ships a releases-shaped manifest, so /usr/bin/update pins the exact tap version ${SILLYTAVERN_VERSION} and fails closed for latest; bump the pin in this installer when homebrew-tap publishes a newer version. Data, backups, global extensions, the config, and the env file live outside the versioned tap keg."

motd_ssh
customize
cleanup_lxc
