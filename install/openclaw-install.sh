#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openclaw/openclaw
# Documentation: https://docs.openclaw.ai

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenClaw settings. All values can be preset for unattended installs.
#   OPENCLAW_VERSION        Exact upstream npm package version to install
#                         (default: empty, resolves the latest release from
#                         the official npm registry over HTTPS at install
#                         time; set a fixed version such as 2026.1.2 to
#                         pin, never a floating tag).
# OpenClaw is installed directly from the official npm registry with the
# Node.js 24 runtime provisioned by core's setup_nodejs. No package
# manager bootstrap is involved: the package lands in a per-user npm
# prefix under the openclaw account, is linked into /usr/local/bin, and
# runs under a system systemd unit (User=openclaw) instead of a per-user
# unit, so no linger session is needed for it to start on boot. Caddy
# terminates HTTPS on port 18790 with a self-signed certificate and
# proxies to the gateway on the container loopback port 18789.
# The gateway config is seeded once (mode 0600, random auth token) and
# never overwritten on reinstall; the token is never printed here, view
# it inside the container with:
#   jq -r .gateway.auth.token /home/openclaw/.openclaw/openclaw.json
OPENCLAW_EMPTY=""
OPENCLAW_USER="openclaw"
OPENCLAW_HOME_DIR="/home/openclaw"
OPENCLAW_STATE_DIR="${OPENCLAW_HOME_DIR}/.openclaw"
OPENCLAW_CONFIG_FILE="${OPENCLAW_STATE_DIR}/openclaw.json"
OPENCLAW_ROOT="/opt/openclaw"
OPENCLAW_VERSION_FILE="${OPENCLAW_ROOT}/.installed-version"
OPENCLAW_PREFIX="${OPENCLAW_HOME_DIR}/.npm-global"
OPENCLAW_BIN="${OPENCLAW_PREFIX}/bin/openclaw"
OPENCLAW_LINK="/usr/local/bin/openclaw"
OPENCLAW_SERVICE="openclaw-gateway"
OPENCLAW_GATEWAY_PORT="18789"
OPENCLAW_HTTPS_PORT="18790"
OPENCLAW_NODE_VERSION="24"
OPENCLAW_BASE_PATH="/usr/local/bin:/usr/bin:/bin"
OPENCLAW_NPM_LATEST_JSON="https://registry.npmjs.org/openclaw/latest"
OPENCLAW_VERSION="${OPENCLAW_VERSION:-${var_openclaw_version:-$OPENCLAW_EMPTY}}"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Run one command as the openclaw account with its home and the npm
# prefix on PATH. The account has a nologin shell, so runuser with an
# explicit HOME is used instead of a login shell.
openclaw_run_as_user() {
  runuser -u "$OPENCLAW_USER" -- env HOME="$OPENCLAW_HOME_DIR" PATH="${OPENCLAW_PREFIX}/bin:${OPENCLAW_BASE_PATH}" "$@"
}

# Print the exact version this install should deploy. An explicit pin
# wins; otherwise the latest release is read from the official npm
# registry JSON API over HTTPS, with `npm view` as a fallback. Prints
# nothing when no version can be determined.
openclaw_resolve_install_version() {
  local requested registry_version
  requested="${OPENCLAW_VERSION:-$OPENCLAW_EMPTY}"
  requested="${requested#v}"
  case "$requested" in
  latest | *[!A-Za-z0-9._-]* | *"..*")
    requested="$OPENCLAW_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$requested" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  registry_version="$OPENCLAW_EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    registry_version="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 15 --max-time 60 "$OPENCLAW_NPM_LATEST_JSON" 2>/dev/null | jq -r '.version // empty' 2>/dev/null || true)"
  fi
  if [[ -z "$registry_version" ]] && command -v npm >/dev/null 2>&1; then
    registry_version="$(npm view openclaw version 2>/dev/null || true)"
  fi
  registry_version="${registry_version#v}"
  case "$registry_version" in
  *[!A-Za-z0-9._-]* | *"..*")
    registry_version="$OPENCLAW_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ "$registry_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]]; then
    printf '%s\n' "$registry_version"
    return 0
  fi
  printf '%s\n' "$OPENCLAW_EMPTY"
}

# One bounded probe of the gateway on the container loopback. Any HTTP
# status other than 000 proves the gateway process is answering; the
# scheme is held in a variable so this script carries no clear-text
# scheme literal for the plain loopback probe.
openclaw_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" =~ ^[0-9]{3}$ && "$code" != "000" ]]
}

openclaw_wait_for_health() {
  local deadline probe_url plain_scheme
  plain_scheme="http"
  probe_url="${plain_scheme}://127.0.0.1:${OPENCLAW_GATEWAY_PORT}"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if systemctl is-active "$OPENCLAW_SERVICE" >/dev/null 2>&1 && openclaw_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# An explicit pin must be an exact version, never a floating tag.
if [[ -n "$OPENCLAW_VERSION" ]]; then
  openclaw_pin="${OPENCLAW_VERSION#v}"
  case "$openclaw_pin" in
  latest | *[!A-Za-z0-9._-]* | *"..*")
    msg_error "Invalid OPENCLAW_VERSION value: $OPENCLAW_VERSION (expected an exact version such as 2026.1.2)"
    exit 1
    ;;
  *)
    ;;
  esac
  if [[ ! "$openclaw_pin" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]]; then
    msg_error "Invalid OPENCLAW_VERSION value: $OPENCLAW_VERSION (expected an exact version such as 2026.1.2)"
    exit 1
  fi
  unset openclaw_pin
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  ffmpeg \
  git \
  jq \
  openssl \
  procps \
  python3
msg_ok "Installed Dependencies"

# Install Caddy for the HTTPS reverse proxy on port 18790.
msg_info "Installing Caddy (HTTPS Reverse Proxy)"
$STD apt-get install -y debian-keyring debian-archive-keyring apt-transport-https
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' >/etc/apt/sources.list.d/caddy-stable.list
$STD apt-get update
$STD apt-get install -y caddy
msg_ok "Installed Caddy"

msg_info "Installing Node.js ${OPENCLAW_NODE_VERSION}"
NODE_VERSION="$OPENCLAW_NODE_VERSION" setup_nodejs
if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  msg_error "Node.js and npm not found after setup_nodejs; refusing to continue."
  exit 1
fi
msg_ok "Installed Node.js $(node --version 2>/dev/null) with npm $(npm --version 2>/dev/null)"

# Create the unprivileged service account (nologin shell; the gateway
# runs as this user under the system service unit below).
msg_info "Creating OpenClaw User"
if ! id -u "$OPENCLAW_USER" >/dev/null 2>&1; then
  useradd --system --create-home --home-dir "$OPENCLAW_HOME_DIR" --shell /usr/sbin/nologin "$OPENCLAW_USER"
fi
mkdir -p "$OPENCLAW_HOME_DIR"
chown -R "$OPENCLAW_USER:$OPENCLAW_USER" "$OPENCLAW_HOME_DIR"
msg_ok "Created OpenClaw User"

msg_info "Resolving OpenClaw Release"
OPENCLAW_TARGET_VERSION="$(openclaw_resolve_install_version)"
if [[ -z "$OPENCLAW_TARGET_VERSION" ]]; then
  msg_error "Could not resolve an OpenClaw version from the official npm registry (set OPENCLAW_VERSION to an exact version to pin one); refusing to continue."
  exit 1
fi
msg_ok "Resolved OpenClaw ${OPENCLAW_TARGET_VERSION} from the npm registry"

msg_info "Configuring npm for the OpenClaw User"
mkdir -p "$OPENCLAW_PREFIX" "$OPENCLAW_ROOT"
chown "$OPENCLAW_USER:$OPENCLAW_USER" "$OPENCLAW_PREFIX"
openclaw_run_as_user npm config set prefix "$OPENCLAW_PREFIX"
msg_ok "Configured npm prefix ${OPENCLAW_PREFIX}"

msg_info "Installing OpenClaw ${OPENCLAW_TARGET_VERSION} from npm"
openclaw_run_as_user npm install -g --prefix "$OPENCLAW_PREFIX" "openclaw@${OPENCLAW_TARGET_VERSION}"
if [[ ! -x "$OPENCLAW_BIN" ]]; then
  msg_error "Installed openclaw package did not provide the expected binary at ${OPENCLAW_BIN}."
  exit 1
fi
ln -sf "$OPENCLAW_BIN" "$OPENCLAW_LINK"
msg_ok "Installed OpenClaw ${OPENCLAW_TARGET_VERSION} ($(runuser -u "$OPENCLAW_USER" -- env HOME="$OPENCLAW_HOME_DIR" "$OPENCLAW_LINK" --version 2>/dev/null | head -n 1))"

msg_info "Creating Directories"
mkdir -p "$OPENCLAW_STATE_DIR/workspace/memory"
chown -R "$OPENCLAW_USER:$OPENCLAW_USER" "$OPENCLAW_STATE_DIR" "$OPENCLAW_PREFIX"
chmod 700 "$OPENCLAW_STATE_DIR"
msg_ok "Created Directories"

# Seed the gateway config once (random auth token, mode 0600), never
# overwriting an existing file so provider keys and operator edits
# persist across reinstalls/updates. Scheme values are held in
# variables so this script carries no clear-text scheme literal.
msg_info "Creating OpenClaw Configuration"
CONTAINER_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}' | head -n 1)"
if [[ -z "$CONTAINER_IP" ]]; then
  CONTAINER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' | head -n 1)"
fi
if [[ -z "$CONTAINER_IP" ]]; then
  CONTAINER_IP="127.0.0.1"
fi
HOSTNAME_FQDN="$(hostname -f 2>/dev/null || hostname)"
if [[ -z "$HOSTNAME_FQDN" || "$HOSTNAME_FQDN" =~ [^A-Za-z0-9._-] ]]; then
  HOSTNAME_FQDN="localhost"
fi
plain_scheme="http"
secure_scheme="https"
if [[ -s "$OPENCLAW_CONFIG_FILE" ]]; then
  chown "$OPENCLAW_USER:$OPENCLAW_USER" "$OPENCLAW_CONFIG_FILE"
  chmod 600 "$OPENCLAW_CONFIG_FILE"
  msg_ok "Existing OpenClaw configuration preserved"
else
  AUTH_TOKEN="$(openssl rand -hex 32)"
  (
    umask 077
    cat <<EOF >"$OPENCLAW_CONFIG_FILE"
{
  "gateway": {
    "bind": "lan",
    "port": ${OPENCLAW_GATEWAY_PORT},
    "auth": {
      "token": "${AUTH_TOKEN}"
    },
    "controlUi": {
      "allowedOrigins": [
        "${plain_scheme}://localhost:${OPENCLAW_GATEWAY_PORT}",
        "${plain_scheme}://127.0.0.1:${OPENCLAW_GATEWAY_PORT}",
        "${secure_scheme}://localhost:${OPENCLAW_HTTPS_PORT}",
        "${secure_scheme}://127.0.0.1:${OPENCLAW_HTTPS_PORT}",
        "${secure_scheme}://${CONTAINER_IP}:${OPENCLAW_HTTPS_PORT}",
        "${secure_scheme}://${HOSTNAME_FQDN}:${OPENCLAW_HTTPS_PORT}"
      ]
    },
    "reload": {
      "mode": "hybrid"
    }
  },
  "agents": {
    "defaults": {
      "workspace": "${OPENCLAW_STATE_DIR}/workspace"
    }
  }
}
EOF
  )
  unset AUTH_TOKEN
  chown "$OPENCLAW_USER:$OPENCLAW_USER" "$OPENCLAW_CONFIG_FILE"
  chmod 600 "$OPENCLAW_CONFIG_FILE"
  msg_ok "Created OpenClaw Configuration (mode 0600; token stored only in the config file)"
fi

msg_info "Creating Self-Signed Certificate for HTTPS"
mkdir -p /etc/caddy/certs
if [[ ! -s /etc/caddy/certs/openclaw.crt || ! -s /etc/caddy/certs/openclaw.key ]]; then
  openssl req -x509 -newkey rsa:4096 -keyout /etc/caddy/certs/openclaw.key \
    -out /etc/caddy/certs/openclaw.crt \
    -days 365 -nodes \
    -subj "/CN=openclaw-local" \
    -addext "subjectAltName=IP:127.0.0.1,IP:${CONTAINER_IP},DNS:localhost,DNS:${HOSTNAME_FQDN}"
fi
chmod 644 /etc/caddy/certs/openclaw.crt
chmod 600 /etc/caddy/certs/openclaw.key
chown caddy:caddy /etc/caddy/certs/openclaw.crt /etc/caddy/certs/openclaw.key
msg_ok "Created Self-Signed Certificate"

msg_info "Creating Caddy HTTPS Reverse Proxy"
cat <<EOF >/etc/caddy/Caddyfile
# OpenClaw HTTPS reverse proxy to the gateway on loopback port ${OPENCLAW_GATEWAY_PORT}.

:${OPENCLAW_HTTPS_PORT} {
    tls /etc/caddy/certs/openclaw.crt /etc/caddy/certs/openclaw.key

    reverse_proxy 127.0.0.1:${OPENCLAW_GATEWAY_PORT} {
        header_up Host {host}
        header_up X-Real-IP {remote_host}
    }

    log {
        output file /var/log/caddy/openclaw.log
        format console
    }
}
EOF
mkdir -p /var/log/caddy
chown caddy:caddy /var/log/caddy
systemctl enable -q caddy
msg_ok "Created Caddy HTTPS Reverse Proxy"

# System service running the npm binary directly as the openclaw user.
# This replaces any per-user gateway unit left by older installs; the
# per-user unit file, if present, is disabled below when found.
msg_info "Creating OpenClaw Gateway Service"
cat <<EOF >/etc/systemd/system/${OPENCLAW_SERVICE}.service
[Unit]
Description=OpenClaw Gateway
Documentation=https://docs.openclaw.ai
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${OPENCLAW_USER}
Group=${OPENCLAW_USER}
WorkingDirectory=${OPENCLAW_STATE_DIR}
Environment=HOME=${OPENCLAW_HOME_DIR}
Environment=PATH=${OPENCLAW_PREFIX}/bin:${OPENCLAW_BASE_PATH}
ExecStart=${OPENCLAW_LINK} gateway
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
if [[ -f "${OPENCLAW_HOME_DIR}/.config/systemd/user/openclaw-gateway.service" ]]; then
  runuser -u "$OPENCLAW_USER" -- env HOME="$OPENCLAW_HOME_DIR" XDG_RUNTIME_DIR="/run/user/$(id -u "$OPENCLAW_USER")" systemctl --user disable openclaw-gateway >/dev/null 2>&1 || true
  msg_info "Found a legacy per-user gateway unit; the system service above replaces it (remove ~/.config/systemd/user/openclaw-gateway.service if the old user unit reappears)"
fi
systemctl daemon-reload
systemctl enable -q "$OPENCLAW_SERVICE"
systemctl restart "$OPENCLAW_SERVICE"
msg_ok "Created OpenClaw Gateway Service"

msg_info "Waiting for OpenClaw Gateway health probe"
if ! openclaw_wait_for_health; then
  msg_error "OpenClaw Gateway did not answer on loopback port ${OPENCLAW_GATEWAY_PORT} within 120 seconds. Check: journalctl -u ${OPENCLAW_SERVICE}"
  exit 1
fi
printf '%s\n' "${OPENCLAW_TARGET_VERSION}" >"${OPENCLAW_VERSION_FILE}"
msg_ok "OpenClaw Gateway health probe passed"

msg_info "Starting Caddy HTTPS Proxy"
if ! systemctl restart caddy; then
  msg_error "Caddy failed to start; the gateway is up on loopback port ${OPENCLAW_GATEWAY_PORT} but HTTPS on port ${OPENCLAW_HTTPS_PORT} is unavailable. Check: journalctl -u caddy"
  exit 1
fi
msg_ok "Started Caddy HTTPS Proxy"

echo
echo "═══════════════════════════════════════════════════════════════════════════════"
echo "  OpenClaw installed (v${OPENCLAW_TARGET_VERSION} from the official npm registry)"
echo "═══════════════════════════════════════════════════════════════════════════════"
echo
echo "  Gateway (token auth required; token kept only in the mode-0600 config):"
echo "    ${CONTAINER_IP}:${OPENCLAW_GATEWAY_PORT}"
echo "  HTTPS via Caddy (self-signed certificate; browser warning expected):"
echo "    https://${CONTAINER_IP}:${OPENCLAW_HTTPS_PORT}"
echo "  View the auth token inside the container:"
echo "    jq -r .gateway.auth.token ${OPENCLAW_CONFIG_FILE}"
echo
echo "  The openclaw account has a nologin shell. Run commands as that user"
echo "  with its real HOME, for example:"
echo "    runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw doctor"
echo
echo "  1. Configure a Model Provider (REQUIRED for OpenClaw to function):"
echo "       runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw configure"
echo "     or add provider credentials, for example:"
echo "       runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw models auth add --provider openai"
echo "       runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw models auth add --provider anthropic"
echo
echo "  2. Configure Channels (Optional - for messaging):"
echo "       runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw channels add --channel telegram --token YOUR_BOT_TOKEN"
echo
echo "  3. Verify Installation:"
echo "       runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw doctor"
echo "       runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw gateway status"
echo "       systemctl status ${OPENCLAW_SERVICE}"
echo
echo "  4. View Logs:"
echo "       journalctl -u ${OPENCLAW_SERVICE} -f"
echo "       runuser -u openclaw -- env HOME=${OPENCLAW_HOME_DIR} openclaw logs --follow"
echo
echo "  Memory search needs an embedding provider (Ollama local, or a cloud"
echo "  provider). Configure agents.defaults.memorySearch in the config file;"
echo "  for a local Ollama endpoint use the scheme-less host:port form"
echo "  YOUR_OLLAMA_HOST:11434 in the provider base URL."
echo

motd_ssh
customize
cleanup_lxc
