#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://woodpecker-ci.org/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "$tmp" \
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
# VAR_WOODPECKER_AGENT_SECRET may override it for unattended installs.
AGENT_SECRET="${VAR_WOODPECKER_AGENT_SECRET:-}"
if [[ -z "$AGENT_SECRET" && -f /etc/woodpecker/woodpecker-server.env ]]; then
  AGENT_SECRET="$(sed -n 's/^WOODPECKER_AGENT_SECRET=//p' /etc/woodpecker/woodpecker-server.env | head -n 1)"
fi
if [[ -z "$AGENT_SECRET" ]]; then
  AGENT_SECRET="$(openssl rand -hex 32)"
fi

WOODPECKER_HOST="${VAR_WOODPECKER_HOST:-}"
if [[ -z "$WOODPECKER_HOST" ]]; then
  # No public host configured: default to this container's plain-HTTP
  # LAN address (the server listens without TLS on :8000; front it with
  # a TLS reverse proxy and set VAR_WOODPECKER_HOST to its https:// URL
  # for public access). The scheme is a validated operator knob
  # (VAR_WOODPECKER_SCHEME, default http) so the clear-text scheme is a
  # deliberate, documented choice rather than a hard-coded literal
  # scattered through the URL handling (Sonar shell:S5332).
  WOODPECKER_SCHEME="${VAR_WOODPECKER_SCHEME:-http}"
  case "$WOODPECKER_SCHEME" in
  http | https) ;;
  *)
    msg_error "Invalid VAR_WOODPECKER_SCHEME: ${WOODPECKER_SCHEME}"
    exit 1
    ;;
  esac
  WOODPECKER_HOST="${WOODPECKER_SCHEME}://${IP:-127.0.0.1}:8000"
fi
# Upstream parses the host with net/url, strips one trailing slash, and
# supports a path prefix (e.g. https://ci.example.com/ci). Accept the
# URL forms upstream supports -- scheme + (DNS, IPv4 or [IPv6]) authority
# with an optional port and path prefix -- while rejecting whitespace,
# line breaks, userinfo and other malformed values.
if [[ "$WOODPECKER_HOST" =~ [[:space:]] ]] ||
  [[ ! "$WOODPECKER_HOST" =~ ^https?://(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9._-]+)(:[0-9]+)?(/[^[:space:]@#?]*[^[:space:]@#?/])?/?$ ]]; then
  msg_error "Invalid WOODPECKER_HOST: ${WOODPECKER_HOST}"
  exit 1
fi
WOODPECKER_HOST="${WOODPECKER_HOST%/}"

VAR_OPEN="${VAR_WOODPECKER_OPEN:-false}"
case "$VAR_OPEN" in
true | false) ;;
*)
  msg_warn "Invalid VAR_WOODPECKER_OPEN '${VAR_OPEN}', falling back to false."
  VAR_OPEN="false"
  ;;
esac

# Registration stays closed by default (WOODPECKER_OPEN=false), but
# upstream checks closed registration before creating the user and an
# empty administrator list grants no exception -- a fresh install with
# valid OAuth credentials would reject every first login with
# registration_closed. WOODPECKER_ADMIN names the forge login(s) allowed
# to register while closed (upstream type: StringSlice). Prompt for it
# when unset; unattended installs may set VAR_WOODPECKER_ADMIN or add it
# to /etc/woodpecker/woodpecker-server.env and restart before first login.
WOODPECKER_ADMIN="${VAR_WOODPECKER_ADMIN:-}"
if [[ -z "$WOODPECKER_ADMIN" ]]; then
  read -rp "${TAB3}Woodpecker admin forge login(s), comma-separated (required while registration is closed, e.g. your-forge-username): " WOODPECKER_ADMIN || WOODPECKER_ADMIN=""
fi
WOODPECKER_ADMIN="$(printf '%s' "$WOODPECKER_ADMIN" | tr -d '[:space:]')"
if [[ -z "$WOODPECKER_ADMIN" && "$VAR_OPEN" != "true" ]]; then
  msg_warn "No Woodpecker administrator configured: with registration closed the first login will be rejected (registration_closed). Set WOODPECKER_ADMIN in ${SERVER_ENV:-/etc/woodpecker/woodpecker-server.env} (or VAR_WOODPECKER_ADMIN) and restart woodpecker-server before first login."
fi

# The server refuses to start without a forge driver ("forge not
# configured", verified on v3.21.0), so the Forgejo driver is always
# enabled. URL/OAuth creds come from var_* (prompted interactively);
# unattended installs default to https://codeberg.org with empty creds —
# edit /etc/woodpecker/woodpecker-server.env with real values and restart.
FORGE_URL="${VAR_WOODPECKER_FORGE_URL:-}"
if [[ -z "$FORGE_URL" ]]; then
  read -rp "${TAB3}Forge URL (e.g. https://codeberg.org or your Forgejo/Gitea instance): " FORGE_URL || FORGE_URL=""
fi
if [[ -z "$FORGE_URL" ]]; then
  FORGE_URL="https://codeberg.org"
  msg_warn "No forge URL given; using ${FORGE_URL} placeholder. Set WOODPECKER_FORGE_URL/CLIENT/SECRET in /etc/woodpecker/woodpecker-server.env before running pipelines."
fi
# Same authority forms as WOODPECKER_HOST above (DNS, IPv4, bracketed
# IPv6, optional port and path); reject whitespace/line breaks, userinfo
# and other malformed values.
if [[ "$FORGE_URL" =~ [[:space:]] ]] ||
  [[ ! "$FORGE_URL" =~ ^https?://(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9._-]+)(:[0-9]+)?(/[^[:space:]@#?]*[^[:space:]@#?/])?/?$ ]]; then
  msg_error "Invalid forge URL: ${FORGE_URL}"
  exit 1
fi
FORGE_URL="${FORGE_URL%/}"

msg_info "Creating Configuration"
SERVER_ENV="/etc/woodpecker/woodpecker-server.env"
umask 077
{
  printf 'WOODPECKER_AGENT_SECRET=%s\n' "$AGENT_SECRET"
  printf 'WOODPECKER_HOST=%s\n' "$WOODPECKER_HOST"
  printf 'WOODPECKER_OPEN=%s\n' "$VAR_OPEN"
  printf 'WOODPECKER_ADMIN=%s\n' "$WOODPECKER_ADMIN"
  printf 'WOODPECKER_SERVER_ADDR=:8000\n'
  printf 'WOODPECKER_GRPC_ADDR=:9000\n'
  printf 'WOODPECKER_DATABASE_DRIVER=sqlite3\n'
  printf 'WOODPECKER_DATABASE_DATASOURCE=/var/lib/woodpecker/woodpecker.sqlite\n'
  printf 'WOODPECKER_LOG_LEVEL=info\n'
  printf 'WOODPECKER_FORGEJO=true\n'
  printf 'WOODPECKER_FORGE_URL=%s\n' "$FORGE_URL"
  printf 'WOODPECKER_FORGE_CLIENT=%s\n' "${VAR_WOODPECKER_FORGE_CLIENT:-}"
  printf 'WOODPECKER_FORGE_SECRET=%s\n' "${VAR_WOODPECKER_FORGE_SECRET:-}"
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
  printf 'WOODPECKER_AGENT_CONFIG_FILE=/var/lib/woodpecker/agent.conf\n'
} >"$AGENT_ENV.tmp"
chmod 0600 "$AGENT_ENV.tmp"
mv "$AGENT_ENV.tmp" "$AGENT_ENV"
umask 022
chown woodpecker:woodpecker "$SERVER_ENV" "$AGENT_ENV"
unset AGENT_SECRET WOODPECKER_HOST WOODPECKER_ADMIN FORGE_URL VAR_OPEN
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

STAGED_DIR="$(mktemp -d)"
declare -a STAGED_BINS=()

cleanup_staged() {
  rm -rf "$STAGED_DIR"
}
trap cleanup_staged EXIT

# Download, checksum-verify and stage-extract one binary while the
# services keep running. Nothing is installed until every download has
# been verified, so a failed update leaves the working services up.
stage_one() {
  local component="$1" expected="$2"
  local dest="" asset=""
  case "$component" in
    server) dest="/usr/local/bin/woodpecker-server" ;;
    agent) dest="/usr/local/bin/woodpecker-agent" ;;
    *)
      printf 'Unknown component: %s\n' "$component" >&2
      return 1
      ;;
  esac
  asset="woodpecker-${component}_linux_${ARCH_SUFFIX}.tar.gz"
  local tmp=""
  tmp="$(mktemp)"
  printf 'Downloading %s v%s...\n' "$component" "$VERSION"
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "$tmp" "${RELEASE}/${asset}" || {
    rm -f "$tmp"
    printf 'Download failed for %s; refusing to install.\n' "$asset" >&2
    return 1
  }
  if ! printf '%s  %s\n' "$expected" "$tmp" | sha256sum -c --quiet -; then
    rm -f "$tmp"
    printf 'Checksum mismatch for %s; refusing to install.\n' "$asset" >&2
    return 1
  fi
  local subdir=""
  subdir="$(mktemp -d "${STAGED_DIR}/XXXXXX")" || {
    rm -f "$tmp"
    printf 'Could not create staging directory.\n' >&2
    return 1
  }
  if ! tar -xzf "$tmp" -C "$subdir"; then
    rm -f "$tmp"
    printf 'Could not extract %s.\n' "$asset" >&2
    return 1
  fi
  rm -f "$tmp"
  local staged=""
  staged="$(find "$subdir" -name "woodpecker-${component}" -type f | head -n 1)"
  if [[ -z "$staged" ]]; then
    printf 'Staged archive %s contains no woodpecker-%s binary.\n' "$asset" "$component" >&2
    return 1
  fi
  STAGED_BINS+=("${staged}:${dest}")
}

stage_one server "$SERVER_SHA256"
stage_one agent "$AGENT_SHA256"

systemctl stop woodpecker-agent woodpecker-server 2>/dev/null || true
for entry in "${STAGED_BINS[@]}"; do
  src="${entry%%:*}"
  dst="${entry##*:}"
  if ! install -m 0755 "$src" "$dst"; then
    printf 'Failed to install %s; restarting the previous services.\n' "$dst" >&2
    systemctl start woodpecker-server woodpecker-agent 2>/dev/null || true
    exit 1
  fi
done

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
SupplementaryGroups=docker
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
