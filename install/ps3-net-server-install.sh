#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/aldostools/webMAN-MOD
# Upstream: https://github.com/aldostools/ps3netsrv (standalone ps3netsrv;
# its Linux builds are also shipped with webMAN-MOD, the repo named in
# issue #306, so this script installs that official release build.)

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. PS3NETSRV_SHA256 is the SHA-256 of
# ps3netsrv_${PS3NETSRV_RELEASE}_linux.zip from the aldostools/ps3netsrv
# release; overriding the release requires overriding the checksum too.
PS3NETSRV_RELEASE="${PS3NETSRV_RELEASE:-20261110}"
PS3NETSRV_SHA256="${PS3NETSRV_SHA256:-47b8cb4dfdd6aabad011cefaf4e27e36e4f2d3d4e796b76472fc0b86b296b081}"
CONTENT_DIR="${var_ps3netsrv_content_dir:-${PS3NETSRV_CONTENT_DIR:-/srv/ps3netsrv}}"
PORT="${var_ps3netsrv_port:-${PS3NETSRV_PORT:-38008}}"
WHITELIST="${var_ps3netsrv_whitelist:-${PS3NETSRV_WHITELIST:-}}"

# --- Validate inputs before any download or filesystem write -----------------
if [[ "$(uname -m)" != "x86_64" ]]; then
  msg_error "ps3netsrv only publishes amd64 Linux builds; this host is $(uname -m)."
  exit 1
fi

if [[ ! "$PS3NETSRV_RELEASE" =~ ^[0-9]+[a-z]?$ ]]; then
  msg_error "Invalid PS3NETSRV_RELEASE '${PS3NETSRV_RELEASE}'."
  exit 1
fi

if [[ ! "$PS3NETSRV_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Invalid PS3NETSRV_SHA256 (must be 64 lowercase hex characters)."
  exit 1
fi

# Canonicalize first so spellings like "/." or "/a/.." resolve before any
# comparison: they must not slip past the root check below and end up
# chowned / used as ExecStart's content root.
if [[ "$CONTENT_DIR" != /* ]]; then
  msg_error "Invalid content directory '${CONTENT_DIR}' (must be an absolute path other than /)."
  exit 1
fi
CONTENT_DIR="$(realpath -m "$CONTENT_DIR")" || {
  msg_error "Invalid content directory '${CONTENT_DIR}' (could not canonicalize path)."
  exit 1
}
if [[ "$CONTENT_DIR" == "/" ]] ||
  [[ ! "$CONTENT_DIR" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
  msg_error "Invalid content directory '${CONTENT_DIR}' (must be an absolute path other than /)."
  exit 1
fi
# The service unit sets PrivateTmp=true, which gives it private /tmp and
# /var/tmp namespaces; a library stored there would be invisible to it.
if [[ "$CONTENT_DIR" == "/tmp" || "$CONTENT_DIR" == "/var/tmp" ||
  "$CONTENT_DIR" == /tmp/* || "$CONTENT_DIR" == /var/tmp/* ]]; then
  msg_error "Invalid content directory '${CONTENT_DIR}' (must not be under /tmp or /var/tmp; the service's PrivateTmp=true namespace cannot see it)."
  exit 1
fi

if [[ ! "$PORT" =~ ^[0-9]+$ ]] || ((10#$PORT < 1024 || 10#$PORT > 65535)); then
  msg_error "Invalid port '${PORT}' (must be 1024-65535; ps3netsrv rejects lower ports on Linux)."
  exit 1
fi
PORT=$((10#$PORT))

if [[ -n "$WHITELIST" ]]; then
  if [[ ! "$WHITELIST" =~ ^(\*|[0-9]{1,3})(\.(\*|[0-9]{1,3})){3}$ ]]; then
    msg_error "Invalid whitelist '${WHITELIST}' (expected e.g. 192.168.1.*)."
    exit 1
  fi
  IFS='.' read -r -a WHITELIST_PARTS <<<"$WHITELIST"
  # ps3netsrv widens a pattern into one numeric range (fixed octets set the
  # lower bound, each "*" sets its byte to 0xFF in the upper bound), so a
  # wildcard before a fixed octet (e.g. 192.*.1.*) would admit addresses
  # whose fixed octets differ. Only trailing wildcards (192.168.1.*) mean
  # the intended subnet.
  seen_wildcard=0
  for octet in "${WHITELIST_PARTS[@]}"; do
    if [[ "$octet" == "*" ]]; then
      seen_wildcard=1
      continue
    fi
    if ((seen_wildcard)); then
      msg_error "Invalid whitelist '${WHITELIST}' (wildcards must be trailing octets, e.g. 192.168.1.*)."
      exit 1
    fi
    if ((10#$octet > 255)); then
      msg_error "Invalid whitelist '${WHITELIST}' (octets must be 0-255 or *)."
      exit 1
    fi
  done
  # A zero first octet makes upstream's numeric lower bound 0, and its
  # if(whitelist_start) guard then disables filtering entirely, so e.g.
  # 0.0.0.* would admit any client. Reject it; the explicit allow-all
  # *.*.*.* remains the way to say "no restriction".
  if [[ "$WHITELIST" != "*.*.*.*" && "${WHITELIST_PARTS[0]}" != "*" ]] &&
    ((10#${WHITELIST_PARTS[0]} == 0)); then
    msg_error "Invalid whitelist '${WHITELIST}' (a leading 0 octet disables filtering upstream; use *.*.*.* for allow-all)."
    exit 1
  fi
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  unzip
msg_ok "Installed Dependencies"

msg_info "Downloading PS3 NET Server ${PS3NETSRV_RELEASE}"
WORK_DIR=$(mktemp -d)
# mktemp honors TMPDIR, which may be relative: canonicalize before any
# cd so "$WORK_DIR/..." paths (staged binary, validate log) keep
# resolving to the work directory after the probe's cd.
WORK_DIR="$(realpath "$WORK_DIR")"
ZIP="${WORK_DIR}/ps3netsrv_${PS3NETSRV_RELEASE}_linux.zip"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  -o "$ZIP" "https://github.com/aldostools/ps3netsrv/releases/download/${PS3NETSRV_RELEASE}/ps3netsrv_${PS3NETSRV_RELEASE}_linux.zip"
if ! printf '%s  %s\n' "$PS3NETSRV_SHA256" "$ZIP" | sha256sum -c --quiet -; then
  msg_error "Downloaded ps3netsrv archive does not match its pinned SHA-256."
  rm -rf "$WORK_DIR"
  exit 1
fi
msg_ok "Downloaded PS3 NET Server ${PS3NETSRV_RELEASE}"

msg_info "Installing PS3 NET Server binary"
$STD unzip -q -o "$ZIP" -d "$WORK_DIR/extracted"
DEB="${WORK_DIR}/extracted/ps3netsrv_${PS3NETSRV_RELEASE}/ps3netsrv_debian-latest_amd64.deb"
if [[ ! -f "$DEB" ]]; then
  msg_error "Debian package not found inside the downloaded archive."
  rm -rf "$WORK_DIR"
  exit 1
fi
mkdir -p "$WORK_DIR/deb"
dpkg-deb -x "$DEB" "$WORK_DIR/deb"
BINARY="${WORK_DIR}/deb/usr/local/bin/ps3netsrv"
if [[ ! -x "$BINARY" ]]; then
  msg_error "ps3netsrv binary not found inside the downloaded archive."
  rm -rf "$WORK_DIR"
  exit 1
fi
install -m 0755 "$BINARY" /usr/local/bin/ps3netsrv
msg_ok "Installed PS3 NET Server binary"

msg_info "Validating ps3netsrv binary"
VALIDATE_LOG="${WORK_DIR}/validate.log"
# ps3netsrv has no --help flag: with no arguments it prints usage (including
# its build number) and exits non-zero. </dev/null ends its "Press ENTER"
# prompt immediately; the checksum above already pins the exact bytes.
(cd "$WORK_DIR" && timeout 5 /usr/local/bin/ps3netsrv </dev/null >"$VALIDATE_LOG" 2>&1) || true
if ! grep -q "Usage:" "$VALIDATE_LOG" || ! grep -q "build ${PS3NETSRV_RELEASE}" "$VALIDATE_LOG"; then
  msg_error "Installed ps3netsrv binary did not run as expected."
  rm -rf "$WORK_DIR"
  exit 1
fi
rm -rf "$WORK_DIR"
msg_ok "Validated ps3netsrv binary"

msg_info "Creating ps3netsrv user and content directory"
if ! id ps3netsrv >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --home-dir "$CONTENT_DIR" --shell /usr/sbin/nologin ps3netsrv
fi
mkdir -p "$CONTENT_DIR/PS3ISO" "$CONTENT_DIR/GAMES" "$CONTENT_DIR/PSXISO"
# Deliberately not recursive: CONTENT_DIR may be a bind-mounted game library,
# and recursively changing ownership could alter a host filesystem.
chown ps3netsrv:ps3netsrv "$CONTENT_DIR" "$CONTENT_DIR/PS3ISO" "$CONTENT_DIR/GAMES" "$CONTENT_DIR/PSXISO"
msg_ok "Created ps3netsrv user and content directory"

msg_info "Creating Service"
EXEC_START="/usr/local/bin/ps3netsrv ${CONTENT_DIR} ${PORT}"
if [[ -n "$WHITELIST" ]]; then
  EXEC_START="${EXEC_START} ${WHITELIST}"
fi
cat <<EOF >/etc/systemd/system/ps3netsrv.service
[Unit]
Description=PS3 NET Server (ps3netsrv)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ps3netsrv
Group=ps3netsrv
ExecStart=${EXEC_START}
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now ps3netsrv
for attempt in 1 2 3 4 5; do
  if systemctl is-active --quiet ps3netsrv; then
    break
  fi
  sleep 1
done
if ! systemctl is-active --quiet ps3netsrv; then
  msg_error "ps3netsrv service failed to start. Check: journalctl -u ps3netsrv"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
