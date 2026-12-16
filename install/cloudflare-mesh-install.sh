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
#   CLOUDFLARE_MESH_VERSION  Tap wrapper package version (default:
#                            2026.9.3927.0, the version pinned by the
#                            homebrew-tap formula and pkg/packages.json).
#   CLOUDFLARE_MESH_TOKEN    Cloudflare Mesh node token (starts with
#                            eyJhIjoi; default: var_cloudflare_mesh_token
#                            from the ct script). Empty seeds a placeholder
#                            env file and leaves the service enabled but
#                            stopped until you set MESH_NODE_TOKEN.
#   TAP_ARCH                 Tap package arch (default: linux-x86_64, the
#                            only arch the standalone pipeline publishes
#                            for this package).
#   TAP_RELEASE_BASE         Tap release base override (default: the
#                            per-package cloudflare-mesh-latest rolling
#                            release).
# Cloudflare Mesh nodes run the proprietary Cloudflare One Client
# (cloudflare-mesh package from pkg.cloudflareclient.com, the GUI-less
# cloudflare-warp variant), which owns the warp-svc daemon and warp-cli.
# The homebrew-tap standalone package is a pure text-keg wrapper (shell
# launcher only, no Cloudflare binaries): the installer apt-installs the
# upstream client, downloads the wrapper through tap-pkg.func, and drives
# enrollment through the launcher. The node token is an operator secret, so
# it is never generated or printed: an existing mode-0600 env file is
# preserved across reinstalls and updates, and a supplied token is written
# once. A MASQUE Mesh-node device profile is required for hostname routes,
# IPv6 CIDR routes, and high availability; the node opens no listening
# socket (tap port 18106 is reserved only, configurable: false).
CLOUDFLARE_MESH_VERSION="${CLOUDFLARE_MESH_VERSION:-${var_cloudflare_mesh_version:-2026.9.3927.0}}"
CLOUDFLARE_MESH_TOKEN="${CLOUDFLARE_MESH_TOKEN:-${var_cloudflare_mesh_token:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
CLOUDFLARE_MESH_ENV_FILE="/opt/cloudflare-mesh/cloudflare-mesh.env"
CLOUDFLARE_MESH_TOKEN_PLACEHOLDER="REPLACE_WITH_CLOUDFLARE_MESH_NODE_TOKEN"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

if [[ ! "$CLOUDFLARE_MESH_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ || "$CLOUDFLARE_MESH_VERSION" == *".."* || "$CLOUDFLARE_MESH_VERSION" == "latest" ]]; then
  msg_error "Invalid CLOUDFLARE_MESH_VERSION value: $CLOUDFLARE_MESH_VERSION (expected an exact version such as 2026.9.3927.0)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed key names below.
cloudflare_mesh_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CLOUDFLARE_MESH_ENV_FILE" 2>/dev/null | tail -n 1
}

# Validate a supplied Cloudflare Mesh node token without ever echoing it.
# The dashboard connector token is base64 (starts with eyJhIjoi), so accept
# base64/base64url-ish characters plus . _ - and reject whitespace/control
# characters, over-long values, and the seeded placeholder.
cloudflare_mesh_token_valid() {
  local token="$1"
  if [[ -z "$token" ]]; then
    return 1
  fi
  case "$token" in
  "$CLOUDFLARE_MESH_TOKEN_PLACEHOLDER" | replace-with-*)
    return 1
    ;;
  *)
    ;;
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
# placeholder. Used to skip the Connected probe until the operator supplies
# a real node token.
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
# file so an operator token survives reinstalls and tap updates. The token is
# written without printing it; an empty token seeds the refusal placeholder.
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
# and reports Status update: Connected once the node is online. There is no
# listening port to probe (tap port 18106 is reserved-only).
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

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap.
cloudflare_mesh_rollback_and_probe() {
  if tap_pkg_rollback cloudflare-mesh; then
    ln -sf /opt/cloudflare-mesh/current/bin/cloudflare-mesh /usr/local/bin/cloudflare-mesh
    systemctl restart warp-svc cloudflare-mesh || true
    if cloudflare_mesh_token_is_placeholder; then
      msg_error "Rolled back to the previous Cloudflare Mesh version; service is waiting for a real MESH_NODE_TOKEN"
    elif cloudflare_mesh_wait_for_health; then
      msg_error "Rolled back to the previous Cloudflare Mesh version (Connected again); the update itself failed"
    else
      msg_error "Rollback version also failed the Connected probe; check journalctl -u warp-svc -u cloudflare-mesh"
    fi
  else
    msg_error "Rollback failed; check journalctl -u cloudflare-mesh"
  fi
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
  gnupg \
  jq \
  openssl \
  zstd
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

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (cloudflare-mesh-latest / cloudflare-mesh-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag unless
# the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
# Until the cloudflare-mesh standalone artifact is published this fails
# closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/cloudflare-mesh-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Cloudflare Mesh wrapper from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's latest resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"2026.9.3927.0":{"linux-x86_64":{...}}}}), so resolving latest
# finds no entry and fails closed. Keep the pin in step with homebrew-tap
# pkg/packages.json.
if ! tap_pkg_install cloudflare-mesh "$CLOUDFLARE_MESH_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of cloudflare-mesh failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=cloudflare-mesh); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/cloudflare-mesh/current/bin/cloudflare-mesh ]]; then
  msg_error "Tap package activated but /opt/cloudflare-mesh/current/bin/cloudflare-mesh is missing or not executable."
  exit 1
fi
ln -sf /opt/cloudflare-mesh/current/bin/cloudflare-mesh /usr/local/bin/cloudflare-mesh
msg_ok "Installed Cloudflare Mesh wrapper from the tap ($(cloudflare-mesh --version 2>/dev/null || printf 'version probe failed'))"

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
msg_info "Note: Cloudflare Mesh opens no local listening port (tap port 18106 is reserved-only); use a MASQUE Mesh-node device profile routing 100.96.0.0/12, keep /dev/net/tun passed through, and do not run this node in the same container as cloudflared. For CIDR routes enable forwarding with sysctl -p on /etc/sysctl.d/99-zzz-cloudflare-warp-connector.conf (plain sysctl --system fails in unprivileged CTs)."
msg_info "Note: the upstream Cloudflare One Client is proprietary/closed-source (Debian License: unknown, Cloudflare terms); update it with apt, and update the tap wrapper through ProxmoxVE /usr/bin/update (pinned 2026.9.3927.0; rollback on probe failure)."

motd_ssh
customize
cleanup_lxc
