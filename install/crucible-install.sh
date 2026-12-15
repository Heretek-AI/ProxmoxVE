#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jaedync/crucible-strix-halo

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Crucible settings. All values can be preset for unattended installs.
#   CRUCIBLE_MODEL          Hugging Face repo or local checkpoint path
#                           (default: ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw)
#   CRUCIBLE_PORT           Listen port (default: 8790)
#   CRUCIBLE_HOST           Listen address (default: 0.0.0.0)
#   CRUCIBLE_DOWNLOAD_MODEL yes|no — download the model at install (default: yes)
#   CRUCIBLE_PRIVATE_RUNTIME yes|no — fallback bundle: use the private
#                           ROCm 10.2 runtime (default: yes, fallback only)
#   TAP_ARCH                Tap package arch (default: linux-x86_64)
CRUCIBLE_MODEL="${CRUCIBLE_MODEL:-ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw}"
CRUCIBLE_PORT="${CRUCIBLE_PORT:-8790}"
CRUCIBLE_HOST="${CRUCIBLE_HOST:-0.0.0.0}"
CRUCIBLE_DOWNLOAD_MODEL="${CRUCIBLE_DOWNLOAD_MODEL:-yes}"
CRUCIBLE_PRIVATE_RUNTIME="${CRUCIBLE_PRIVATE_RUNTIME:-yes}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"

case "$CRUCIBLE_PORT" in
  *[!0-9]*|'')
    msg_error "Invalid CRUCIBLE_PORT value: $CRUCIBLE_PORT"
    exit 1
    ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  zstd \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

mkdir -p /opt/crucible/models /var/lib/crucible/kv-cache

INSTALL_MODE="tap"
msg_info "Installing Crucible from the homebrew-tap standalone release"
if tap_pkg_install crucible latest "$TAP_ARCH"; then
  msg_ok "Installed Crucible from the tap"
else
  msg_error "Tap install failed; falling back to the upstream release bundle"
  INSTALL_MODE="upstream"
fi

if [[ "$INSTALL_MODE" == "upstream" ]]; then
  # Fallback: Crucible's own SHA256-verified release bundle. This path
  # installs the private ROCm 10.2 runtime (--private-runtime yes) when
  # the engines cannot run on the system ROCm, per upstream docs.
  msg_info "Installing Crucible from the upstream release bundle"
  CRUCIBLE_TAG="${CRUCIBLE_TAG:-latest}"
  if [[ "$CRUCIBLE_TAG" == "latest" ]]; then
    CRUCIBLE_TAG=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      https://api.github.com/repos/jaedync/crucible-strix-halo/releases/latest | jq -r '.tag_name')
  fi
  [[ -n "$CRUCIBLE_TAG" && "$CRUCIBLE_TAG" != "null" ]] || {
    msg_error "Could not read the latest Crucible release"
    exit 1
  }
  ASSET="crucible-${CRUCIBLE_TAG}-linux-x86_64-gfx1151.tar.gz"
  RELEASE_BASE="https://github.com/jaedync/crucible-strix-halo/releases/download/${CRUCIBLE_TAG}"
  WORK_DIR=$(mktemp -d)
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 300 \
    -o "$WORK_DIR/SHA256SUMS" "$RELEASE_BASE/SHA256SUMS"
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 \
    -o "$WORK_DIR/$ASSET" "$RELEASE_BASE/$ASSET"
  printf '%s  %s\n' "$(awk -v f="$ASSET" '$2 == f {print $1; exit}' "$WORK_DIR/SHA256SUMS")" "$WORK_DIR/$ASSET" | sha256sum --check
  mkdir -p /opt/crucible/current
  # shellcheck disable=SC2035
  tar -xzf "$WORK_DIR/$ASSET" -C /opt/crucible/current
  rm -rf "$WORK_DIR"
  msg_ok "Installed Crucible from the upstream bundle"
fi

# Point the stable command paths at the active version.
if [[ -x /opt/crucible/current/bin/crucible ]]; then
  ln -sf /opt/crucible/current/bin/crucible /usr/local/bin/crucible
elif [[ -x /opt/crucible/current/crucible ]]; then
  ln -sf /opt/crucible/current/crucible /usr/local/bin/crucible
fi

msg_info "Configuring Crucible"
cat <<EOF >/opt/crucible/crucible.env
# Crucible server settings. Apply changes with: systemctl restart crucible-llm
# Options are listed by: crucible serve --help

# Model: a Hugging Face repo (downloaded on first start when missing)
# or a local checkpoint directory.
CRUCIBLE_MODEL=${CRUCIBLE_MODEL}
CRUCIBLE_HOST=${CRUCIBLE_HOST}
CRUCIBLE_PORT=${CRUCIBLE_PORT}
CRUCIBLE_STATE_DIR=/var/lib/crucible/kv-cache

# Demand-page the n-gram (PLE) table from host memory.
CRUCIBLE_PLE_HOST=1

# Extra serve flags, for example: --streams 4 --ctx 131072
CRUCIBLE_ARGS=--vision
EOF
chmod 600 /opt/crucible/crucible.env
msg_ok "Configured Crucible"

if [[ "$CRUCIBLE_DOWNLOAD_MODEL" == "yes" ]]; then
  $STD python3 -m venv /opt/crucible/venv
  $STD /opt/crucible/venv/bin/pip install -q --upgrade huggingface_hub
  msg_info "Downloading model ${CRUCIBLE_MODEL} (this can take a while)"
  case "$CRUCIBLE_MODEL" in
    /*) : ;; # local checkpoint path: nothing to download
    */*)
      MODEL_DIR="/opt/crucible/models/$(basename "$CRUCIBLE_MODEL")"
      mkdir -p "$MODEL_DIR"
      $STD /opt/crucible/venv/bin/hf download "$CRUCIBLE_MODEL" --local-dir "$MODEL_DIR"
      sed -i "s|^CRUCIBLE_MODEL=.*|CRUCIBLE_MODEL=${MODEL_DIR}|" /opt/crucible/crucible.env
      ;;
    *)
      msg_error "CRUCIBLE_MODEL must be a Hugging Face repo (owner/name) or an absolute path"
      exit 1
      ;;
  esac
  msg_ok "Downloaded model"
else
  msg_info "Skipping model download (CRUCIBLE_DOWNLOAD_MODEL=no)"
fi

cat <<'EOF' >/usr/local/bin/crucible-serve
#!/usr/bin/env bash
# Starts Crucible with the settings in /opt/crucible/crucible.env.
set -euo pipefail
set -a
# shellcheck disable=SC1091
source /opt/crucible/crucible.env
set +a
if [[ -x /opt/crucible/current/bin/crucible ]]; then
  CRUCIBLE_BIN=/opt/crucible/current/bin/crucible
elif [[ -x /opt/crucible/current/crucible ]]; then
  CRUCIBLE_BIN=/opt/crucible/current/crucible
else
  CRUCIBLE_BIN=/usr/local/bin/crucible
fi
# shellcheck disable=SC2086
exec "$CRUCIBLE_BIN" serve "$CRUCIBLE_MODEL" \
  --host "$CRUCIBLE_HOST" --port "$CRUCIBLE_PORT" \
  --state-dir "$CRUCIBLE_STATE_DIR" \
  $CRUCIBLE_ARGS
EOF
chmod +x /usr/local/bin/crucible-serve

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/crucible-llm.service
[Unit]
Description=Crucible LLM inference server (AMD Strix Halo gfx1151)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/crucible/crucible.env
Environment="CRUCIBLE_PLE_HOST=1"
ExecStart=/usr/local/bin/crucible-serve
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=10
LimitNOFILE=65535
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q crucible-llm
# The first start loads the model in the background.
systemctl start --no-block crucible-llm
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
