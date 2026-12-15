#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Fail fast when the passthrough devices are missing. The container
# just needs /dev/kfd and an AMD render node passed through from the
# host; renderD128 GID alignment is verified right after (from #48).
if [[ ! -e /dev/kfd ]]; then
  msg_error "/dev/kfd is missing. Pass the AMD GPU through to this container (GPU passthrough in Proxmox), then try again."
  exit 1
fi
render_node=""
for node in /dev/dri/renderD*; do
  [[ -e "$node" ]] || continue
  render_node="$node"
  break
done
if [[ -z "$render_node" ]]; then
  msg_error "No AMD render node (/dev/dri/renderD*) found. Pass the AMD GPU through to this container, then try again."
  exit 1
fi
msg_info "Found GPU devices: /dev/kfd and $render_node"
msg_ok "GPU Devices Present"

# Verify Strix Halo GPU/NPU device node permissions (renderD128 GID must
# match the container render group; preserved from the Homebrew line, #48).
if [[ -e /dev/dri/renderD128 ]]; then
  RENDER_GID=$(stat -c '%g' /dev/dri/renderD128)
  if EXISTING_RENDER_GROUP=$(getent group render); then
    EXISTING_RENDER_GID=$(printf '%s' "$EXISTING_RENDER_GROUP" | cut -d: -f3)
    if [[ "$EXISTING_RENDER_GID" != "$RENDER_GID" ]]; then
      msg_error "Existing 'render' group has GID ${EXISTING_RENDER_GID} but /dev/dri/renderD128 has GID ${RENDER_GID}; fix the group/GID mismatch and retry."
      exit 1
    fi
  elif ! getent group "$RENDER_GID" >/dev/null 2>&1; then
    if ! groupadd -g "$RENDER_GID" -o render; then
      msg_error "groupadd failed creating 'render' group with GID ${RENDER_GID}; fix the group conflict and retry."
      exit 1
    fi
  fi
  RENDER_GROUP=$(getent group "$RENDER_GID" | cut -d: -f1)
  usermod -aG "$RENDER_GROUP",video,kvm root 2>/dev/null || true
fi

GUFO_PROFILE="${GUFO_PROFILE:-}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  gnupg \
  jq
msg_ok "Installed Dependencies"

# Install Gufo from the upstream Debian package. Its ROCm 10.1 dependencies
# come first from AMD's apt repository, then the gufo-archive-keyring package
# from apt.gufo.blog adds Gufo's own repository.
confirm_external_installer "https://apt.gufo.blog/" "https://apt.gufo.blog/gufo-archive-keyring.deb"

msg_info "Configuring Gufo Apt Repository"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
  https://stable.repo.amd.com/rocm/gpg/packages.gpg | gpg --batch --yes --dearmor -o /etc/apt/keyrings/amdrocm.gpg
chmod a+r /etc/apt/keyrings/amdrocm.gpg
printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/amdrocm.gpg] https://stable.repo.amd.com/rocm/core/packages/debian13/ stable main\n' \
  >/etc/apt/sources.list.d/amdrocm.list
GUFO_KEYRING_TMP=$(mktemp --suffix=.deb)
curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
  -o "$GUFO_KEYRING_TMP" https://apt.gufo.blog/gufo-archive-keyring.deb
$STD apt-get install -y "$GUFO_KEYRING_TMP"
rm -f "$GUFO_KEYRING_TMP"
$STD apt-get update
msg_ok "Configured Gufo Apt Repository"

msg_info "Installing Gufo"
GUFO_BIN=/usr/bin/gufo
GUFO_INSTALLED=0
if $STD apt-get install -y gufo && [[ -x /usr/bin/gufo ]]; then
  GUFO_INSTALLED=1
  GUFO_VERSION=$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)
  msg_ok "Installed Gufo${GUFO_VERSION:+ ${GUFO_VERSION}}"
  # Seed the release marker with the upstream version (strip the Debian
  # revision) so check_for_gh_release compares 0.42.0 == 0.42.0 on update.
  [[ -n "$GUFO_VERSION" ]] && printf '%s\n' "${GUFO_VERSION%%-*}" >"${HOME:-/root}/.gufo"
else
  msg_error "The gufo Debian package did not install /usr/bin/gufo; falling back to Homebrew"
fi
if [[ "$GUFO_INSTALLED" != "1" ]]; then
  # Homebrew fallback (preserved from the #48 line): install the
  # heretek-ai/tap bottle as linuxbrew when the upstream .deb is
  # unavailable. update_script() keeps both backends updatable.
  msg_info "Installing Homebrew & Gufo (${HERETEK_TAP:-heretek-ai/tap})"
  if ! id -u linuxbrew >/dev/null 2>&1; then
    useradd -m -s /bin/bash linuxbrew
    echo "linuxbrew ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/linuxbrew
  fi
  if [[ ! -x /home/linuxbrew/.linuxbrew/bin/brew ]]; then
    su - linuxbrew -c "NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
  fi
  su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew tap heretek-ai/tap'
  su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew install heretek-ai/tap/gufo'
  ln -sf /home/linuxbrew/.linuxbrew/bin/gufo /usr/local/bin/gufo
  GUFO_BIN=/usr/local/bin/gufo
  if [[ "${GUFO_INSTALL_DS41:-0}" == "1" ]]; then
    su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew install heretek-ai/tap/gufo-ds41'
    ln -sf /home/linuxbrew/.linuxbrew/bin/gufo-ds41 /usr/local/bin/gufo-ds41
  fi
  msg_ok "Installed Gufo via Homebrew"
fi

mkdir -p /opt/gufo/models
export GUFO_MODELS_DIR=/opt/gufo/models

# Detect gfx1151 (Strix Halo) for the ROCm override, like install/unsloth-studio-install.sh.
# rocminfo ships in the amdrocm-base10.1 dependency chain under
# /opt/rocm/core-<ver>/bin and is not necessarily on PATH, so fall back
# to the versioned path (newest first) when `command -v` finds nothing.
HSA_GFX_VERSION=""
ROCMINFO_BIN="$(command -v rocminfo 2>/dev/null || true)"
if [[ -z "$ROCMINFO_BIN" ]]; then
  ROCMINFO_BIN="$(printf '%s\n' /opt/rocm/core-*/bin/rocminfo 2>/dev/null | sort -Vr | head -1 || true)"
  [[ -x "$ROCMINFO_BIN" ]] || ROCMINFO_BIN=""
fi
if [[ -n "$ROCMINFO_BIN" ]]; then
  GFX_ARCH=$("$ROCMINFO_BIN" 2>/dev/null | grep -oP 'gfx\w+' | head -1 || true)
  [[ "$GFX_ARCH" == "gfx1151" ]] && HSA_GFX_VERSION="11.5.1"
else
  msg_warn "rocminfo not found on PATH or under /opt/rocm/core-*/bin; skipping ROCm GPU detection (HSA_OVERRIDE_GFX_VERSION unset)"
fi

msg_info "Configuring Gufo"
GUFO_API_KEY=$(random_password 32)
if [[ "$GUFO_PROFILE" == "ds41" ]]; then
  GUFO_MODEL="deepseek41"
  GUFO_MODEL_URL=""
  GUFO_MODEL2=""
  GUFO_MODEL_URL2=""
  GUFO_ARGS="--context 32768 --sessions 1 --stream-experts"
else
  GUFO_MODEL="/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
  GUFO_MODEL_URL="https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
  # Second shard of the split GGUF; gufo loads shard 1 with its siblings
  # next to it, so both shards must exist before the service can start.
  GUFO_MODEL2="/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf"
  GUFO_MODEL_URL2="https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf"
  GUFO_ARGS="--context 32768 --speculative mtp"
fi
cat <<EOF >/opt/gufo/gufo.env
# Gufo server settings. Apply changes with: systemctl restart gufo
# Options are listed by: gufo serve --help and
# gufo serve llm --help. Server options go before the modality; model
# options go after it. The upstream server ignores API keys, so build
# clients with any key string; GUFO_API_KEY below tracks the value this
# installer generated for existing tooling.
GUFO_MODALITY=llm
GUFO_MODEL=${GUFO_MODEL}
GUFO_MODEL_URL=${GUFO_MODEL_URL}
GUFO_MODEL2=${GUFO_MODEL2}
GUFO_MODEL_URL2=${GUFO_MODEL_URL2}
GUFO_HOST=0.0.0.0
GUFO_PORT=8080
GUFO_SERVER_ARGS=
GUFO_ARGS=${GUFO_ARGS}
GUFO_API_KEY=${GUFO_API_KEY}
EOF
chmod 600 /opt/gufo/gufo.env
{
  echo "Gufo API key: ${GUFO_API_KEY}"
  echo "The upstream server ignores API keys; clients may send any Bearer token."
  echo "Set in GUFO_API_KEY in /opt/gufo/gufo.env"
} >~/gufo.creds

if [[ "$GUFO_PROFILE" == "ds41" ]]; then
  msg_info "Installing DeepSeek V4.1 Flash weights (about 306 GB; takes a while)"
  DS41_INSTALL_OUTPUT=$(GUFO_MODELS_DIR=/opt/gufo/models "$GUFO_BIN" model install deepseek41 2>&1)
  echo "$DS41_INSTALL_OUTPUT"
  # `gufo model install` prints the installed paths; the model is the
  # first shard (00001-of-*), falling back to the model ID deepseek41,
  # which the binary resolves to the installed weights.
  DS41_MODEL_PATH=""
  while IFS= read -r line; do
    case "$line" in
    *00001-of-*.gguf)
      DS41_MODEL_PATH="$line"; break
      ;;
    esac
  done <<<"$DS41_INSTALL_OUTPUT"
  if [[ -z "$DS41_MODEL_PATH" ]]; then
    while IFS= read -r line; do
      case "$line" in
      *.gguf)
        case "$line" in
        *mmproj* | *draft* | *Draft*) ;;
        *)
          DS41_MODEL_PATH="$line"; break
          ;;
        esac
        ;;
      esac
    done <<<"$DS41_INSTALL_OUTPUT"
  fi
  if [[ -n "$DS41_MODEL_PATH" && -e "$DS41_MODEL_PATH" ]]; then
    sed -i "s|^GUFO_MODEL=.*|GUFO_MODEL=${DS41_MODEL_PATH}|" /opt/gufo/gufo.env
  elif [[ -d /opt/gufo/models/deepseek41 ]]; then
    sed -i "s|^GUFO_MODEL=.*|GUFO_MODEL=deepseek41|" /opt/gufo/gufo.env
  else
    msg_error "gufo model install deepseek41 did not report a model path; check /opt/gufo/gufo.env"
    exit 1
  fi
  msg_ok "Installed DeepSeek V4.1 Flash weights"
fi
msg_ok "Configured Gufo"

cat <<'EOF' >/usr/local/bin/gufo-model-fetch
#!/usr/bin/env bash
# Downloads GUFO_MODEL (shard 1) and GUFO_MODEL2 (shard 2) when missing.
# Split GGUFs face the same directory: shard 1 alone cannot load. The
# ds41 profile installs its weights at install time and leaves the URLs
# empty, so both fetch_one calls are no-ops there.
set -euo pipefail
fetch_one() {
  local dest="$1" url="$2"
  [[ -e "$dest" || -z "${url:-}" ]] && return 0
  mkdir -p "$(dirname "$dest")"
  # A partial download from another URL can't be resumed.
  if [[ "$(cat "${dest}.url" 2>/dev/null)" != "$url" ]]; then
    rm -f "${dest}.part"
    echo "$url" >"${dest}.url"
  fi
  echo "Downloading ${url} to ${dest}"
  # A stalled transfer fails after 5 minutes; the service then retries and resumes.
  curl -fL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    -C - -o "${dest}.part" "$url"
  mv "${dest}.part" "$dest"
  rm -f "${dest}.url"
}
fetch_one "$GUFO_MODEL" "${GUFO_MODEL_URL:-}"
fetch_one "${GUFO_MODEL2:-}" "${GUFO_MODEL_URL2:-}"
EOF
chmod +x /usr/local/bin/gufo-model-fetch

msg_info "Creating Service"
{
  cat <<'EOF'
[Unit]
Description=Gufo inference server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/gufo/gufo.env
Environment=GUFO_MODELS_DIR=/opt/gufo/models
ExecStartPre=/usr/local/bin/gufo-model-fetch
EOF
  if [[ -n "$HSA_GFX_VERSION" ]]; then
    echo "Environment=\"HSA_OVERRIDE_GFX_VERSION=${HSA_GFX_VERSION}\""
  fi
  cat <<'EOF'
ExecStart=/usr/bin/gufo serve --host ${GUFO_HOST} --port ${GUFO_PORT} $GUFO_SERVER_ARGS $GUFO_MODALITY --model ${GUFO_MODEL} $GUFO_ARGS
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=10
LimitNOFILE=65535
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF
} >/etc/systemd/system/gufo.service
# The unit template names the .deb binary; point it at the Homebrew
# fallback binary when that path installed Gufo instead.
if [[ "$GUFO_BIN" != "/usr/bin/gufo" ]]; then
  sed -i "s|^ExecStart=/usr/bin/gufo|ExecStart=${GUFO_BIN}|" /etc/systemd/system/gufo.service
fi
systemctl enable -q gufo
# The first start downloads the default model shards (about 36 GB) in the
# background. The ds41 profile already installed its weights above.
systemctl start --no-block gufo
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
