#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://woodpecker-ci.org/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release v3.21.0 (woodpecker-ci/woodpecker). Binaries are
# verified against the pinned SHA-256 below before install; bump the pin
# and hashes together after re-verifying against upstream checksums.txt.
WOODPECKER_VERSION="3.21.0"
WOODPECKER_RELEASE="https://github.com/woodpecker-ci/woodpecker/releases/download/v${WOODPECKER_VERSION}"
SERVER_SHA256_AMD64="ccb5575e4933b50c5a536ab87d781f5288f027c59bc7940cc7663c5fec27a530"
SERVER_SHA256_ARM64="0d3add744adc472b69b6ba09324a2d8ecadb1dd124d755aabfe509c60ee086a4"
AGENT_SHA256_AMD64="eae3f45dde45926919017c45e873a82009d32f056df3ad4bbaf3c12946be39f7"
AGENT_SHA256_ARM64="b772181c45607434d2fbb2b50cbdae99f3fd08e6aff47e218ed7f6ac3c0c1ad0"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  file \
  openssl
msg_ok "Installed Dependencies"

# Docker backend for the co-located agent (pipelines run as containers).
setup_docker

ARCH_SUFFIX=""
SERVER_SHA256=""
AGENT_SHA256=""
case "$(uname -m)" in
x86_64 | amd64)
  ARCH_SUFFIX="amd64"
  SERVER_SHA256="$SERVER_SHA256_AMD64"
  AGENT_SHA256="$AGENT_SHA256_AMD64"
  ;;
aarch64 | arm64)
  ARCH_SUFFIX="arm64"
  SERVER_SHA256="$SERVER_SHA256_ARM64"
  AGENT_SHA256="$AGENT_SHA256_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

download_verified_binary() {
  local component="$1" asset="$2" expected="$3" dest="$4"
  local tmp
  tmp="$(mktemp)"
  msg_info "Downloading ${component} v${WOODPECKER_VERSION}"
  curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "$tmp" \
    "${WOODPECKER_RELEASE}/${asset}"
  if ! printf '%s  %s\n' "$expected" "$tmp" | sha256sum -c --quiet -; then
    msg_error "Checksum mismatch for ${asset}; refusing to install."
    rm -f "$tmp"
    exit 1
  fi
  tar -xzf "$tmp" -C "$(dirname "$dest")"
  rm -f "$tmp"
  chmod 0755 "$dest"
  if ! file "$dest" 2>/dev/null | grep -q "ELF"; then
    msg_error "Installed ${component} is not an ELF binary; refusing to continue."
    exit 1
  fi
  msg_ok "Installed ${component}"
}

msg_info "Creating User"
id -u woodpecker >/dev/null 2>&1 ||
  useradd --system --create-home --home-dir /var/lib/woodpecker --shell /usr/sbin/nologin woodpecker
msg_ok "Created User"

msg_info "Installing Woodpecker CI"
install -d -m 0755 /usr/local/bin /etc/woodpecker /var/lib/woodpecker
download_verified_binary "woodpecker-server" "woodpecker-server_linux_${ARCH_SUFFIX}.tar.gz" "$SERVER_SHA256" "/usr/local/bin/woodpecker-server"
download_verified_binary "woodpecker-agent" "woodpecker-agent_linux_${ARCH_SUFFIX}.tar.gz" "$AGENT_SHA256" "/usr/local/bin/woodpecker-agent"
chown -R woodpecker:woodpecker /var/lib/woodpecker
msg_ok "Installed Woodpecker CI"

# --- Configuration (env files, mode 600, never committed) -------------------
# The agent secret is generated once and shared by server + local agent.
# var_woodpecker_agent_secret may override it for unattended installs.
AGENT_SECRET="${var_woodpecker_agent_secret:-}"
if [[ -z "$AGENT_SECRET" ]]; then
  if [[ -f /etc/woodpecker/woodpecker-server.env ]]; then
    AGENT_SECRET="$(sed -n 's/^WOODPECKER_AGENT_SECRET=//p' /etc/woodpecker/woodpecker-server.env | head -n 1)"
  fi
fi
if [[ -z "$AGENT_SECRET" ]]; then
  AGENT_SECRET="$(openssl rand -hex 32)"
fi

WOODPECKER_HOST="${var_woodpecker_host:-}"
if [[ -z "$WOODPECKER_HOST" ]]; then
  WOODPECKER_HOST="http://${IP:-127.0.0.1}:8000"
fi
if [[ ! "$WOODPECKER_HOST" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]]; then
  msg_error "Invalid WOODPECKER_HOST: ${WOODPECKER_HOST}"
  exit 1
fi

VAR_OPEN="${var_woodpecker_open:-false}"
case "$VAR_OPEN" in
true | false) ;;
*)
  msg_warn "Invalid var_woodpecker_open '${VAR_OPEN}', falling back to false."
  VAR_OPEN="false"
  ;;
esac

# The server refuses to start without a forge driver ("forge not
# configured", verified on v3.21.0), so the Forgejo driver is always
# enabled. URL/OAuth creds come from var_* (prompted interactively);
# unattended installs default to https://codeberg.org with empty creds —
# edit /etc/woodpecker/woodpecker-server.env with real values and restart.
FORGE_URL="${var_woodpecker_forge_url:-}"
if [[ -z "$FORGE_URL" ]]; then
  read -rp "${TAB3}Forge URL (e.g. https://codeberg.org or your Forgejo/Gitea instance): " FORGE_URL || FORGE_URL=""
fi
if [[ -z "$FORGE_URL" ]]; then
  FORGE_URL="https://codeberg.org"
  msg_warn "No forge URL given; using ${FORGE_URL} placeholder. Set WOODPECKER_FORGE_URL/CLIENT/SECRET in /etc/woodpecker/woodpecker-server.env before running pipelines."
fi
if [[ ! "$FORGE_URL" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?(/.*)?$ ]]; then
  msg_error "Invalid forge URL: ${FORGE_URL}"
  exit 1
fi

msg_info "Creating Configuration"
SERVER_ENV="/etc/woodpecker/woodpecker-server.env"
umask 077
{
  printf 'WOODPECKER_AGENT_SECRET=%s\n' "$AGENT_SECRET"
  printf 'WOODPECKER_HOST=%s\n' "$WOODPECKER_HOST"
  printf 'WOODPECKER_OPEN=%s\n' "$VAR_OPEN"
  printf 'WOODPECKER_SERVER_ADDR=:8000\n'
  printf 'WOODPECKER_GRPC_ADDR=:9000\n'
  printf 'WOODPECKER_DATABASE_DRIVER=sqlite3\n'
  printf 'WOODPECKER_DATABASE_DATASOURCE=/var/lib/woodpecker/woodpecker.sqlite\n'
  printf 'WOODPECKER_LOG_LEVEL=info\n'
  printf 'WOODPECKER_FORGEJO=true\n'
  printf 'WOODPECKER_FORGE_URL=%s\n' "$FORGE_URL"
  printf 'WOODPECKER_FORGE_CLIENT=%s\n' "${var_woodpecker_forge_client:-}"
  printf 'WOODPECKER_FORGE_SECRET=%s\n' "${var_woodpecker_forge_secret:-}"
} >"$SERVER_ENV.tmp"
chmod 0600 "$SERVER_ENV.tmp"
mv "$SERVER_ENV.tmp" "$SERVER_ENV"

AGENT_ENV="/etc/woodpecker/woodpecker-agent.env"
{
  printf 'WOODPECKER_AGENT_SECRET=%s\n' "$AGENT_SECRET"
  printf 'WOODPECKER_SERVER=127.0.0.1:9000\n'
  printf 'WOODPECKER_BACKEND=docker\n'
  printf 'WOODPECKER_MAX_WORKFLOWS=2\n'
  printf 'WOODPECKER_LOG_LEVEL=info\n'
} >"$AGENT_ENV.tmp"
chmod 0600 "$AGENT_ENV.tmp"
mv "$AGENT_ENV.tmp" "$AGENT_ENV"
umask 022
chown woodpecker:woodpecker "$SERVER_ENV" "$AGENT_ENV"
unset AGENT_SECRET
msg_ok "Created Configuration"

# --- Updater ----------------------------------------------------------------
# Pinned re-download updater used by update_script in ct/woodpecker.sh.
# Mirrors the install-time checksum verification; stop/replace/start.
cat >/usr/local/bin/woodpecker-update <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
VERSION="3.21.0"
RELEASE="https://github.com/woodpecker-ci/woodpecker/releases/download/v${VERSION}"
SERVER_SHA256_AMD64="ccb5575e4933b50c5a536ab87d781f5288f027c59bc7940cc7663c5fec27a530"
SERVER_SHA256_ARM64="0d3add744adc472b69b6ba09324a2d8ecadb1dd124d755aabfe509c60ee086a4"
AGENT_SHA256_AMD64="eae3f45dde45926919017c45e873a82009d32f056df3ad4bbaf3c12946be39f7"
AGENT_SHA256_ARM64="b772181c45607434d2fbb2b50cbdae99f3fd08e6aff47e218ed7f6ac3c0c1ad0"
case "$(uname -m)" in
  x86_64 | amd64)
    ARCH_SUFFIX="amd64"
    SERVER_SHA256="$SERVER_SHA256_AMD64"
    AGENT_SHA256="$AGENT_SHA256_AMD64"
    ;;
  aarch64 | arm64)
    ARCH_SUFFIX="arm64"
    SERVER_SHA256="$SERVER_SHA256_ARM64"
    AGENT_SHA256="$AGENT_SHA256_ARM64"
    ;;
  *)
    printf 'Unsupported architecture: %s\n' "$(uname -m)" >&2
    exit 1
    ;;
esac

update_one() {
  local component="$1" dest="$2" expected="$3" asset="woodpecker-${component}_linux_${ARCH_SUFFIX}.tar.gz"
  local tmp
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' RETURN
  printf 'Updating %s to v%s...\n' "$component" "$VERSION"
  curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "$tmp" "${RELEASE}/${asset}"
  printf '%s  %s\n' "$expected" "$tmp" | sha256sum -c --quiet - || {
    printf 'Checksum mismatch for %s; refusing to install.\n' "$asset" >&2
    exit 1
  }
  tar -xzf "$tmp" -C "$(dirname "$dest")"
  chmod 0755 "$dest"
}

systemctl stop woodpecker-agent woodpecker-server 2>/dev/null || true
update_one server /usr/local/bin/woodpecker-server "$SERVER_SHA256"
update_one agent /usr/local/bin/woodpecker-agent "$AGENT_SHA256"
if ! systemctl start woodpecker-server woodpecker-agent; then
  printf 'Failed to start Woodpecker after update; check journalctl -u woodpecker-server -u woodpecker-agent.\n' >&2
  exit 1
fi
echo "Woodpecker updated to v${VERSION}."
UPDATEEOF
chmod 0755 /usr/local/bin/woodpecker-update
printf '%s\n' "$WOODPECKER_VERSION" >/var/lib/woodpecker/.version
chown woodpecker:woodpecker /var/lib/woodpecker/.version

# --- Services ---------------------------------------------------------------
msg_info "Creating Services"
cat >/etc/systemd/system/woodpecker-server.service <<'EOF'
[Unit]
Description=Woodpecker CI server
Documentation=https://woodpecker-ci.org/docs/administration/configuration/server
After=network.target
Wants=network.target

[Service]
Type=simple
User=woodpecker
Group=woodpecker
WorkingDirectory=/var/lib/woodpecker
EnvironmentFile=/etc/woodpecker/woodpecker-server.env
ExecStart=/usr/local/bin/woodpecker-server
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/woodpecker-agent.service <<'EOF'
[Unit]
Description=Woodpecker CI agent
Documentation=https://woodpecker-ci.org/docs/administration/configuration/agent
After=network.target docker.service
Wants=network.target
Requires=docker.service

[Service]
Type=simple
User=woodpecker
Group=woodpecker
WorkingDirectory=/var/lib/woodpecker
EnvironmentFile=/etc/woodpecker/woodpecker-agent.env
ExecStart=/usr/local/bin/woodpecker-agent
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Services"

msg_info "Starting Services"
systemctl enable -q --now woodpecker-server woodpecker-agent ||
  msg_warn "Services installed but failed to start; check journalctl -u woodpecker-server -u woodpecker-agent."
msg_ok "Started Services"

motd_ssh
customize
cleanup_lxc
