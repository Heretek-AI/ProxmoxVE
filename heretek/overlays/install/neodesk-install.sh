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

neodesk_is_utf8_cont() {
  [[ "$1" -ge 128 && "$1" -le 191 ]]
}

# Length of $1 in UTF-16 code units, counted the way upstream's
# PasswordLength counts (neodesk-server/auth/password_rule.go): a BMP
# character counts 1, an astral character (4-byte UTF-8) counts 2, and a
# byte that is not valid UTF-8 counts 1, as Go's range reports it.
neodesk_utf16_units() {
  local s="$1"
  # Decimal byte tokens, one per input byte (od wraps lines, so a
  # single read would truncate long inputs).
  local -a bytes=()
  local tok
  for tok in $(printf '%s' "$s" | od -v -An -tu1); do
    bytes+=("$tok")
  done
  local units=0 i=0 n=${#bytes[@]}
  local b0 b1 b2 b3 lo hi
  while [[ $i -lt $n ]]; do
    b0="${bytes[i]}"
    if [[ $b0 -lt 128 ]]; then
      units=$((units + 1))
      i=$((i + 1))
    elif [[ $b0 -ge 194 && $b0 -le 223 && $((i + 1)) -lt $n ]] &&
      neodesk_is_utf8_cont "${bytes[i + 1]}"; then
      units=$((units + 1))
      i=$((i + 2))
    elif [[ $b0 -ge 224 && $b0 -le 239 && $((i + 2)) -lt $n ]]; then
      b1="${bytes[i + 1]}"
      b2="${bytes[i + 2]}"
      lo=128
      hi=191
      if [[ $b0 -eq 224 ]]; then
        lo=160
      elif [[ $b0 -eq 237 ]]; then
        hi=159
      fi
      if [[ $b1 -ge $lo && $b1 -le $hi ]] && neodesk_is_utf8_cont "$b2"; then
        units=$((units + 1))
        i=$((i + 3))
      else
        units=$((units + 1))
        i=$((i + 1))
      fi
    elif [[ $b0 -ge 240 && $b0 -le 244 && $((i + 3)) -lt $n ]]; then
      b1="${bytes[i + 1]}"
      b2="${bytes[i + 2]}"
      b3="${bytes[i + 3]}"
      lo=128
      hi=191
      if [[ $b0 -eq 240 ]]; then
        lo=144
      elif [[ $b0 -eq 244 ]]; then
        hi=143
      fi
      if [[ $b1 -ge $lo && $b1 -le $hi ]] &&
        neodesk_is_utf8_cont "$b2" && neodesk_is_utf8_cont "$b3"; then
        units=$((units + 2))
        i=$((i + 4))
      else
        units=$((units + 1))
        i=$((i + 1))
      fi
    else
      units=$((units + 1))
      i=$((i + 1))
    fi
  done
  printf '%s\n' "$units"
}

# Whether $1 must be quoted to read back unchanged from a dotenv file,
# mirroring upstream EnvValue (neodesk-server/console/serverinfo/
# envmerge.go): an unquoted value reads back as-is unless it carries
# leading/trailing white space, a space or tab followed by '#' (a
# comment), or is itself a quoted value.
neodesk_env_needs_quote() {
  local value="$1"
  case "$value" in
  *$'\n'* | *$'\r'* | *" #"* | *$'\t#'*)
    return 0
    ;;
  esac
  # Leading/trailing JavaScript white space: the ASCII set plus the
  # Unicode spaces upstream's jsTrim removes (CR/LF handled above).
  local -a ws=(
    ' ' $'\t' $'\v' $'\f'
    $'\xc2\xa0' $'\xe1\x9a\x80'
    $'\xe2\x80\x80' $'\xe2\x80\x81' $'\xe2\x80\x82' $'\xe2\x80\x83'
    $'\xe2\x80\x84' $'\xe2\x80\x85' $'\xe2\x80\x86' $'\xe2\x80\x87'
    $'\xe2\x80\x88' $'\xe2\x80\x89' $'\xe2\x80\x8a'
    $'\xe2\x80\xa8' $'\xe2\x80\xa9' $'\xe2\x80\xaf'
    $'\xe2\x81\x9f' $'\xe3\x80\x80' $'\xef\xbb\xbf'
  )
  local p
  for p in "${ws[@]}"; do
    if [[ "$value" == "$p"* || "$value" == *"$p" ]]; then
      return 0
    fi
  done
  # A quoted value (after any leading ASCII white space, already covered
  # above for the Unicode spaces): EnvValue returns the unquoted inner
  # text when only white space or a '#' comment follows the closing
  # quote, which differs from the value as written.
  local s="$value" first rest before after ch
  local -a lead=(' ' $'\t' $'\v' $'\f' $'\r' $'\n')
  local stripped=1
  while [[ $stripped -eq 1 ]]; do
    stripped=0
    for p in "${lead[@]}"; do
      if [[ "$s" == "$p"* ]]; then
        s="${s:1}"
        stripped=1
      fi
    done
  done
  first="${s:0:1}"
  rest="${s:1}"
  if [[ "$first" == "'" ]]; then
    case "$rest" in
    *"'"*)
      before="${rest%%\'*}"
      after="${rest:$((${#before} + 1))}"
      while [[ "$after" == ' '* || "$after" == $'\t'* ]]; do
        after="${after:1}"
      done
      if [[ -z "$after" || "$after" == '#'* ]]; then
        return 0
      fi
      ;;
    esac
  elif [[ "$first" == '"' ]]; then
    local j closed=0
    after=""
    for ((j = 0; j < ${#rest}; j++)); do
      ch="${rest:j:1}"
      if [[ "$ch" == '\' ]]; then
        j=$((j + 1))
        continue
      fi
      if [[ "$ch" == '"' ]]; then
        closed=1
        after="${rest:$((j + 1))}"
        break
      fi
    done
    if [[ $closed -eq 1 ]]; then
      while [[ "$after" == ' '* || "$after" == $'\t'* ]]; do
        after="${after:1}"
      done
      if [[ -z "$after" || "$after" == '#'* ]]; then
        return 0
      fi
    fi
  fi
  return 1
}

# $1 as an env file holds it so it reads back unchanged, mirroring
# upstream EnvQuote: as written when it reads back the same, else in
# double quotes with backslashes, double quotes and line breaks escaped
# as \\, \", \n and \r.
neodesk_env_quote() {
  local value="$1"
  if ! neodesk_env_needs_quote "$value"; then
    printf '%s' "$value"
    return 0
  fi
  local out='"' ch i
  local nl=$'\n' cr=$'\r'
  for ((i = 0; i < ${#value}; i++)); do
    ch="${value:i:1}"
    if [[ "$ch" == '\' ]]; then
      out+='\\'
    elif [[ "$ch" == '"' ]]; then
      out+='\"'
    elif [[ "$ch" == "$nl" ]]; then
      out+='\n'
    elif [[ "$ch" == "$cr" ]]; then
      out+='\r'
    else
      out+="$ch"
    fi
  done
  out+='"'
  printf '%s' "$out"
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

# Upstream's password rule is 8-128 UTF-16 units
# (neodesk-server/auth/password_rule.go). Enforce it before installing
# anything: on a rule break upstream silently substitutes a generated
# password for INIT_ADMIN_PASS at first start, and the installer would
# wrongly report that the supplied password applies.
if [[ -n "$NEODESK_ADMIN_PASSWORD" ]]; then
  PW_UNITS="$(neodesk_utf16_units "$NEODESK_ADMIN_PASSWORD")"
  if [[ "$PW_UNITS" -lt 8 || "$PW_UNITS" -gt 128 ]]; then
    msg_error "var_neodesk_admin_password must be 8-128 UTF-16 units (got ${PW_UNITS})"
    exit 1
  fi
fi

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
# The password goes through neodesk_env_quote (upstream EnvQuote): a
# value carrying a space-plus-# would otherwise be read back truncated
# at the comment, and upstream would substitute a generated password.
printf 'INIT_ADMIN_PASS=%s\n' "$(neodesk_env_quote "$NEODESK_ADMIN_PASSWORD")" >>/opt/NeoDeskConsole/.env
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

# Update helper used by `update_script` (see ct/neodesk.sh). It serializes
# updates with flock, re-downloads the signed release binary, verifies it
# the same way, swaps it in while keeping the previous binary for rollback,
# refreshes the configuration template and restarts the service. Any
# failure from stopping the service through the health check restores the
# previous binary and configuration and restarts the service.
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
command -v flock >/dev/null 2>&1 || fail "flock is required but not installed"

# Serialize updates: one exclusive lock, held from here until the script
# exits (configuration, restart, health checks and any rollback), so two
# direct invocations cannot overwrite each other's rollback binary.
# The lock lives in /run/lock, not BIN_DIR: BIN_DIR is writable by the
# neodesk service user, who could replace a lock file there with a
# symlink and have this root process truncate its target on open.
LOCK_DIR="/run/lock"
LOCK_FILE="${LOCK_DIR}/neodesk-update.lock"
mkdir -p "${LOCK_DIR}" || fail "Cannot create lock directory ${LOCK_DIR}"
[[ ! -L "${LOCK_FILE}" ]] || fail "Update lock ${LOCK_FILE} is a symlink; refusing"
[[ -w "${LOCK_DIR}" ]] || fail "Cannot maintain the update lock in ${LOCK_DIR}"
exec 9>"${LOCK_FILE}" || fail "Cannot open update lock ${LOCK_FILE}"
flock -n 9 || fail "Another neodesk-update is already running (lock ${LOCK_FILE})"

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

# Transaction state for the stop-to-healthy window below. Any failure
# once the service is stopped (binary backup, staging, swap,
# configuration refresh, permissions, restart or health check) exits
# through the trap, which restores the previous binary and
# configuration and restarts the service, instead of leaving NeoDesk
# stopped on the new binary. The previous binary is restored only when
# this run's backup completed; before that the live binary is untouched.
TXN_ACTIVE=0
BACKUP_DONE=0
ENV_BACKED_UP=0

rollback_and_restart() {
  echo "neodesk-update: update failed; rolling back" >&2
  if [[ "$BACKUP_DONE" == 1 && -f "${BIN}.prev" ]]; then
    if install -o neodesk -g neodesk -m 0755 "${BIN}.prev" "${BIN_DIR}/.neodesk-server.rollback" &&
      mv -f "${BIN_DIR}/.neodesk-server.rollback" "$BIN"; then
      echo "neodesk-update: restored previous binary" >&2
    else
      echo "neodesk-update: WARNING: could not restore previous binary from ${BIN}.prev" >&2
    fi
  fi
  if [[ "$ENV_BACKED_UP" == 1 && -f "${ENV_FILE}.pre-update" ]]; then
    if mv -f "${ENV_FILE}.pre-update" "$ENV_FILE"; then
      chown neodesk:neodesk "$ENV_FILE" || true
      chmod 0600 "$ENV_FILE" || true
    else
      echo "neodesk-update: WARNING: could not restore previous configuration ${ENV_FILE}" >&2
    fi
  else
    # No completed configuration backup to restore; drop any partial one.
    rm -f "${ENV_FILE}.pre-update" || true
  fi
  systemctl restart neodesk-server || systemctl start neodesk-server || true
}

on_exit() {
  local rc=$?
  trap - EXIT INT TERM
  if [[ "$TXN_ACTIVE" == 1 ]]; then
    rollback_and_restart
  fi
  rm -rf "${WORK:-}" || true
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
  local waited=0 port
  port="$(https_port)"
  while [[ $waited -lt 90 ]]; do
    if systemctl is-active --quiet neodesk-server 2>/dev/null &&
      curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:21114/api/health" 2>/dev/null &&
      curl -ksf -o /dev/null --max-time 3 "https://127.0.0.1:${port}/health" 2>/dev/null &&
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

# The console port the preserved configuration actually serves on: an
# operator may have edited HTTPS_PORT and restarted (the documented
# workflow), and the non-fresh merge keeps that setting. Fall back to
# the install default 5443 when it is unset or not a usable port.
https_port() {
  local port=""
  port="$(env_value HTTPS_PORT)"
  port="${port%%[[:space:]]*}"
  port="${port#\"}"
  port="${port%\"}"
  port="${port#\'}"
  port="${port%\'}"
  while [[ "$port" == 0?* ]]; do
    port="${port#0}"
  done
  if [[ "$port" =~ ^[0-9]+$ ]] && [[ "$port" -ge 1 && "$port" -le 65535 ]]; then
    echo "$port"
  else
    echo "5443"
  fi
}

echo "Stopping neodesk-server"
TXN_ACTIVE=1
systemctl stop neodesk-server

# Keep the running binary for rollback, then swap the new one in by rename.
cp -a "$BIN" "${BIN}.prev"
BACKUP_DONE=1
install -o neodesk -g neodesk -m 0755 "${WORK}/${ASSET}" "${BIN_DIR}/.neodesk-server.new"
mv -f "${BIN_DIR}/.neodesk-server.new" "$BIN"

# Refresh the configuration template (adds missing keys only; existing
# settings and generated secrets are preserved). Back the file up first
# so the trap can restore it when any step below fails.
if [[ -f "$ENV_FILE" ]]; then
  cp -a "$ENV_FILE" "${ENV_FILE}.pre-update"
  ENV_BACKED_UP=1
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
  fail "NeoDesk ${RELEASE} did not become healthy; previous binary restored"
fi

# Transaction committed (healthy on the new binary): disarm the
# rollback trap BEFORE deleting the configuration backup, so a signal
# in that window cannot restore the old binary while keeping the merged
# configuration (its backup would already be gone). Deleting the backup
# is post-commit cleanup.
TXN_ACTIVE=0
rm -f "${ENV_FILE}.pre-update" || true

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
