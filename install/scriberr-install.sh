#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rishikanthc/Scriberr

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  ffmpeg \
  git \
  unzip
msg_ok "Installed Dependencies"

case "$(uname -m)" in
x86_64)
  SCRIBERR_ARCH="x86_64"
  UV_ARCH="x86_64-unknown-linux-gnu"
  YTDLP_ASSET="yt-dlp_linux"
  DENO_ARCH="x86_64-unknown-linux-gnu"
  DENO_SHA256="96da89ab0779d69b8448930e5ec04b0313577a0efc6a7ed401e3fb01c5e8cf15"
  ;;
aarch64 | arm64)
  SCRIBERR_ARCH="arm64"
  UV_ARCH="aarch64-unknown-linux-gnu"
  YTDLP_ASSET="yt-dlp_linux_aarch64"
  DENO_ARCH="aarch64-unknown-linux-gnu"
  DENO_SHA256="30dea419548c4eb5c361b4fe4476332f65a8213518af757a316d1e902b413f44"
  ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

HTTPS_PROTO='=https'
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

latest_tag() {
  local release_url="$1"
  basename "$(curl -fsSLI --proto "$HTTPS_PROTO" --proto-redir "$HTTPS_PROTO" -o /dev/null -w '%{url_effective}' "$release_url")"
}

verify_sha256() {
  local expected="$1" file="$2" label="$3"
  if [[ -z "$expected" ]] || ! echo "${expected}  ${file}" | sha256sum -c --quiet -; then
    msg_error "Checksum verification failed for ${label}"
    exit 1
  fi
}

msg_info "Installing Scriberr"
SCRIBERR_TAG="${SCRIBERR_VERSION:-}"
if [[ -z "$SCRIBERR_TAG" ]]; then
  SCRIBERR_TAG=$(latest_tag "https://github.com/rishikanthc/Scriberr/releases/latest")
fi
SCRIBERR_ASSET="Scriberr_Linux_${SCRIBERR_ARCH}.tar.gz"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$SCRIBERR_ASSET" \
  "https://github.com/rishikanthc/Scriberr/releases/download/${SCRIBERR_TAG}/${SCRIBERR_ASSET}"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/checksums.txt" \
  "https://github.com/rishikanthc/Scriberr/releases/download/${SCRIBERR_TAG}/checksums.txt"
SCRIBERR_SHA256=$(awk -v asset="$SCRIBERR_ASSET" '$2 == asset {print $1}' "$WORK_DIR/checksums.txt")
verify_sha256 "$SCRIBERR_SHA256" "$WORK_DIR/$SCRIBERR_ASSET" "$SCRIBERR_ASSET"
mkdir -p /opt/scriberr "$WORK_DIR/scriberr"
tar -xzf "$WORK_DIR/$SCRIBERR_ASSET" -C "$WORK_DIR/scriberr"
install -m 0755 "$WORK_DIR/scriberr/scriberr" /opt/scriberr/scriberr
printf '%s\n' "$SCRIBERR_TAG" >/opt/scriberr/.version
msg_ok "Installed Scriberr ${SCRIBERR_TAG}"

# Scriberr builds its WhisperX/PyAnnote/Parakeet Python environments with uv
# at startup (mirrors upstream's Docker runtime dependencies).
msg_info "Installing uv"
UV_TAG=$(latest_tag "https://github.com/astral-sh/uv/releases/latest")
UV_ASSET="uv-${UV_ARCH}.tar.gz"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$UV_ASSET" \
  "https://github.com/astral-sh/uv/releases/download/${UV_TAG}/${UV_ASSET}"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/${UV_ASSET}.sha256" \
  "https://github.com/astral-sh/uv/releases/download/${UV_TAG}/${UV_ASSET}.sha256"
if ! (cd "$WORK_DIR" && sha256sum -c --quiet "${UV_ASSET}.sha256"); then
  msg_error "Checksum verification failed for ${UV_ASSET}"
  exit 1
fi
mkdir -p "$WORK_DIR/uv"
tar -xzf "$WORK_DIR/$UV_ASSET" -C "$WORK_DIR/uv"
install -m 0755 "$WORK_DIR/uv/uv-${UV_ARCH}/uv" /usr/local/bin/uv
install -m 0755 "$WORK_DIR/uv/uv-${UV_ARCH}/uvx" /usr/local/bin/uvx
msg_ok "Installed uv ${UV_TAG}"

msg_info "Installing yt-dlp"
YTDLP_TAG=$(latest_tag "https://github.com/yt-dlp/yt-dlp/releases/latest")
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$YTDLP_ASSET" \
  "https://github.com/yt-dlp/yt-dlp/releases/download/${YTDLP_TAG}/${YTDLP_ASSET}"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/SHA2-256SUMS" \
  "https://github.com/yt-dlp/yt-dlp/releases/download/${YTDLP_TAG}/SHA2-256SUMS"
YTDLP_SHA256=$(awk -v asset="$YTDLP_ASSET" '$2 == asset {print $1}' "$WORK_DIR/SHA2-256SUMS")
verify_sha256 "$YTDLP_SHA256" "$WORK_DIR/$YTDLP_ASSET" "$YTDLP_ASSET"
install -m 0755 "$WORK_DIR/$YTDLP_ASSET" /usr/local/bin/yt-dlp
msg_ok "Installed yt-dlp ${YTDLP_TAG}"

msg_info "Installing Deno"
DENO_VERSION="v2.9.9"
DENO_ASSET="deno-${DENO_ARCH}.zip"
curl -fsSL --proto "$HTTPS_PROTO" --tlsv1.2 --retry 3 -o "$WORK_DIR/$DENO_ASSET" \
  "https://dl.deno.land/release/${DENO_VERSION}/${DENO_ASSET}"
verify_sha256 "$DENO_SHA256" "$WORK_DIR/$DENO_ASSET" "$DENO_ASSET"
mkdir -p "$WORK_DIR/deno"
unzip -q -o "$WORK_DIR/$DENO_ASSET" -d "$WORK_DIR/deno"
install -m 0755 "$WORK_DIR/deno/deno" /usr/local/bin/deno
msg_ok "Installed Deno ${DENO_VERSION}"

msg_info "Setting Up Scriberr User and Data"
if ! id -u scriberr >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/scriberr --shell /usr/sbin/nologin scriberr
fi
mkdir -p \
  /opt/scriberr/data/uploads \
  /opt/scriberr/data/transcripts \
  /opt/scriberr/data/temp \
  /opt/scriberr/whisperx-env \
  /var/lib/scriberr
chown -R scriberr:scriberr /opt/scriberr/data /opt/scriberr/whisperx-env /var/lib/scriberr
chmod 0750 /opt/scriberr/data /opt/scriberr/data/uploads /opt/scriberr/data/transcripts \
  /opt/scriberr/data/temp /opt/scriberr/whisperx-env /var/lib/scriberr
msg_ok "Set Up Scriberr User and Data"

msg_info "Configuring Scriberr"
cat <<'EOF' >/opt/scriberr/scriberr.env
# Scriberr settings. Apply changes with: systemctl restart scriberr
# SECURITY: HOST stays on loopback until the installer has created the
# initial admin account (upstream v1.2.0 allows registration while zero
# users exist, so binding 0.0.0.0 first would let anyone on the network
# claim the admin). The installer flips this to 0.0.0.0 afterwards.
HOST=127.0.0.1
PORT=8080
APP_ENV=production
# Cookies are Secure by default in production, which breaks login over plain
# HTTP on a LAN address. Set true when served over HTTPS.
SECURE_COOKIES=false
DATABASE_PATH=/opt/scriberr/data/scriberr.db
UPLOAD_DIR=/opt/scriberr/data/uploads
TRANSCRIPTS_DIR=/opt/scriberr/data/transcripts
WHISPERX_ENV=/opt/scriberr/whisperx-env
JWT_SECRET_FILE=/opt/scriberr/data/jwt_secret
HOME=/var/lib/scriberr
UV_PYTHON=3.11
UV_PYTHON_DOWNLOADS=auto
EOF
chmod 0644 /opt/scriberr/scriberr.env
msg_ok "Configured Scriberr"

# Pre-install the managed CPython the model environments run on, so the first
# service start does not depend on a system Python version.
msg_info "Pre-installing Python 3.11 for Scriberr"
runuser -u scriberr -- env HOME=/var/lib/scriberr UV_PYTHON_DOWNLOADS=auto \
  /usr/local/bin/uv python install 3.11
msg_ok "Pre-installed Python 3.11"

# --- Initial admin bootstrap (loopback only) --------------------------------
# Upstream Scriberr v1.2.0 has no seed-admin environment variable: the first
# account is created through POST /api/v1/auth/register, which is open only
# while zero users exist (GET /api/v1/auth/registration-status reports
# registration_enabled). The service therefore starts on 127.0.0.1, the
# installer registers a generated admin locally, and only then is HOST
# flipped to 0.0.0.0 — so the zero-user window is never reachable from the
# network. SCRIBERR_BOOTSTRAP_TIMEOUT (seconds) bounds the readiness wait
# for the first start, which builds the Python environments before the web
# server begins listening.
SCRIBERR_ADMIN_USER="admin"
SCRIBERR_BOOTSTRAP_URL="http://127.0.0.1:8080"
# Set to 1 by scriberr_bootstrap_admin once the installer's own registration
# has created (or confirmed) an account; used only to word the failure
# recovery instructions honestly.
_SCRIBERR_ADMIN_ACCOUNT_EXISTS=0

# Echoes nothing; returns 0 when registration is open, 2 when an account
# already exists, 1 when the service has not answered (yet). $1 optionally
# bounds the request (-m seconds); defaults to 10.
scriberr_registration_state() {
  local resp rc=0 curl_timeout="${1:-10}"
  [[ "$curl_timeout" =~ ^[0-9]+$ ]] && ((curl_timeout > 0)) || curl_timeout=10
  resp=$(curl -fsS -m "$curl_timeout" "$SCRIBERR_BOOTSTRAP_URL/api/v1/auth/registration-status" 2>/dev/null) || rc=$?
  if [[ $rc -ne 0 ]]; then
    return 1
  fi
  if printf '%s' "$resp" | grep -Eq '"registration_enabled"[[:space:]]*:[[:space:]]*true'; then
    return 0
  fi
  if printf '%s' "$resp" | grep -Eq '"registration_enabled"[[:space:]]*:[[:space:]]*false'; then
    return 2
  fi
  return 1
}

# Polls until registration opens (0), an account already exists (2), or the
# SCRIBERR_BOOTSTRAP_TIMEOUT budget is exhausted (1). The budget is a
# wall-clock deadline (SECONDS): request time counts against it, and each
# request/sleep is bounded by the time remaining so a slow service cannot
# stretch the wait past the configured timeout.
scriberr_wait_for_registration() {
  local timeout="${SCRIBERR_BOOTSTRAP_TIMEOUT:-1800}" deadline rc=1 remaining poll_sleep
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=1800
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    remaining=$((deadline - SECONDS))
    rc=0
    scriberr_registration_state "$remaining" || rc=$?
    if [[ $rc -ne 1 ]]; then
      return "$rc"
    fi
    remaining=$((deadline - SECONDS))
    ((remaining > 0)) || break
    poll_sleep=5
    ((poll_sleep > remaining)) && poll_sleep=$remaining
    sleep "$poll_sleep"
  done
  return 1
}

scriberr_verify_admin_login() {
  local password="$1" code=''
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -X POST \
    "$SCRIBERR_BOOTSTRAP_URL/api/v1/auth/login" \
    -H 'Content-Type: application/json' \
    -d "{\"username\":\"${SCRIBERR_ADMIN_USER}\",\"password\":\"${password}\"}") || true
  [[ "$code" == "200" ]]
}

# Creates the initial admin over loopback. Returns non-zero without ever
# exposing the service if anything fails; the caller must then abort the
# install (leaving HOST=127.0.0.1) instead of flipping the bind.
scriberr_bootstrap_admin() {
  local password http_code wait_rc=0 state_rc=0
  _SCRIBERR_ADMIN_ACCOUNT_EXISTS=0
  password=$(openssl rand -hex 24) || return 1
  [[ -n "$password" ]] || return 1

  # Persist the generated credentials (0600) before registering, so the
  # password is recoverable even if a later step fails. One checked printf
  # writes the whole file under a restrictive umask; the redirect itself
  # must live INSIDE the subshell — a redirect on the subshell is opened
  # by the parent shell (with the parent's umask, typically 0644) before
  # 'umask 077' ever runs. Both the write and the chmod must succeed, and
  # both credential lines must be present, before registration proceeds —
  # a partial write must never register an account whose password was not
  # saved. (errexit is off inside 'if !', so every step here is explicitly
  # checked.)
  (umask 077 && printf '%s\n' \
    "Scriberr initial administrator (created by the installer)" \
    "Username: ${SCRIBERR_ADMIN_USER}" \
    "Password: ${password}" \
    "Change this password after the first login." >~/scriberr.creds) || return 1
  chmod 600 ~/scriberr.creds || return 1
  grep -qxF "Username: ${SCRIBERR_ADMIN_USER}" ~/scriberr.creds || return 1
  grep -qxF "Password: ${password}" ~/scriberr.creds || return 1

  msg_info "Waiting for Scriberr to accept the initial admin registration (loopback only)"
  scriberr_wait_for_registration || wait_rc=$?
  case "$wait_rc" in
  0) ;;
  2)
    _SCRIBERR_ADMIN_ACCOUNT_EXISTS=1
    msg_error "Scriberr already has a user account; refusing to guess its credentials."
    return 1
    ;;
  *)
    msg_error "Scriberr did not open registration before the bootstrap timeout."
    return 1
    ;;
  esac

  http_code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -X POST \
    "$SCRIBERR_BOOTSTRAP_URL/api/v1/auth/register" \
    -H 'Content-Type: application/json' \
    -d "{\"username\":\"${SCRIBERR_ADMIN_USER}\",\"password\":\"${password}\",\"confirmPassword\":\"${password}\"}") || true

  if [[ "$http_code" != "201" ]]; then
    # A 409 here means a previous attempt already created the account (for
    # example its response was lost); accept only if the generated password
    # from ~/scriberr.creds actually logs in.
    if ! scriberr_verify_admin_login "$password"; then
      # Distinguish "an account exists (maybe with an unknown password)"
      # from "no account was created" for the recovery instructions: only a
      # still-open registration proves no account exists.
      scriberr_registration_state || state_rc=$?
      if [[ "$state_rc" != "0" ]]; then
        _SCRIBERR_ADMIN_ACCOUNT_EXISTS=1
      fi
      msg_error "Initial admin registration failed (HTTP ${http_code:-000})."
      return 1
    fi
    _SCRIBERR_ADMIN_ACCOUNT_EXISTS=1
  elif ! scriberr_verify_admin_login "$password"; then
    # Registration returned 201, so the account now exists with the saved
    # password; registration is closed from here on.
    _SCRIBERR_ADMIN_ACCOUNT_EXISTS=1
    msg_error "Initial admin registration did not produce a working login."
    return 1
  fi
  _SCRIBERR_ADMIN_ACCOUNT_EXISTS=1
  msg_ok "Created initial Scriberr admin (see ~/scriberr.creds)"
}

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/scriberr.service
[Unit]
Description=Scriberr - self-hosted audio transcription
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=scriberr
Group=scriberr
WorkingDirectory=/opt/scriberr
EnvironmentFile=/opt/scriberr/scriberr.env
ExecStart=/opt/scriberr/scriberr
Restart=on-failure
RestartSec=10
TimeoutStartSec=infinity
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now scriberr
msg_ok "Created Service"

# The service is still bound to 127.0.0.1 here. Create the initial admin
# locally first; only a verified admin may trigger the 0.0.0.0 flip. On any
# bootstrap failure, abort with the service loopback-only rather than
# exposing a zero-user instance that anyone could claim as admin.
if ! scriberr_bootstrap_admin; then
  msg_error "Scriberr admin bootstrap failed; the service remains bound to 127.0.0.1 only."
  if [[ "$_SCRIBERR_ADMIN_ACCOUNT_EXISTS" == "1" ]]; then
    # An account already exists (registration is closed), so registering a
    # new one is impossible: try the saved generated credentials first.
    msg_error "An administrator account already exists. Try the credentials in ~/scriberr.creds first (cat ~/scriberr.creds) at http://127.0.0.1:8080."
    msg_error "If those do not work, reset the password (see the upstream Scriberr docs) while keeping the loopback bind. Only once a working login is verified: set HOST=0.0.0.0 in /opt/scriberr/scriberr.env and run: systemctl restart scriberr"
  else
    msg_error "No administrator account was created. Finish manually once the service is up: register via http://127.0.0.1:8080, then set HOST=0.0.0.0 in /opt/scriberr/scriberr.env and run: systemctl restart scriberr"
  fi
  exit 1
fi

msg_info "Exposing Scriberr on all network interfaces"
sed -i 's/^HOST=.*/HOST=0.0.0.0/' /opt/scriberr/scriberr.env
grep -q '^HOST=0\.0\.0\.0$' /opt/scriberr/scriberr.env
systemctl restart scriberr
msg_ok "Exposed Scriberr on 0.0.0.0:8080"

motd_ssh
customize
cleanup_lxc
