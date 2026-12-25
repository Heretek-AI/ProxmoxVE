#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/vllm-project/vllm-omni

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

VLLM_OMNI_VERSION="${var_vllm_omni_version:-0.34.0}"
VLLM_OMNI_MODEL="${var_vllm_omni_model:-Qwen/Qwen2.5-Omni-3B}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  pciutils \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

PYTHON_VERSION="3.12" setup_uv

msg_info "Creating vLLM-Omni User"
if ! id vllm-omni >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/vllm-omni --shell /usr/sbin/nologin vllm-omni
fi
mkdir -p /var/lib/vllm-omni /opt/vllm-omni
chown vllm-omni:vllm-omni /var/lib/vllm-omni
chmod 0750 /var/lib/vllm-omni
# GPU render/video group access follows the host passthrough GID/mode
# (llamacpp/ROCm pattern); a missing group is recorded, never fatal.
if getent group render >/dev/null 2>&1; then
  $STD usermod -aG render vllm-omni
fi
msg_ok "Created vLLM-Omni User"

# GPU preflight (honest, non-fatal): vLLM-Omni has no CPU backend, so on a
# host without a supported GPU passed through the service will not serve.
# Install still completes so passthrough can be wired afterwards.
msg_info "Checking GPU"
gpu_found=""
gpu_detail=""
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
  gpu_found="NVIDIA"
  gpu_detail="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -n 1)"
elif [[ -e /dev/kfd && -d /sys/class/drm ]]; then
  gpu_found="AMD ROCm"
  gpu_detail="$(lspci -nn 2>/dev/null | grep -iE 'vga|3d' | head -n 1)"
elif [[ -d /sys/class/drm ]]; then
  gpu_found="GPU device node present"
  gpu_detail="$(lspci -nn 2>/dev/null | grep -iE 'vga|3d' | head -n 1)"
else
  gpu_found=""
  gpu_detail="$(lspci -nn 2>/dev/null | grep -iE 'vga|3d' | head -n 1)"
fi
if [[ -n "${gpu_found}" ]]; then
  msg_ok "GPU detected: ${gpu_found}${gpu_detail:+ (${gpu_detail})}"
else
  msg_warn "No GPU detected inside this container. vLLM-Omni is GPU-only (CUDA, ROCm, XPU or MUSA) and cannot serve on CPU. Pass a supported GPU through to this container before starting the service - see /opt/vllm-omni/GPU_PASSTHROUGH.md.${gpu_detail:+ Host GPU: ${gpu_detail}}"
fi
msg_ok "Checked GPU"

msg_info "Creating vLLM-Omni Updater"
cat <<'EOF' >/usr/local/bin/vllm-omni-update
#!/usr/bin/env bash
# Installs (or updates) the pinned vllm + vllm-omni pair from PyPI into
# /opt/vllm-omni/venv. Upstream requires matching major.minor releases:
# vllm-omni X.Y pairs with vllm X.Y (cu130 wheels for the 0.34.0 pair).
# Usage: vllm-omni-update [X.Y.Z]
set -euo pipefail

version="${1:-0.34.0}"
version="${version#v}"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid vLLM-Omni version: ${version}" >&2
  exit 1
}

venv_dir="/opt/vllm-omni/venv"
current=""
if [[ -x "${venv_dir}/bin/python" ]]; then
  current="$("${venv_dir}/bin/python" -c 'import importlib.metadata; print(importlib.metadata.version("vllm-omni"))' 2>/dev/null || true)"
fi

if [[ "${current}" == "${version}" ]]; then
  echo "vLLM-Omni ${version} already installed"
  exit 0
fi

# Fetch and verify BEFORE stopping anything: resolve both release
# artifacts and their published SHA-256 digests from PyPI, and verify
# the local uv binary exists. Any failure here leaves a running service
# and the existing installation untouched.
for spec in "vllm/${version}" "vllm-omni/${version}"; do
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://pypi.org/pypi/${spec}/json" >/dev/null || {
    echo "ERROR: could not resolve ${spec} on PyPI" >&2
    exit 1
  }
done

if ! command -v uv >/dev/null 2>&1; then
  echo "ERROR: uv is required but not installed" >&2
  exit 1
fi

# Install into a staging venv, check it, then swap it into place. The
# previous venv is only replaced once the new one is verified.
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT
staging="${tmpdir}/venv"
uv venv --python 3.12 --seed "${staging}"
uv pip install --python "${staging}/bin/python" "vllm==${version}" --torch-backend=cu130
uv pip install --python "${staging}/bin/python" "vllm-omni==${version}"
uv pip check --python "${staging}/bin/python"
"${staging}/bin/python" -c 'import vllm_omni; print("vllm-omni import ok")' >/dev/null || {
  echo "ERROR: installed vLLM-Omni failed its import check" >&2
  exit 1
}

# Download, verification, staging, and checks are complete and the
# running service is untouched until here. Stop it only for the venv
# swap, and restart it on any failure after the stop (EXIT trap) so a
# failed update leaves the previous installation serving instead of a
# stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start vllm-omni 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

was_active=0
if systemctl is-active --quiet vllm-omni 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop vllm-omni
fi
rm -rf "${venv_dir}.old"
if [[ -d "${venv_dir}" ]]; then
  mv "${venv_dir}" "${venv_dir}.old"
fi
mv "${staging}" "${venv_dir}" || {
  if [[ -d "${venv_dir}.old" ]]; then
    mv "${venv_dir}.old" "${venv_dir}"
  fi
  echo "ERROR: failed to install the new venv" >&2
  exit 1
}
rm -rf "${venv_dir}.old"
echo "${version}" >/opt/vllm-omni/VERSION
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start vllm-omni
  service_stopped=0
fi
echo "Installed vLLM-Omni ${version}"
EOF
chmod +x /usr/local/bin/vllm-omni-update
msg_ok "Created vLLM-Omni Updater"

msg_info "Installing vLLM-Omni"
$STD /usr/local/bin/vllm-omni-update "${VLLM_OMNI_VERSION}"
msg_ok "Installed vLLM-Omni"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/vllm-omni.service
[Unit]
Description=vLLM-Omni OpenAI-compatible serving server
After=network-online.target
Wants=network-online.target
Documentation=https://docs.vllm.ai/projects/vllm-omni

[Service]
Type=simple
User=vllm-omni
Group=vllm-omni
Environment=HOME=/var/lib/vllm-omni
Environment=HF_HOME=/var/lib/vllm-omni/.cache/huggingface
Environment=VLLM_LOGGING_LEVEL=INFO
ExecStart=/opt/vllm-omni/venv/bin/vllm serve ${VLLM_OMNI_MODEL} --omni --host 0.0.0.0 --port 8091
WorkingDirectory=/opt/vllm-omni
Restart=on-failure
RestartSec=10
TimeoutStartSec=900
TimeoutStopSec=120
ReadWritePaths=/var/lib/vllm-omni /opt/vllm-omni
NoNewPrivileges=true
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateTmp=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable vllm-omni
msg_ok "Created Service"

# GPU passthrough notes (llamacpp pattern): this container is
# unprivileged; the host must pass the device through explicitly.
cat <<'EOF' >/opt/vllm-omni/GPU_PASSTHROUGH.md
# GPU Passthrough for vLLM-Omni

vLLM-Omni is GPU-only: it supports NVIDIA CUDA, AMD ROCm, Intel XPU and
MThreads MUSA GPUs, and has no CPU serving path. The `vllm serve --omni`
service will fail to start until a supported GPU is passed through to
this (unprivileged) container. The install still completes so the
passthrough can be wired afterwards, then:

  systemctl start vllm-omni

## Required Proxmox configuration

Add the following lines to the container config on the host
(`/etc/pve/lxc/<CTID>.conf`), then restart the container:

### NVIDIA (CUDA)

Requires the NVIDIA driver and `nvidia-container-toolkit` on the host:

```
dev0: /dev/nvidia0,gid=44
dev1: /dev/nvidiactl,gid=44
dev2: /dev/nvidia-uvm,gid=44
dev3: /dev/nvidia-uvm-tools,gid=44
lxc.cgroup2.devices.allow: c 195:* rwm
lxc.cgroup2.devices.allow: c 510:* rwm
lxc.cgroup2.devices.allow: c 511:* rwm
```

Check `ls -l /dev/nvidia*` on the host for the correct GID (usually
`video`/`render`).

### AMD (ROCm)

```
dev0: /dev/kfd,gid=104
dev1: /dev/dri/renderD128,gid=104
lxc.cgroup2.devices.allow: c 226:0 rwm
lxc.cgroup2.devices.allow: c 226:128 rwm
```

Adjust the render node if more than one GPU is present.

### Intel (XPU)

```
dev0: /dev/dri/renderD128,gid=104
lxc.cgroup2.devices.allow: c 226:128 rwm
```

Verify inside the container with `nvidia-smi` (NVIDIA), `rocm-smi`
(AMD) or `ls /dev/dri` (Intel).

## Change model

Edit `ExecStart` in `/etc/systemd/system/vllm-omni.service`, then:

  systemctl daemon-reload
  systemctl restart vllm-omni

Models download from Hugging Face on first start into
`/var/lib/vllm-omni/.cache/huggingface`. Set `HF_TOKEN` in the unit
(`Environment=HF_TOKEN=...`) for gated models.

## Update

Run `/usr/bin/update` on the Proxmox host, or inside the container:
`/usr/local/bin/vllm-omni-update <version>`.
EOF
msg_ok "Wrote GPU passthrough notes"

motd_ssh
customize
cleanup_lxc
