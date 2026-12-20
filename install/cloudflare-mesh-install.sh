#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://developers.cloudflare.com/mesh/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Cloudflare Mesh settings. All values can be preset for unattended installs.
#   CLOUDFLARE_MESH_TOKEN    Cloudflare Mesh node token (starts with
#                            eyJhIjoi; default: var_cloudflare_mesh_token
#                            from the ct script). Empty seeds a placeholder
#                            env file and leaves the service enabled but
#                            stopped until you set MESH_NODE_TOKEN.
# Cloudflare Mesh nodes run the proprietary Cloudflare One Client
# (cloudflare-mesh package from pkg.cloudflareclient.com, the GUI-less
# cloudflare-warp variant), which owns the warp-svc daemon and warp-cli.
# This installer adds Cloudflare's official deb822 APT repository, installs
# cloudflare-mesh, writes the native /usr/local/bin/cloudflare-mesh launcher,
# and manages enrollment via the mode-0600 env file. The node token is an
# operator secret, so it is never generated or printed: an existing mode-0600
# env file is preserved across reinstalls and updates.
CLOUDFLARE_MESH_TOKEN="${CLOUDFLARE_MESH_TOKEN:-${var_cloudflare_mesh_token:-}}"
CLOUDFLARE_MESH_ENV_FILE="/opt/cloudflare-mesh/cloudflare-mesh.env"
CLOUDFLARE_MESH_TOKEN_PLACEHOLDER="REPLACE_WITH_CLOUDFLARE_MESH_NODE_TOKEN"

# Read one KEY from the per-service env file without printing secrets.
cloudflare_mesh_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CLOUDFLARE_MESH_ENV_FILE" 2>/dev/null | tail -n 1
}

# Validate a supplied Cloudflare Mesh node token without ever echoing it.
cloudflare_mesh_token_valid() {
  local token="$1"
  if [[ -z "$token" ]]; then
    return 1
  fi
  case "$token" in
  "$CLOUDFLARE_MESH_TOKEN_PLACEHOLDER" | replace-with-*)
    return 1
    ;;
  *) ;;
  esac
  if [[ "${#token}" -gt 8192 ]]; then
    return 1
  fi
  case "$token" in
  '' | *[!A-Za-z0-9+/=._-]*)
    return 1
    ;;
  *)
    return 0
    ;;
  esac
}

# True when the env file is missing, empty, or still carries the seeded
# placeholder.
cloudflare_mesh_token_is_placeholder() {
  local token=""
  if [[ -s "$CLOUDFLARE_MESH_ENV_FILE" ]]; then
    token="$(cloudflare_mesh_env_value MESH_NODE_TOKEN)"
  fi
  case "$token" in
  '' | "$CLOUDFLARE_MESH_TOKEN_PLACEHOLDER" | replace-with-*)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

# Seed the per-service env file once (mode 0600); never overwrite an existing
# file so an operator token survives reinstalls and updates.
cloudflare_mesh_seed_env_file() {
  local token="$1"
  if [[ -s "$CLOUDFLARE_MESH_ENV_FILE" ]]; then
    return 0
  fi
  mkdir -p -- "$(dirname -- "$CLOUDFLARE_MESH_ENV_FILE")"
  (
    umask 077
    {
      printf '# Cloudflare Mesh service environment (systemd, mode 0600).\n'
      printf '# Apply edits with: systemctl restart cloudflare-mesh\n'
      printf '# Create the node in Cloudflare dashboard Networking > Mesh > Add node;\n'
      printf '# paste its connector token below (starts with eyJhIjoi).\n'
      printf '# Treat the token as a secret: anyone with it can register a host as this node.\n'
      if [[ -n "$token" ]]; then
        printf 'MESH_NODE_TOKEN=%s\n' "$token"
      else
        printf 'MESH_NODE_TOKEN=%s\n' "$CLOUDFLARE_MESH_TOKEN_PLACEHOLDER"
      fi
    } >"$CLOUDFLARE_MESH_ENV_FILE"
  )
  chmod 600 "$CLOUDFLARE_MESH_ENV_FILE"
}

# Bounded local daemon probe: warp-cli talks to the local warp-svc daemon
# and reports Status update: Connected once the node is online.
cloudflare_mesh_health_once() {
  local out=""
  out="$(timeout 10 warp-cli --accept-tos status 2>/dev/null || true)"
  [[ "$out" == *"Status update: Connected"* ]]
}

cloudflare_mesh_wait_for_health() {
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if cloudflare_mesh_health_once; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -n "$CLOUDFLARE_MESH_TOKEN" ]]; then
  if ! cloudflare_mesh_token_valid "$CLOUDFLARE_MESH_TOKEN"; then
    msg_error "Invalid CLOUDFLARE_MESH_TOKEN value (expected the base64 Cloudflare Mesh node token; value not printed)"
    exit 1
  fi
fi

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  gnupg
msg_ok "Installed Dependencies"

msg_info "Installing Cloudflare Mesh client (upstream cloudflare-mesh package)"
setup_deb822_repo \
  "cloudflare-mesh" \
  "https://pkg.cloudflareclient.com/pubkey.gpg" \
  "https://pkg.cloudflareclient.com/" \
  "$(get_os_info codename)" \
  "main"
$STD apt install -y cloudflare-mesh
if ! command -v warp-cli >/dev/null 2>&1; then
  msg_error "The upstream cloudflare-mesh package did not provide warp-cli; check the Cloudflare apt repository and retry."
  exit 1
fi
if [[ ! -c /dev/net/tun ]]; then
  msg_error "TUN device /dev/net/tun is missing; recreate the container with var_tun=yes (TUN passthrough, unprivileged is fine)."
  exit 1
fi
msg_ok "Installed Cloudflare Mesh client ($(warp-cli --version 2>/dev/null | head -n 1 || printf 'version probe failed'))"

msg_info "Installing native Cloudflare Mesh launcher"
cat <<'LAUNCHER' >/usr/local/bin/cloudflare-mesh
#!/usr/bin/env bash
set -euo pipefail

CLOUDFLARE_MESH_ENV_FILE="${CLOUDFLARE_MESH_ENV_FILE:-/opt/cloudflare-mesh/cloudflare-mesh.env}"

cloudflare_mesh_usage() {
  cat <<'USAGE'
Usage: cloudflare-mesh [start|status|connect|disconnect|registration-show|registration-delete|--version|--help]

Runs a Cloudflare Mesh node through the OS-installed proprietary
Cloudflare One Client (cloudflare-mesh package from pkg.cloudflareclient.com).
start reads MESH_NODE_TOKEN from the private mode-0600 env file, registers
once via warp-cli --accept-tos connector new, connects, and follows
warp-cli --listen.
USAGE
}

cloudflare_mesh_load_env_file() {
  local env_file="$1" line key val mode
  if [[ ! -f "$env_file" ]]; then
    printf 'cloudflare-mesh: MESH_NODE_TOKEN is not set and env file not found: %s\n' "$env_file" >&2
    return 1
  fi
  mode="$(stat -c '%a' -- "$env_file" 2>/dev/null || true)"
  if [[ "${mode: -2}" != "00" ]]; then
    printf 'cloudflare-mesh: env file must not be group/world accessible (chmod 600 %s)\n' "$env_file" >&2
    return 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ "$line" != *=* ]]; then
      printf 'cloudflare-mesh: invalid line in %s (expected MESH_NODE_TOKEN=value)\n' "$env_file" >&2
      return 1
    fi
    key="${line%%=*}"
    val="${line#*=}"
    if [[ "$key" != "MESH_NODE_TOKEN" ]]; then
      printf 'cloudflare-mesh: unsupported variable in %s: %s\n' "$env_file" "$key" >&2
      return 1
    fi
    MESH_NODE_TOKEN="$val"
  done <"$env_file"
  if [[ -z "${MESH_NODE_TOKEN:-}" ]]; then
    printf 'cloudflare-mesh: MESH_NODE_TOKEN is empty in %s\n' "$env_file" >&2
    return 1
  fi
  export MESH_NODE_TOKEN
}

cloudflare_mesh_validate_token() {
  local token="$1"
  if [[ -z "$token" ]]; then
    printf 'cloudflare-mesh: MESH_NODE_TOKEN is empty\n' >&2
    return 1
  fi
  if [[ "$token" == "REPLACE_WITH_CLOUDFLARE_MESH_NODE_TOKEN" || "$token" == replace-with-* ]]; then
    printf 'cloudflare-mesh: MESH_NODE_TOKEN still holds the placeholder\n' >&2
    return 1
  fi
  if [[ "${#token}" -gt 8192 ]]; then
    printf 'cloudflare-mesh: MESH_NODE_TOKEN is too long\n' >&2
    return 1
  fi
  case "$token" in
  *[!A-Za-z0-9+/=._-]*)
    printf 'cloudflare-mesh: MESH_NODE_TOKEN contains unexpected characters\n' >&2
    return 1
    ;;
  *) ;;
  esac
  return 0
}

cloudflare_mesh_require_warp_cli() {
  if ! command -v warp-cli >/dev/null 2>&1; then
    printf 'cloudflare-mesh: warp-cli not found on PATH\n' >&2
    return 1
  fi
}

case "${1:-start}" in
-h | --help | help)
  cloudflare_mesh_usage
  exit 0
  ;;
--version | version)
  ver="$(dpkg-query -W -f='${Version}' cloudflare-mesh 2>/dev/null || printf 'unknown')"
  printf 'cloudflare-mesh %s (native Cloudflare One Client wrapper)\n' "$ver"
  exit 0
  ;;
*) ;;
esac

cloudflare_mesh_require_warp_cli

case "${1:-start}" in
start)
  if [[ -z "${MESH_NODE_TOKEN:-}" ]]; then
    cloudflare_mesh_load_env_file "$CLOUDFLARE_MESH_ENV_FILE"
  fi
  cloudflare_mesh_validate_token "${MESH_NODE_TOKEN:-}"
  export MESH_NODE_TOKEN
  if ! timeout 15 warp-cli --accept-tos registration show >/dev/null 2>&1; then
    timeout 60 warp-cli --accept-tos connector new "$MESH_NODE_TOKEN"
  fi
  timeout 30 warp-cli --accept-tos connect
  exec warp-cli --accept-tos --listen
  ;;
status)
  exec warp-cli --accept-tos status
  ;;
connect)
  exec warp-cli --accept-tos connect
  ;;
disconnect)
  exec warp-cli --accept-tos disconnect
  ;;
registration-show)
  exec warp-cli --accept-tos registration show
  ;;
registration-delete)
  exec warp-cli --accept-tos registration delete
  ;;
*)
  printf 'cloudflare-mesh: unknown command: %s (try --help)\n' "$1" >&2
  exit 2
  ;;
esac
LAUNCHER
chmod 0755 /usr/local/bin/cloudflare-mesh
msg_ok "Installed native Cloudflare Mesh launcher ($(/usr/local/bin/cloudflare-mesh --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Cloudflare Mesh service environment"
if [[ -s "$CLOUDFLARE_MESH_ENV_FILE" ]]; then
  msg_info "Existing ${CLOUDFLARE_MESH_ENV_FILE} preserved; token not regenerated"
else
  cloudflare_mesh_seed_env_file "$CLOUDFLARE_MESH_TOKEN"
  msg_ok "Seeded ${CLOUDFLARE_MESH_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$CLOUDFLARE_MESH_ENV_FILE"
if ! cloudflare_mesh_token_is_placeholder; then
  existing_token="$(cloudflare_mesh_env_value MESH_NODE_TOKEN)"
  if ! cloudflare_mesh_token_valid "$existing_token"; then
    unset existing_token
    msg_error "MESH_NODE_TOKEN in ${CLOUDFLARE_MESH_ENV_FILE} is invalid; replace it with the Cloudflare Mesh node token from the dashboard (value not printed)."
    exit 1
  fi
  unset existing_token
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/cloudflare-mesh.service
[Unit]
Description=Cloudflare Mesh node connector (Cloudflare One Client wrapper)
After=network-online.target warp-svc.service
Wants=network-online.target warp-svc.service

[Service]
Type=simple
Environment=CLOUDFLARE_MESH_ENV_FILE=${CLOUDFLARE_MESH_ENV_FILE}
ExecStart=/usr/local/bin/cloudflare-mesh start
WorkingDirectory=/opt/cloudflare-mesh
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
if ! systemctl enable -q warp-svc; then
  msg_error "warp-svc.service is missing; the upstream cloudflare-mesh package did not install its daemon."
  exit 1
fi
systemctl enable -q cloudflare-mesh
if cloudflare_mesh_token_is_placeholder; then
  msg_ok "Created Service (enabled, not started: MESH_NODE_TOKEN placeholder still in place)"
  msg_info "Edit ${CLOUDFLARE_MESH_ENV_FILE} (mode 0600) and set MESH_NODE_TOKEN to your Cloudflare Mesh node token, then run: systemctl restart warp-svc cloudflare-mesh"
else
  systemctl restart warp-svc
  systemctl restart cloudflare-mesh
  msg_ok "Created Service"
  msg_info "Waiting for Cloudflare Mesh Connected probe"
  if ! cloudflare_mesh_wait_for_health; then
    msg_error "Cloudflare Mesh did not report Connected within 120 seconds via warp-cli status. Check: journalctl -u warp-svc -u cloudflare-mesh"
    exit 1
  fi
  msg_ok "Cloudflare Mesh health probe passed (warp-cli status: Connected)"
fi

msg_info "Note: the node token is an operator secret stored only in ${CLOUDFLARE_MESH_ENV_FILE} (mode 0600); the installer never prints it and preserves the file across reinstalls and updates. Back it up with your Cloudflare Mesh node identity."
msg_info "Note: Cloudflare Mesh opens no local listening port; use a MASQUE Mesh-node device profile routing 100.96.0.0/12, keep /dev/net/tun passed through, and do not run this node in the same container as cloudflared. For CIDR routes enable forwarding with sysctl -p on /etc/sysctl.d/99-zzz-cloudflare-warp-connector.conf (plain sysctl --system fails in unprivileged CTs)."
msg_info "Note: the upstream Cloudflare One Client is proprietary/closed-source (Debian License: unknown, Cloudflare terms); update it via /usr/bin/update (APT upgrade + restart + Connected probe)."

motd_ssh
customize
cleanup_lxc
