#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://neode.sk

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# NeoDesk (neodeskapp/neodesk, AGPL-3.0) is a single Go binary that serves
# the RustDesk ID/relay/API ports and the web console. This script installs
# the latest stable release binary natively (no Docker, no curl|bash):
# the download is verified against the release's signed SHA256SUMS using
# upstream's own documented method (Ed25519 signature over the checksum
# file, key pinned below from https://neode.sk/docs/getting-started/linux).
# Settings are generated with the binary's own `env merge`/`upgrade-env`
# subcommands, mirroring upstream's Linux installer layout:
#   /opt/neodesk          binary, SQLite DB, server key pair, ssl/
#   /opt/NeoDeskConsole   .env and the console's data/ folder
#   neodesk-server.service  runs as the system user `neodesk`

NEODESK_HOSTNAME="${var_neodesk_hostname:-}"
NEODESK_ADMIN_PASSWORD="${var_neodesk_admin_password:-}"
NEODESK_RELEASE_REPO="neodeskapp/neodesk"

neodesk_arch_suffix() {
  case "$(uname -m)" in
  x86_64) echo "amd64" ;;
  aarch64 | arm64) echo "arm64" ;;
  armv7l | armv7) echo "armv7" ;;
  *) return 1 ;;
  esac
}

neodesk_lan_ip() {
  local ip=""
  ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
  if [[ -z "$ip" ]]; then
    ip="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
  fi
  [[ -n "$ip" ]] || ip="127.0.0.1"
  echo "$ip"
}

# The address clients are given for the ID/relay servers and the console:
# var_neodesk_hostname when set, else the container's LAN address.
neodesk_public_host() {
  local host="${NEODESK_HOSTNAME:-}"
  if [[ -n "$host" ]]; then
    if [[ ! "$host" =~ ^[A-Za-z0-9._-]+$ || "$host" == -* ]]; then
      msg_error "var_neodesk_hostname '${host}' is not a valid DNS name or IPv4 address"
      return 1
    fi
    echo "$host"
  else
    neodesk_lan_ip
  fi
}

neodesk_upsert_env() {
  local file="$1" key="$2" value="$3"
  if grep -q "^${key}=" "$file" 2>/dev/null; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$file"
  else
    printf '%s=%s\n' "$key" "$value" >>"$file"
  fi
}

# Download a release binary into $2 and verify it against the release's
# signed SHA256SUMS. Returns non-zero (after a message) on any mismatch.
neodesk_fetch_verified() {
  local release="$1" destdir="$2" arch asset base
  arch="$(neodesk_arch_suffix)" || {
    msg_error "Unsupported architecture: $(uname -m)"
    return 1
  }
  asset="neodesk-server-linux-${arch}"
  base="https://github.com/${NEODESK_RELEASE_REPO}/releases/download/${release}"

  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    -o "${destdir}/${asset}" "${base}/${asset}" || return 1
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${destdir}/SHA256SUMS" "${base}/SHA256SUMS" || return 1
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${destdir}/SHA256SUMS.sig" "${base}/SHA256SUMS.sig" || return 1

  # Upstream release signing key (public key published in the NeoDesk docs,
  # "Check a download yourself"). The signed text is the line
  # "neodesk-release-files-v1" followed by SHA256SUMS.
  cat >"${destdir}/neodesk-release.pem" <<'PEM'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAiwissiXvSjeFFsG8SdKEZq11uAtRLWCrD7Ky1vfY2n4=
-----END PUBLIC KEY-----
PEM
  printf 'neodesk-release-files-v1\n' | cat - "${destdir}/SHA256SUMS" >"${destdir}/SHA256SUMS.signed"
  base64 -d "${destdir}/SHA256SUMS.sig" >"${destdir}/SHA256SUMS.sig.bin"
  if ! openssl pkeyutl -verify -pubin -inkey "${destdir}/neodesk-release.pem" -rawin \
    -in "${destdir}/SHA256SUMS.signed" -sigfile "${destdir}/SHA256SUMS.sig.bin" >/dev/null 2>&1; then
    msg_error "SHA256SUMS signature verification failed for ${release}; refusing to install"
    return 1
  fi

  local expected actual
  expected="$(awk -v f="$asset" '$2 == f {print $1}' "${destdir}/SHA256SUMS")"
  actual="$(sha256sum "${destdir}/${asset}" | awk '{print $1}')"
  if [[ -z "$expected" || "$actual" != "$expected" ]]; then
    msg_error "Checksum mismatch for ${asset} (${release}); refusing to install"
    return 1
  fi
  echo "$asset"
}

# Wait until the service answers on the API and console health endpoints
# and listens on the signal/relay ports.
neodesk_wait_healthy() {
  local waited=0
  while [[ $waited -lt 90 ]]; do
    if systemctl is-active --quiet neodesk-server 2>/dev/null &&
      curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:21114/api/health" 2>/dev/null &&
      curl -ksf -o /dev/null --max-time 3 "https://127.0.0.1:5443/health" 2>/dev/null &&
      ss -tln 2>/dev/null | grep -qE ':21116[[:space:]]' &&
      ss -tln 2>/dev/null | grep -qE ':21117[[:space:]]'; then
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  iproute2 \
  lsof \
  sqlite3
msg_ok "Installed Dependencies"

msg_info "Resolving latest NeoDesk release"
RELEASE="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/${NEODESK_RELEASE_REPO}/releases/latest" | jq -r '.tag_name // empty')"
if [[ ! "$RELEASE" =~ ^v[0-9][0-9A-Za-z._-]*$ ]]; then
  msg_error "Could not resolve the latest NeoDesk release"
  exit 1
fi
msg_ok "Resolved ${RELEASE}"

TMPDIR_NEOD="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_NEOD:-}"' EXIT

msg_info "Downloading and verifying NeoDesk ${RELEASE}"
ASSET="$(neodesk_fetch_verified "$RELEASE" "$TMPDIR_NEOD")" || exit 1
msg_ok "Verified ${ASSET} against the signed SHA256SUMS"

msg_info "Creating NeoDesk service user"
if ! id neodesk >/dev/null 2>&1; then
  useradd -r -s /usr/sbin/nologin -d /var/lib/neodesk -c "NeoDesk server" neodesk
fi
mkdir -p /var/lib/neodesk
chown neodesk:neodesk /var/lib/neodesk
msg_ok "Created NeoDesk service user"

PUBLIC_HOST="$(neodesk_public_host)" || exit 1
LAN_IP="$(neodesk_lan_ip)"

msg_info "Installing NeoDesk server files"
install -d -o neodesk -g neodesk -m 0750 /opt/neodesk /opt/neodesk/ssl /opt/NeoDeskConsole
install -d -o neodesk -g neodesk -m 0700 /opt/NeoDeskConsole/data
install -o neodesk -g neodesk -m 0755 "${TMPDIR_NEOD}/${ASSET}" /opt/neodesk/neodesk-server
/opt/neodesk/neodesk-server -version >/dev/null 2>&1 || {
  msg_error "Installed NeoDesk binary does not run on this container"
  exit 1
}

# Self-signed certificate (10 years) covering the address clients use,
# the LAN address, loopback and localhost. The browser warns once; put a
# TLS reverse proxy in front for internet-facing installs.
CERT_HOSTS=(--host "$PUBLIC_HOST" --host 127.0.0.1 --host localhost)
if [[ "$LAN_IP" != "$PUBLIC_HOST" && "$LAN_IP" != "127.0.0.1" ]]; then
  CERT_HOSTS+=(--host "$LAN_IP")
fi
/opt/neodesk/neodesk-server cert --out /opt/neodesk/ssl --force "${CERT_HOSTS[@]}" >/dev/null
chown root:neodesk /opt/neodesk/ssl/neodesk.crt /opt/neodesk/ssl/neodesk.key
chmod 0640 /opt/neodesk/ssl/neodesk.crt /opt/neodesk/ssl/neodesk.key
msg_ok "Generated self-signed TLS certificate in /opt/neodesk/ssl"

msg_info "Configuring NeoDesk"
ADMIN_GENERATED=false
if [[ -z "$NEODESK_ADMIN_PASSWORD" ]]; then
  NEODESK_ADMIN_PASSWORD="$(openssl rand -hex 16)"
  ADMIN_GENERATED=true
fi
if [[ ${#NEODESK_ADMIN_PASSWORD} -lt 8 ]]; then
  msg_error "var_neodesk_admin_password must be at least 8 characters"
  exit 1
fi
SESSION_SECRET="$(openssl rand -hex 32)"
VAULT_KEY="$(openssl rand -hex 32)"

MERGE_OUT="$(NEODESK_ENV_FILE='' \
  ND_SUBST_RUSTDESK_DIR="/opt/neodesk" \
  ND_SUBST_PUB_KEY_PATH="/opt/neodesk/id_ed25519.pub" \
  ND_SUBST_API_KEY_PATH="/opt/neodesk/.api_key" \
  ND_SUBST_DB_TYPE="sqlite" \
  ND_SUBST_DB_PATH="/opt/neodesk/db_v2.sqlite3" \
  ND_SUBST_DATABASE_URL="/opt/neodesk/db_v2.sqlite3" \
  ND_SUBST_DATA_DIR="/opt/NeoDeskConsole/data" \
  ND_SUBST_GO_API_PORT="21114" \
  ND_SUBST_HBBS_API_URL="http://localhost:21114/api" \
  ND_SUBST_NEODESK_API_URL="http://localhost:21114/api" \
  ND_SUBST_API_PORT="21121" \
  ND_SUBST_DEFAULT_ADMIN_PASSWORD="${NEODESK_ADMIN_PASSWORD}" \
  ND_SUBST_SESSION_SECRET="${SESSION_SECRET}" \
  ND_SUBST_REMOTE_TARGET_VAULT_KEY="${VAULT_KEY}" \
  ND_SUBST_GUACD_ADDRESS="127.0.0.1:4822" \
  ND_SUBST_SSL_CERT_PATH="/opt/neodesk/ssl/neodesk.crt" \
  ND_SUBST_SSL_KEY_PATH="/opt/neodesk/ssl/neodesk.key" \
  /opt/neodesk/neodesk-server env merge --target /opt/NeoDeskConsole/.env --subst-env --fresh 2>&1)" || {
    msg_error "Failed to write NeoDesk configuration: ${MERGE_OUT}"
    exit 1
  }
if ! grep -q '"success":true' <<<"$MERGE_OUT"; then
  msg_error "Failed to write NeoDesk configuration: ${MERGE_OUT}"
  exit 1
fi
# First-admin credentials for the server's first start, and managed join
# mode (new RustDesk clients wait for approval) as the first default.
printf 'INIT_ADMIN_PASS=%s\n' "$NEODESK_ADMIN_PASSWORD" >>/opt/NeoDeskConsole/.env
printf 'ENROLLMENT_MODE=managed\n' >>/opt/NeoDeskConsole/.env
/opt/neodesk/neodesk-server upgrade-env --from /opt/NeoDeskConsole/.env --write --supervisor systemd >/dev/null
# The fresh-install backup copy holds the same secrets; upstream removes it.
rm -f /opt/NeoDeskConsole/.env.pre-go

ENV_FILE="/opt/NeoDeskConsole/.env"
neodesk_upsert_env "$ENV_FILE" HOST "0.0.0.0"
neodesk_upsert_env "$ENV_FILE" CONSOLE_PORT "3375"
neodesk_upsert_env "$ENV_FILE" HTTPS_ENABLED "true"
neodesk_upsert_env "$ENV_FILE" SSL_CERT_PATH "/opt/neodesk/ssl/neodesk.crt"
neodesk_upsert_env "$ENV_FILE" SSL_KEY_PATH "/opt/neodesk/ssl/neodesk.key"
# RustDesk clients refuse a self-signed certificate on the client API
# port, so 21121 stays on plain HTTP (upstream installers do the same).
neodesk_upsert_env "$ENV_FILE" RUSTDESK_API_TLS "false"
neodesk_upsert_env "$ENV_FILE" PANEL_PUBLIC_HOST "$PUBLIC_HOST"
neodesk_upsert_env "$ENV_FILE" RELAY_SERVERS "$PUBLIC_HOST"

if [[ ! -s /opt/neodesk/.api_key ]]; then
  (umask 077 && openssl rand -hex 32 >/opt/neodesk/.api_key)
fi
chown -R neodesk:neodesk /opt/neodesk /opt/NeoDeskConsole
chmod 0750 /opt/neodesk /opt/neodesk/ssl /opt/NeoDeskConsole
chmod 0700 /opt/NeoDeskConsole/data
chmod 0600 /opt/NeoDeskConsole/.env /opt/neodesk/.api_key /opt/neodesk/ssl/neodesk.key
chmod 0644 /opt/neodesk/ssl/neodesk.crt
msg_ok "Configured NeoDesk"

msg_info "Creating NeoDesk service"
cat >/etc/systemd/system/neodesk-server.service <<EOF
[Unit]
Description=NeoDesk server and web console
Documentation=https://github.com/neodeskapp/neodesk
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
Type=simple
User=neodesk
Group=neodesk
WorkingDirectory=/opt/neodesk
Environment=NEODESK_ENV_FILE=/opt/NeoDeskConsole/.env
Environment=NEODESK_SUPERVISOR=systemd
Environment=GO_API_PORT=21114
Environment=MESH_ENABLED=Y
ExecStart=/opt/neodesk/neodesk-server -mode all -relay-servers ${PUBLIC_HOST} -key-file /opt/neodesk/id_ed25519 -api-port 21114 -signal-rate-limit-per-ip 20 -tls-cert /opt/neodesk/ssl/neodesk.crt -tls-key /opt/neodesk/ssl/neodesk.key -tls-signal -tls-relay
Restart=always
RestartSec=2
SuccessExitStatus=3
LimitNOFILE=1000000
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/neodesk-server.service
$STD systemctl daemon-reload

# Update helper used by `update_script` (see ct/neodesk.sh). It re-downloads
# the signed release binary, verifies it the same way, swaps it in while
# keeping the previous binary for rollback, refreshes the configuration
# template and restarts the service.
cat >/usr/local/bin/neodesk-update <<'HELPER'
#!/usr/bin/env bash
# NeoDesk updater: install a verified release binary and restart the service.
# Usage: neodesk-update [release-tag]   (default: latest stable release)
set -euo pipefail

REPO="neodeskapp/neodesk"
BIN_DIR="/opt/neodesk"
BIN="${BIN_DIR}/neodesk-server"
ENV_FILE="/opt/NeoDeskConsole/.env"

fail() {
  echo "neodesk-update: $*" >&2
  exit 1
}

[[ -x "$BIN" ]] || fail "No NeoDesk installation found at ${BIN}"
command -v jq >/dev/null 2>&1 || fail "jq is required but not installed"
command -v openssl >/dev/null 2>&1 || fail "openssl is required but not installed"
command -v curl >/dev/null 2>&1 || fail "curl is required but not installed"

RELEASE="${1:-}"
if [[ -z "$RELEASE" ]]; then
  RELEASE="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/${REPO}/releases/latest" | jq -r '.tag_name // empty')"
fi
[[ "$RELEASE" =~ ^v[0-9][0-9A-Za-z._-]*$ ]] || fail "Could not resolve a valid NeoDesk release (got '${RELEASE}')"

case "$(uname -m)" in
  x86_64) ARCH_SUFFIX="amd64" ;;
  aarch64 | arm64) ARCH_SUFFIX="arm64" ;;
  armv7l | armv7) ARCH_SUFFIX="armv7" ;;
  *) fail "Unsupported architecture: $(uname -m)" ;;
esac
ASSET="neodesk-server-linux-${ARCH_SUFFIX}"
BASE="https://github.com/${REPO}/releases/download/${RELEASE}"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:-}"' EXIT

echo "Downloading ${ASSET} (${RELEASE})"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 -o "${WORK}/${ASSET}" "${BASE}/${ASSET}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 -o "${WORK}/SHA256SUMS" "${BASE}/SHA256SUMS"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 -o "${WORK}/SHA256SUMS.sig" "${BASE}/SHA256SUMS.sig"

cat >"${WORK}/neodesk-release.pem" <<'PEM'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAiwissiXvSjeFFsG8SdKEZq11uAtRLWCrD7Ky1vfY2n4=
-----END PUBLIC KEY-----
PEM
printf 'neodesk-release-files-v1\n' | cat - "${WORK}/SHA256SUMS" >"${WORK}/SHA256SUMS.signed"
base64 -d "${WORK}/SHA256SUMS.sig" >"${WORK}/SHA256SUMS.sig.bin"
openssl pkeyutl -verify -pubin -inkey "${WORK}/neodesk-release.pem" -rawin \
  -in "${WORK}/SHA256SUMS.signed" -sigfile "${WORK}/SHA256SUMS.sig.bin" >/dev/null 2>&1 \
  || fail "SHA256SUMS signature verification failed for ${RELEASE}; refusing to update"

EXPECTED="$(awk -v f="$ASSET" '$2 == f {print $1}' "${WORK}/SHA256SUMS")"
ACTUAL="$(sha256sum "${WORK}/${ASSET}" | awk '{print $1}')"
[[ -n "$EXPECTED" && "$ACTUAL" == "$EXPECTED" ]] || fail "Checksum mismatch for ${ASSET} (${RELEASE}); refusing to update"
echo "Verified ${ASSET} against the signed SHA256SUMS"

wait_healthy() {
  local waited=0
  while [[ $waited -lt 90 ]]; do
    if systemctl is-active --quiet neodesk-server 2>/dev/null &&
      curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:21114/api/health" 2>/dev/null &&
      curl -ksf -o /dev/null --max-time 3 "https://127.0.0.1:5443/health" 2>/dev/null &&
      ss -tln 2>/dev/null | grep -qE ':21116[[:space:]]' &&
      ss -tln 2>/dev/null | grep -qE ':21117[[:space:]]'; then
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  return 1
}

env_value() {
  local value=""
  value="$(grep -m1 "^$1=" "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
  echo "$value"
}

rollback() {
  echo "neodesk-update: health check failed; rolling back to the previous binary" >&2
  if [[ -f "${BIN}.prev" ]]; then
    install -o neodesk -g neodesk -m 0755 "${BIN}.prev" "${BIN_DIR}/.neodesk-server.rollback"
    mv -f "${BIN_DIR}/.neodesk-server.rollback" "$BIN"
    systemctl restart neodesk-server || true
  fi
}

echo "Stopping neodesk-server"
systemctl stop neodesk-server

# Keep the running binary for rollback, then swap the new one in by rename.
cp -a "$BIN" "${BIN}.prev"
install -o neodesk -g neodesk -m 0755 "${WORK}/${ASSET}" "${BIN_DIR}/.neodesk-server.new"
mv -f "${BIN_DIR}/.neodesk-server.new" "$BIN"

# Refresh the configuration template (adds missing keys only; existing
# settings and generated secrets are preserved).
if [[ -f "$ENV_FILE" ]]; then
  EXISTING_SECRET="$(env_value SESSION_SECRET)"
  [[ -n "$EXISTING_SECRET" ]] || EXISTING_SECRET="$(openssl rand -hex 32)"
  EXISTING_VAULT="$(env_value REMOTE_TARGET_VAULT_KEY)"
  [[ -n "$EXISTING_VAULT" ]] || EXISTING_VAULT="$(openssl rand -hex 32)"
  EXISTING_ADMIN="$(env_value DEFAULT_ADMIN_PASSWORD)"
  MERGE_OUT="$(NEODESK_ENV_FILE='' \
    ND_SUBST_RUSTDESK_DIR="${BIN_DIR}" \
    ND_SUBST_PUB_KEY_PATH="${BIN_DIR}/id_ed25519.pub" \
    ND_SUBST_API_KEY_PATH="${BIN_DIR}/.api_key" \
    ND_SUBST_DB_TYPE="sqlite" \
    ND_SUBST_DB_PATH="${BIN_DIR}/db_v2.sqlite3" \
    ND_SUBST_DATABASE_URL="${BIN_DIR}/db_v2.sqlite3" \
    ND_SUBST_DATA_DIR="/opt/NeoDeskConsole/data" \
    ND_SUBST_GO_API_PORT="21114" \
    ND_SUBST_HBBS_API_URL="http://localhost:21114/api" \
    ND_SUBST_NEODESK_API_URL="http://localhost:21114/api" \
    ND_SUBST_API_PORT="21121" \
    ND_SUBST_DEFAULT_ADMIN_PASSWORD="${EXISTING_ADMIN}" \
    ND_SUBST_SESSION_SECRET="${EXISTING_SECRET}" \
    ND_SUBST_REMOTE_TARGET_VAULT_KEY="${EXISTING_VAULT}" \
    ND_SUBST_GUACD_ADDRESS="127.0.0.1:4822" \
    ND_SUBST_SSL_CERT_PATH="${BIN_DIR}/ssl/neodesk.crt" \
    ND_SUBST_SSL_KEY_PATH="${BIN_DIR}/ssl/neodesk.key" \
    "$BIN" env merge --target "$ENV_FILE" --subst-env 2>&1)" || fail "Failed to refresh NeoDesk configuration: ${MERGE_OUT}"
  grep -q '"success":true' <<<"$MERGE_OUT" || fail "Failed to refresh NeoDesk configuration: ${MERGE_OUT}"
  "$BIN" upgrade-env --from "$ENV_FILE" --write --supervisor systemd >/dev/null
  chown neodesk:neodesk "$ENV_FILE"
  chmod 0600 "$ENV_FILE"
fi

echo "Starting neodesk-server"
systemctl restart neodesk-server

if ! wait_healthy; then
  rollback
  fail "NeoDesk ${RELEASE} did not become healthy; previous binary restored"
fi

printf '%s\n' "$RELEASE" >"${HOME:-/root}/.neodesk"
echo "Updated NeoDesk to ${RELEASE}"
HELPER
chmod 0750 /usr/local/bin/neodesk-update
msg_ok "Created NeoDesk service and updater"

msg_info "Starting NeoDesk service"
$STD systemctl enable --now neodesk-server
if ! neodesk_wait_healthy; then
  journalctl -u neodesk-server -n 30 --no-pager 2>/dev/null || true
  msg_error "NeoDesk service did not become healthy; see journalctl -u neodesk-server"
  exit 1
fi
printf '%s\n' "$RELEASE" >"${HOME:-/root}/.neodesk"
msg_ok "Started NeoDesk service"

# The server made the first admin from the environment at its first start;
# blank the password there (upstream does the same) so it only remains in
# the root-only credentials file below when it was generated.
for f in /opt/NeoDeskConsole/.env /opt/NeoDeskConsole/.env.pre-go*; do
  [[ -f "$f" ]] || continue
  if grep -q '^DEFAULT_ADMIN_PASSWORD=.' "$f" || grep -q '^INIT_ADMIN_PASS=' "$f"; then
    sed -i -e 's/^DEFAULT_ADMIN_PASSWORD=.*/DEFAULT_ADMIN_PASSWORD=/' -e '/^INIT_ADMIN_PASS=/d' "$f"
  fi
done
chown neodesk:neodesk /opt/NeoDeskConsole/.env
chmod 0600 /opt/NeoDeskConsole/.env

{
  echo "NeoDesk web console: https://${PUBLIC_HOST}:5443 (self-signed certificate; the port-3375 listener redirects there)"
  echo "Username: admin"
  if [[ "$ADMIN_GENERATED" == true ]]; then
    echo "Password: ${NEODESK_ADMIN_PASSWORD}"
  else
    echo "Password: the one set via var_neodesk_admin_password (not stored here)"
  fi
  echo "RustDesk client: ID server ${PUBLIC_HOST}, Relay server ${PUBLIC_HOST}:21117, API server ${PUBLIC_HOST}:21121 (plain HTTP by design)"
  if [[ -f /opt/neodesk/id_ed25519.pub ]]; then
    echo "Server public key: $(cat /opt/neodesk/id_ed25519.pub)"
  fi
  echo "Config: /opt/NeoDeskConsole/.env"
  echo "Logs: journalctl -u neodesk-server -f"
} >/root/neodesk.creds
chmod 0600 /root/neodesk.creds
msg_ok "Saved first sign-in details to ~/neodesk.creds (root-only)"

motd_ssh
customize
cleanup_lxc
