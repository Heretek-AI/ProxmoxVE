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
#   CRUCIBLE_HOST           Listen address (default: 0.0.0.0). Upstream
#                           refuses a wildcard/non-loopback bind without an
#                           API key (exit 2), so a key file is generated for
#                           every non-loopback bind. Loopback needs no key.
#   CRUCIBLE_API_KEY_FILE   API key file for non-loopback binds (default:
#                           /opt/crucible/api-key, generated when absent;
#                           preset it to reuse an existing key file)
#   CRUCIBLE_DOWNLOAD_MODEL yes|no — download the model at install (default: yes)
#   CRUCIBLE_ARGS           Extra serve flags (default: --vision)
#   CRUCIBLE_VERSION        Tap package version (default: latest, resolved
#                           dynamically from pkg/packages.json)
#   TAP_ARCH                Tap package arch (default: linux-x86_64)
# A HIP runtime (ROCm 10.2+) must already be present — as a system install
# or bundled with the package. The installer stops with an error when none
# is found instead of enabling a service that cannot start.
CRUCIBLE_VERSION="${CRUCIBLE_VERSION:-latest}"
CRUCIBLE_MODEL="${CRUCIBLE_MODEL:-ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw}"
CRUCIBLE_PORT="${CRUCIBLE_PORT:-8790}"
CRUCIBLE_HOST="${CRUCIBLE_HOST:-0.0.0.0}"
CRUCIBLE_API_KEY_FILE="${CRUCIBLE_API_KEY_FILE:-}"
CRUCIBLE_DOWNLOAD_MODEL="${CRUCIBLE_DOWNLOAD_MODEL:-yes}"
CRUCIBLE_ARGS="${CRUCIBLE_ARGS:---vision}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"

case "$CRUCIBLE_PORT" in
*[!0-9]* | '')
  msg_error "Invalid CRUCIBLE_PORT value: $CRUCIBLE_PORT"
  exit 1
  ;;
esac

# Quote a value for crucible.env, which is read twice: sourced by the
# crucible-serve wrapper in bash, and loaded by systemd as EnvironmentFile.
# Double-quoting with \ " $ ` escaped is valid in both; an unquoted value
# with spaces (e.g. a checkpoint path "/srv/models/Qwen 4") makes bash try
# to execute the trailing words when the wrapper sources the file.
env_quote() {
  local v="$1"
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  v=${v//\$/\\\$}
  v=${v//\`/\\\`}
  printf '"%s"' "$v"
}

# Upstream requires --api-key-file for every non-loopback bind (wildcard
# binds count as public) and exits 2 without one. Generate the key file
# (absolute path, mode 0600, 32-256 chars) unless the user preset one.
ensure_api_key_file() {
  mkdir -p "$(dirname "$CRUCIBLE_API_KEY_FILE")"
  if [[ ! -e "$CRUCIBLE_API_KEY_FILE" ]]; then
    python3 -c 'import secrets; print("crucible-" + secrets.token_urlsafe(32))' >"$CRUCIBLE_API_KEY_FILE"
  fi
  chmod 600 "$CRUCIBLE_API_KEY_FILE"
}

case "$CRUCIBLE_HOST" in
127.* | '::1' | localhost) CRUCIBLE_NEEDS_KEY=no ;;
*) CRUCIBLE_NEEDS_KEY=yes ;;
esac
if [[ "$CRUCIBLE_NEEDS_KEY" == "yes" && -z "$CRUCIBLE_API_KEY_FILE" ]]; then
  CRUCIBLE_API_KEY_FILE=/opt/crucible/api-key
fi

# The engine loads libamdhip64 at start. Neither the tap package nor the
# upstream bundle is guaranteed to carry a HIP runtime, so look for one in
# the loader cache, the standard ROCm prefix, or bundled with the payload.
hip_runtime_present() {
  local ld_cache candidate
  ld_cache=$(ldconfig -p 2>/dev/null || true)
  grep -q 'libamdhip64\.so' <<<"$ld_cache" && return 0
  # Probe lib/ and lib64/ independently: an unmatched glob stays literal
  # (no nullglob), so a single ls of both fails when only one layout exists.
  for candidate in /opt/rocm/lib/libamdhip64.so* /opt/rocm/lib64/libamdhip64.so*; do
    [[ -e "$candidate" ]] && return 0
  done
  [[ -n "$(find -L /opt/crucible/current -name 'libamdhip64.so*' -print -quit 2>/dev/null)" ]] && return 0
  return 1
}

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
if tap_pkg_install crucible "$CRUCIBLE_VERSION" "$TAP_ARCH"; then
  msg_ok "Installed Crucible from the tap"
else
  msg_error "Tap install failed; falling back to the upstream release bundle"
  INSTALL_MODE="upstream"
fi

if [[ "$INSTALL_MODE" == "upstream" ]]; then
  # Fallback: Crucible's own SHA256-verified release bundle. The bundle
  # carries no HIP runtime; the runtime check after this block applies.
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
  # Extract into the tap version layout and point `current` at it with a
  # symlink, so later tap-pkg updates/rollbacks can swap it atomically. A
  # real `current` directory would make the helper's `mv -Tf` fail.
  mkdir -p "/opt/crucible/versions/${CRUCIBLE_TAG}-linux-x86_64"
  # shellcheck disable=SC2035
  tar -xzf "$WORK_DIR/$ASSET" -C "/opt/crucible/versions/${CRUCIBLE_TAG}-linux-x86_64"
  rm -rf "$WORK_DIR"
  if [[ -d /opt/crucible/current && ! -L /opt/crucible/current ]]; then
    rm -rf /opt/crucible/current
  fi
  rm -f /opt/crucible/.current.new
  ln -s "versions/${CRUCIBLE_TAG}-linux-x86_64" /opt/crucible/.current.new
  mv -Tf /opt/crucible/.current.new /opt/crucible/current
  msg_ok "Installed Crucible from the upstream bundle"
fi

# Stop before configuring/enabling anything when no HIP runtime is present:
# the service would restart forever without one, and the model download
# below is far too large to waste on a setup that cannot start.
msg_info "Checking HIP runtime"
if ! hip_runtime_present; then
  msg_error "No HIP runtime (libamdhip64) found. Crucible needs ROCm 10.2+ (upstream QUICKSTART step 1): install the HIP runtime on this container or use a package that bundles it, then re-run the installer."
  exit 1
fi
msg_ok "HIP runtime found"

# Point the stable command paths at the active version.
if [[ -x /opt/crucible/current/bin/crucible ]]; then
  ln -sf /opt/crucible/current/bin/crucible /usr/local/bin/crucible
elif [[ -x /opt/crucible/current/crucible ]]; then
  ln -sf /opt/crucible/current/crucible /usr/local/bin/crucible
fi

msg_info "Configuring Crucible"
if [[ "$CRUCIBLE_NEEDS_KEY" == "yes" ]]; then
  ensure_api_key_file
  msg_info "Non-loopback bind ${CRUCIBLE_HOST}: API key required. Key file: ${CRUCIBLE_API_KEY_FILE}. Clients send the key as 'Authorization: Bearer <key>' or 'x-api-key: <key>'."
fi
cat <<EOF >/opt/crucible/crucible.env
# Crucible server settings. Apply changes with: systemctl restart crucible-llm
# Options are listed by: crucible serve --help

# Model: a Hugging Face repo (downloaded on first start when missing)
# or a local checkpoint directory.
CRUCIBLE_MODEL=$(env_quote "$CRUCIBLE_MODEL")
CRUCIBLE_HOST=$(env_quote "$CRUCIBLE_HOST")
CRUCIBLE_PORT=$(env_quote "$CRUCIBLE_PORT")
CRUCIBLE_STATE_DIR=/var/lib/crucible/kv-cache

# Demand-page the n-gram (PLE) table from host memory.
CRUCIBLE_PLE_HOST=1

# API key file for non-loopback binds (empty = loopback only, no key).
# When switching CRUCIBLE_HOST to 127.0.0.1, also set this to
# CRUCIBLE_API_KEY_FILE="" or the wrapper keeps passing --api-key-file.
CRUCIBLE_API_KEY_FILE=$(env_quote "$CRUCIBLE_API_KEY_FILE")

# Extra serve flags. Quote multi-word values, e.g.:
# CRUCIBLE_ARGS="--vision --streams 4 --ctx 131072"
CRUCIBLE_ARGS=$(env_quote "$CRUCIBLE_ARGS")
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
    MODEL_QUOTED=$(env_quote "$MODEL_DIR")
    MODEL_SED=$(printf '%s' "$MODEL_QUOTED" | sed 's/[&|\\]/\\&/g')
    sed -i "s|^CRUCIBLE_MODEL=.*|CRUCIBLE_MODEL=${MODEL_SED}|" /opt/crucible/crucible.env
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
SERVE_EXTRA=()
if [[ -n "${CRUCIBLE_API_KEY_FILE:-}" ]]; then
  SERVE_EXTRA+=(--api-key-file "$CRUCIBLE_API_KEY_FILE")
fi
# shellcheck disable=SC2086
exec "$CRUCIBLE_BIN" serve "$CRUCIBLE_MODEL" \
  --host "$CRUCIBLE_HOST" --port "$CRUCIBLE_PORT" \
  --state-dir "$CRUCIBLE_STATE_DIR" \
  "${SERVE_EXTRA[@]}" \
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
