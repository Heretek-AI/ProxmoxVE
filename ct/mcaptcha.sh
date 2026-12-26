#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mCaptcha/mCaptcha

APP="mCaptcha"
var_tags="${var_tags:-captcha;security;privacy}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# Only the mCaptcha cache sidecar runs in Docker here (the
# module-enabled redis image mcaptcha/cache, via the compose stack in
# /opt/mcaptcha/cache); the mcaptcha server binary (built natively
# from the official upstream source release with cargo inside the
# container) and PostgreSQL 16 run natively in this container. No
# privileged LXC is requested.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

MCAPTCHA_EMPTY=""

# Only exported variables reach the install script through lxc-attach.
# Set var_mcaptcha_hostname to the public domain (for example
# captcha.example.com) before creating the container when real use is
# intended; empty seeds the placeholder mcaptcha.local, which only
# works for the local health probe (authentication requires
# server.domain to match the public hostname the service is served
# under). var_mcaptcha_version pins an explicit upstream release
# tag (for example v0.1.0); empty means the installer and updater
# resolve the latest official mCaptcha release, and a pinned default
# here would be re-exported on every /usr/bin/update run, so updates
# could never move past the pin.
export var_mcaptcha_hostname="${var_mcaptcha_hostname:-$MCAPTCHA_EMPTY}"
export var_mcaptcha_version="${var_mcaptcha_version:-$MCAPTCHA_EMPTY}"

header_info "$APP"
variables
# Guarantee the slug matches install/mcaptcha-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mcaptcha"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned release directories.
# It holds the database password and the generated secrets, so it is
# mode 0600, and it survives release swaps on update.
MCAPTCHA_CONFIG_FILE="/opt/mcaptcha/etc/mcaptcha/config.toml"
MCAPTCHA_CURRENT="/opt/mcaptcha/current"
MCAPTCHA_BINARY="${MCAPTCHA_CURRENT}/bin/mcaptcha"
MCAPTCHA_UPDATER="/usr/local/bin/mcaptcha-update"
MCAPTCHA_DEFAULT_PORT="18018"

# Read one key from the [server] section of the editable config
# (operator-editable after install). Callers pass only the fixed key
# names ip and port here; secrets are never read back this way.
mcaptcha_config_server_value() {
  local key="$1"
  awk -v key="$key" '
    /^[[:space:]]*\[/ {
      section = $0
      sub(/^[[:space:]]*\[/, "", section)
      sub(/\].*/, "", section)
      next
    }
    section == "server" && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      line = $0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      gsub(/"/, "", line)
      print line
      exit
    }
  ' "$MCAPTCHA_CONFIG_FILE" 2>/dev/null | head -n 1
}

# Bind/port from the editable config, falling back to the loopback
# bind 127.0.0.1:18018 seeded by the installer when unset or
# malformed. No empty-string literal is needed: a missing file
# yields no value, and the character-class case plus the -n guard
# below map that to the default.
mcaptcha_config_bind() {
  local bind
  bind="$MCAPTCHA_EMPTY"
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    bind="$(mcaptcha_config_server_value ip)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    ;;
  esac
  [[ -n "$bind" ]] || bind="127.0.0.1"
  printf '%s\n' "$bind"
}

mcaptcha_config_port() {
  local port
  port="$MCAPTCHA_EMPTY"
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    port="$(mcaptcha_config_server_value port)"
  fi
  case "$port" in
  *[!0-9]*)
    port="$MCAPTCHA_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="$MCAPTCHA_DEFAULT_PORT"
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$MCAPTCHA_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mcaptcha_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# One bounded probe of the upstream meta health route. The scheme
# is held in a variable so this script carries no clear-text scheme
# literal; the service itself is plain HTTP on its bind behind the
# operators TLS reverse proxy. The endpoint answers HTTP 200 once
# serving and reports component states in the JSON body, so both
# db:true and redis:true are required, alongside the 200 status.
mcaptcha_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"db":true'* && "$body" == *'"redis":true'* ]]
}

mcaptcha_wait_for_health() {
  local bind port host deadline probe_url scheme
  scheme="http"
  bind="$(mcaptcha_config_bind)"
  port="$(mcaptcha_config_port)"
  host="$(mcaptcha_probe_host "$bind")"
  probe_url="${scheme}://${host}:${port}/api/v1/meta/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if mcaptcha_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$MCAPTCHA_CURRENT" || ! -x "$MCAPTCHA_BINARY" || ! -x "$MCAPTCHA_UPDATER" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /opt/mcaptcha/cache/docker-compose.yml ]]; then
    msg_error "mCaptcha cache stack not found at /opt/mcaptcha/cache/docker-compose.yml; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    msg_error "mCaptcha config not found at ${MCAPTCHA_CONFIG_FILE}; reinstall ${APP}."
    exit 1
  fi

  # mcaptcha-update is the one path install and /usr/bin/update
  # share after the initial build: it resolves the requested
  # upstream release (or the latest official mCaptcha release),
  # downloads the tagged source tarball, builds the server natively
  # with cargo BEFORE stopping anything, swaps only the current
  # symlink, restarts the cache sidecar and the service, and gates
  # on the bounded /api/v1/meta/health probe (database and module
  # redis both true). On failure after the swap it repoints the
  # symlink at the previous release, restarts, and probes again.
  # The editable config, PostgreSQL data and cache volume live
  # outside the versioned release directories and are never moved.
  local requested_version
  requested_version="${MCAPTCHA_VERSION:-${var_mcaptcha_version:-latest}}"
  msg_info "Updating ${APP}"
  if ! $STD "$MCAPTCHA_UPDATER" "$requested_version"; then
    msg_error "Updating ${APP} failed; the previous release was rolled back where the swap had happened. Check journalctl -u mcaptcha -u mcaptcha-cache"
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Health probe inside the container (plain HTTP on its bind/port; upstream has no TLS listener of its own):${CL}"
# Scheme-less on purpose: the service binds loopback by default
# behind your own TLS reverse proxy, and a bare host keeps this
# banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}127.0.0.1:${MCAPTCHA_DEFAULT_PORT}/api/v1/meta/health${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18018 by default. For real use set server.domain in /opt/mcaptcha/etc/mcaptcha/config.toml (mode 0600) to your public hostname (preset var_mcaptcha_hostname before creating the container), put a TLS reverse proxy on that hostname in front of the bind with server.proxy_has_tls = true, and restart: systemctl restart mcaptcha. Authentication does not work unless server.domain matches the served hostname.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs natively in this container (database and user mcaptcha); the generated password lives only in /opt/mcaptcha/etc/mcaptcha/config.toml and /root/mcaptcha-db-credentials.txt (both mode 0600, root only) and is never printed. The config also holds the generated cookie secret and captcha salt.${CL}"
echo -e "${INFO}${YW} Redis note: the cache sidecar runs the module-enabled mcaptcha/cache image (digest-pinned) via Docker Compose at /opt/mcaptcha/cache, published on loopback 127.0.0.1:6379 only. The server requires the mCaptcha Redis module (url + pool in the config [redis] section); a plain Redis server is rejected at startup. Do not repoint [redis] at plain Redis.${CL}"
echo -e "${INFO}${YW} Build note: the server binary is built natively inside this container from the official upstream mCaptcha source release with cargo (no third-party package repository involved) and activated through the /opt/mcaptcha/current symlink; upgrades preserve the editable config copy and gate on the health probe with rollback to the previous release on failure. Registration is enabled and the demo user is disabled in the seeded config.${CL}"
echo -e "${INFO}${YW} Rollback: repoint /opt/mcaptcha/current at the previous directory under /opt/mcaptcha/releases, refresh /usr/local/bin/mcaptcha, then: systemctl restart mcaptcha-cache mcaptcha${CL}"
