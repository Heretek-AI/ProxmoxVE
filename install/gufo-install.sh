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

# Fail fast when the passthrough devices are missing. The service runs as
# root, so render group GID alignment does not apply here; the container
# just needs /dev/kfd and an AMD render node passed through from the host.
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

GUFO_PROFILE="${GUFO_PROFILE:-}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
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
$STD apt-get install -y gufo
if [[ ! -x /usr/bin/gufo ]]; then
  msg_error "The gufo package did not provide /usr/bin/gufo"
  exit 1
fi
GUFO_VERSION=$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)
msg_ok "Installed Gufo${GUFO_VERSION:+ ${GUFO_VERSION}}"
# Seed the release marker with the upstream version (strip the Debian
# revision) so check_for_gh_release compares 0.42.0 == 0.42.0 on update.
[[ -n "$GUFO_VERSION" ]] && printf '%s\n' "${GUFO_VERSION%%-*}" >"${HOME:-/root}/.gufo"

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
  GUFO_ARGS="--context 32768 --sessions 1 --stream-experts"
else
  GUFO_MODEL="/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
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

MODEL_FETCH_FILES=""
if [[ "$GUFO_PROFILE" != "ds41" ]]; then
  MODEL_FETCH_FILES="/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf	https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf
/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf	https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf"
fi

if [[ "$GUFO_PROFILE" == "ds41" ]]; then
  msg_info "Installing DeepSeek V4.1 Flash weights (about 306 GB; takes a while)"
  DS41_INSTALL_OUTPUT=$(GUFO_MODELS_DIR=/opt/gufo/models /usr/bin/gufo model install deepseek41 2>&1)
  echo "$DS41_INSTALL_OUTPUT"
  # `gufo model install` prints the installed paths; the model is the
  # first shard (00001-of-*), falling back to the model ID deepseek41,
  # which the binary resolves to the installed weights.
  DS41_MODEL_PATH=""
  while IFS= read -r line; do
    case "$line" in
    *00001-of-*.gguf) DS41_MODEL_PATH="$line"; break ;;
    esac
  done <<<"$DS41_INSTALL_OUTPUT"
  if [[ -z "$DS41_MODEL_PATH" ]]; then
    while IFS= read -r line; do
      case "$line" in
      *.gguf)
        case "$line" in
        *mmproj*|*draft*|*Draft*) ;;
        *) DS41_MODEL_PATH="$line"; break ;;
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
# Downloads each file listed in MODEL_FETCH_FILES (tab-separated dest and url
# per line) when missing. An empty list (ds41 profile) is a no-op: the weights
# were installed by `gufo model install deepseek41` at install time.
set -euo pipefail
[[ -n "${MODEL_FETCH_FILES:-}" ]] || exit 0
while IFS=$'\t' read -r dest url; do
  [[ -n "$dest" && -e "$dest" ]] && continue
  urlfile="${dest}.url"
  mkdir -p "$(dirname "$dest")"
  # A partial download from another URL cannot be resumed.
  if [[ "$(cat "$urlfile" 2>/dev/null)" != "$url" ]]; then
    rm -f "${dest}.part"
    echo "$url" >"$urlfile"
  fi
  echo "Downloading ${url} to ${dest}"
  # A stalled transfer fails after 5 minutes; the service then retries and resumes.
  curl -fL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    -C - -o "${dest}.part" "$url"
  mv "${dest}.part" "$dest"
  rm -f "$urlfile"
done <<<"$MODEL_FETCH_FILES"
EOF
chmod +x /usr/local/bin/gufo-model-fetch
# Bake the fetch list into the pre-start helper. The ds41 profile fetches
# nothing, so its list stays empty and the helper exits immediately.
printf -v MODEL_FETCH_QUOTED '%q' "$MODEL_FETCH_FILES"
sed -i "s|^set -euo pipefail|set -euo pipefail\nMODEL_FETCH_FILES=${MODEL_FETCH_QUOTED}|" /usr/local/bin/gufo-model-fetch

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
systemctl enable -q gufo
# The first start downloads the default model shards (about 36 GB) in the
# background. The ds41 profile already installed its weights above.
systemctl start --no-block gufo
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
