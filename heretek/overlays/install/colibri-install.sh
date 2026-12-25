#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/JustVugg/colibri

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

COLIBRI_VERSION="${var_colibri_version:-2.4.0}"
COLIBRI_VERSION="${COLIBRI_VERSION#v}"
COLIBRI_MODEL="${var_colibri_model:-prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf}"
COLIBRI_MODEL_DIR="/var/lib/colibri/models"
# Short catalog aliases expand to the full <owner>/<repo>/<file.gguf>
# ids the shape check below (and the pinned-download case) require.
# colibri-model-aliases:start
case "${COLIBRI_MODEL}" in
bonsai-4b)
  COLIBRI_MODEL="prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf"
  ;;
bonsai-9b)
  COLIBRI_MODEL="prism-ml/Ternary-Bonsai-2-9B-gguf/Ternary-Bonsai-2-9B-Q2_0.gguf"
  ;;
qwen3-coder-q3)
  COLIBRI_MODEL="unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF/Qwen3-Coder-30B-A3B-Instruct-UD-Q3_K_XL.gguf"
  ;;
esac
# colibri-model-aliases:end
IFS='/' read -ra COLI_REPO_PARTS <<<"${COLIBRI_MODEL}"
if [[ "${#COLI_REPO_PARTS[@]}" -ne 3 ||
  -z "${COLI_REPO_PARTS[0]:-}" || -z "${COLI_REPO_PARTS[1]:-}" || -z "${COLI_REPO_PARTS[2]:-}" ||
  "${COLI_REPO_PARTS[2]}" != *.gguf ]]; then
  msg_error "Invalid colibri model id: ${COLIBRI_MODEL} (expected <owner>/<repo>/<file.gguf>, e.g. prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf)"
  exit 1
fi
COLI_MODEL_REPO="${COLIBRI_MODEL%/*}"
COLI_MODEL_FILE="${COLIBRI_MODEL##*/}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  libgomp1 \
  pciutils \
  python3
msg_ok "Installed Dependencies"

# colibri-deploy downloads the pinned upstream release archive (the
# prebuilt Linux x86_64/aarch64 engines with Vulkan built in, per the
# upstream README "Install by hand"), verifies it against the pinned
# SHA-256, and swaps the staged bundle into /opt/colibri atomically.
# The previous bundle is kept at /opt/colibri.previous for rollback.
# Operator configuration in /etc/colibri/model.env is never rewritten
# by a deploy. Versions other than the pinned one are looked up in
# upstream's SHA256SUMS.txt, which is itself pinned below.
cat <<'DEPLOY_EOF' >/usr/local/bin/colibri-deploy
#!/usr/bin/env bash
# Usage: colibri-deploy [version]
# Downloads, checksum-verifies and atomically deploys upstream colibri
# v<version> (default pinned 2.4.0) into /opt/colibri.
set -euo pipefail

COLIBRI_VERSION="${1:-2.4.0}"
COLIBRI_VERSION="${COLIBRI_VERSION#v}"
if [[ ! "$COLIBRI_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Refusing to deploy colibri version with unexpected shape: $COLIBRI_VERSION" >&2
  exit 1
fi

# Pinned SHA-256 for upstream v2.4.0 (SHA256SUMS.txt digest below is
# itself pinned; other versions are fetched over HTTPS and verified
# against that file before use).
PINNED_SUMS_SHA256="f490c51ff3aa6977ce1ecd92c05e2db2dea9aa106218fac31040a162aeb1973e"
PINNED_X64_SHA256="0391c357e8100bdc45c31dfa90aca9968a8012fd359171c6fd174b49ce105a76"
PINNED_ARM64_SHA256="42c12f1617d7b97e688c2f04a562769508c0fdaf6c65eca34103ecc6df84c3c8"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64)
  ARCHIVE="colibri-v${COLIBRI_VERSION}-linux-x86_64.tar.gz"
  PINNED_SHA256="${PINNED_X64_SHA256}"
  ;;
arm64 | aarch64)
  ARCHIVE="colibri-v${COLIBRI_VERSION}-linux-aarch64.tar.gz"
  PINNED_SHA256="${PINNED_ARM64_SHA256}"
  ;;
*)
  echo "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)" >&2
  exit 1
  ;;
esac
RELEASE_BASE="https://github.com/JustVugg/colibri/releases/download/v${COLIBRI_VERSION}"

COLIBRI_ROOT="/opt/colibri"
COLIBRI_PREVIOUS="/opt/colibri.previous"
# Stage next to the live bundle so the swap rename never crosses
# filesystems.
COLIBRI_TMP="$(mktemp -d "$(dirname "${COLIBRI_ROOT}")/.colibri-deploy.XXXXXX")"
COLIBRI_STAGE="${COLIBRI_TMP}/stage"
mkdir -p "${COLIBRI_STAGE}"

# Rollback on failure: anything failing before the swap leaves the
# live installation untouched (cleanup only). Once the swap has
# started, the previous bundle is restored into place.
COLIBRI_SWAPPED=0
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 && "${COLIBRI_SWAPPED}" -eq 1 ]]; then
    echo "Deploy failed after swap; restoring the previous colibri installation" >&2
    rm -rf "${COLIBRI_ROOT}.failed.$$"
    COLIBRI_RESTORED=0
    if [[ -e "${COLIBRI_ROOT}" || -L "${COLIBRI_ROOT}" ]]; then
      if mv "${COLIBRI_ROOT}" "${COLIBRI_ROOT}.failed.$$" 2>/dev/null &&
        mv "${COLIBRI_PREVIOUS}" "${COLIBRI_ROOT}" 2>/dev/null; then
        COLIBRI_RESTORED=1
        rm -rf "${COLIBRI_ROOT}.failed.$$"
      fi
    elif mv "${COLIBRI_PREVIOUS}" "${COLIBRI_ROOT}" 2>/dev/null; then
      COLIBRI_RESTORED=1
    fi
    if [[ "${COLIBRI_RESTORED}" -ne 1 ]]; then
      echo "Failed to restore the previous colibri installation; ${COLIBRI_PREVIOUS} was kept." >&2
    fi
  fi
  rm -rf "${COLIBRI_TMP}" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

echo "Downloading colibri v${COLIBRI_VERSION} (${ARCHIVE})"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 5 --connect-timeout 30 --max-time 600 \
  -o "${COLIBRI_TMP}/${ARCHIVE}" "${RELEASE_BASE}/${ARCHIVE}"

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 120 \
  -o "${COLIBRI_TMP}/SHA256SUMS.txt" "${RELEASE_BASE}/SHA256SUMS.txt"
if [[ "${COLIBRI_VERSION}" == "2.4.0" ]]; then
  # The pinned release is verified twice: the sums file itself against
  # its pinned digest, and the archive against its pinned digest.
  echo "${PINNED_SUMS_SHA256}  ${COLIBRI_TMP}/SHA256SUMS.txt" | sha256sum -c --quiet - || {
    echo "SHA-256 mismatch for SHA256SUMS.txt; refusing to deploy" >&2
    exit 1
  }
  echo "${PINNED_SHA256}  ${COLIBRI_TMP}/${ARCHIVE}" | sha256sum -c --quiet - || {
    echo "SHA-256 mismatch for ${ARCHIVE}; refusing to deploy" >&2
    exit 1
  }
else
  # Later releases are verified against upstream's SHA256SUMS.txt
  # fetched over HTTPS in this same deploy (TLS trust anchor).
  grep -E "  ${ARCHIVE}\$" "${COLIBRI_TMP}/SHA256SUMS.txt" >"${COLIBRI_TMP}/sums.line" || {
    echo "No checksum for ${ARCHIVE} in SHA256SUMS.txt; refusing to deploy" >&2
    exit 1
  }
  sed -i "s|  ${ARCHIVE}\$|  ${COLIBRI_TMP}/${ARCHIVE}|" "${COLIBRI_TMP}/sums.line"
  sha256sum -c --quiet - <"${COLIBRI_TMP}/sums.line" || {
    echo "SHA-256 mismatch for ${ARCHIVE}; refusing to deploy" >&2
    exit 1
  }
fi

echo "Extracting colibri v${COLIBRI_VERSION}"
tar -xzf "${COLIBRI_TMP}/${ARCHIVE}" -C "${COLIBRI_STAGE}"
[[ -x "${COLIBRI_STAGE}/coli" ]] || {
  echo "coli launcher missing in the release archive" >&2
  exit 1
}
[[ -f "${COLIBRI_STAGE}/LICENSE" ]] || {
  echo "LICENSE missing in the release archive" >&2
  exit 1
}

# The staged bundle must actually run before anything is swapped.
python3 "${COLIBRI_STAGE}/coli" --version >/dev/null || {
  echo "Staged colibri launcher failed its version check; refusing to deploy" >&2
  exit 1
}

# Swap the staged bundle into place. The live bundle (if any) becomes
# /opt/colibri.previous first; renames are atomic on the same
# filesystem, and the EXIT trap restores the previous bundle if any of
# this fails. The stage lives next to the root so the rename never
# crosses filesystems.
rm -rf "${COLIBRI_PREVIOUS}"
if [[ -e "${COLIBRI_ROOT}" ]]; then
  mv "${COLIBRI_ROOT}" "${COLIBRI_PREVIOUS}"
fi
COLIBRI_SWAPPED=1
mv "${COLIBRI_STAGE}" "${COLIBRI_ROOT}"
# A wrapper, not a symlink: upstream `coli import` finds its import
# tool relative to the launcher path (os.path.abspath(__file__)), so
# through a /usr/local/bin symlink it would look for a missing
# /usr/local/bin/tools/gguf_import.py. Remove any old link/file first
# so the redirect below never follows a stale symlink into the
# previous bundle.
rm -f /usr/local/bin/coli
printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "${COLIBRI_ROOT}/coli" >/usr/local/bin/coli
chmod +x /usr/local/bin/coli
printf '%s\n' "${COLIBRI_VERSION}" >"${COLIBRI_ROOT}/VERSION"

COLIBRI_SWAPPED=0
echo "colibri v${COLIBRI_VERSION} deployed to ${COLIBRI_ROOT}" || true
DEPLOY_EOF
chmod +x /usr/local/bin/colibri-deploy
msg_ok "Created colibri Deploy Helper"

msg_info "Installing colibri ${COLIBRI_VERSION}"
$STD /usr/local/bin/colibri-deploy "${COLIBRI_VERSION}"
msg_ok "Installed colibri ${COLIBRI_VERSION}"

msg_info "Creating colibri User"
if ! id colibri >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/colibri --shell /usr/sbin/nologin colibri
fi
mkdir -p /var/lib/colibri "${COLIBRI_MODEL_DIR}"
chown colibri:colibri /var/lib/colibri "${COLIBRI_MODEL_DIR}"
chmod 0750 "${COLIBRI_MODEL_DIR}"
# GPU render/video group access follows the host passthrough GID/mode
# (llamacpp pattern); a missing group is recorded, never fatal.
if getent group render >/dev/null 2>&1; then
  $STD usermod -aG render colibri
fi
msg_ok "Created colibri User"

# Model download: resumable (curl -C -) and checksum-verified against
# the SHA-256 published in the upstream repo file SHA256SUMS (for the
# Bonsai files) or the pinned LFS oid below. The revision is pinned so
# the content never moves under the checksum.
msg_info "Downloading colibri model ${COLIBRI_MODEL}"
COLI_MODEL_REVISION=""
COLI_MODEL_SHA256=""
COLI_MODEL_EXPECTED_BYTES=""
case "${COLIBRI_MODEL}" in
prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf)
  COLI_MODEL_REVISION="50ebba61be85e5be07e8083db468ace0fc1bac43"
  COLI_MODEL_SHA256="64a5183b44921bdb5ac4a6f5f92007821d6ebe5c66997d3c147fd214ab9433d4"
  COLI_MODEL_EXPECTED_BYTES="1212103520"
  ;;
prism-ml/Ternary-Bonsai-2-9B-gguf/Ternary-Bonsai-2-9B-Q2_0.gguf)
  COLI_MODEL_REVISION="82265ccc78ddaac4700286a35e9badcc32376dd9"
  COLI_MODEL_SHA256="1f884aa56aacd2bbbb2e4b7abaead2b1102b74a9c75a23fc33dab916813a384d"
  COLI_MODEL_EXPECTED_BYTES="2556640128"
  ;;
unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF/Qwen3-Coder-30B-A3B-Instruct-UD-Q3_K_XL.gguf)
  COLI_MODEL_REVISION="b17cb02dd882d5b6ab62fc777ad2995f19668350"
  COLI_MODEL_SHA256="69cd7578d77dffc0b17e34bad9ef998d08ae0e20ccceef21bad4e7eb3d8c553b"
  COLI_MODEL_EXPECTED_BYTES="13806312608"
  ;;
*)
  msg_error "Unknown colibri model id: ${COLIBRI_MODEL}. Supported var_colibri_model values: prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf (bonsai-4b, 1.2 GB), prism-ml/Ternary-Bonsai-2-9B-gguf/Ternary-Bonsai-2-9B-Q2_0.gguf (bonsai-9b, 2.6 GB), unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF/Qwen3-Coder-30B-A3B-Instruct-UD-Q3_K_XL.gguf (qwen3-coder-q3, 13.8 GB). Alternatively place any GGUF in ${COLIBRI_MODEL_DIR}, run coli import on it, and point COLI_MODEL in /etc/colibri/model.env at the imported directory."
  exit 1
  ;;
esac
COLI_MODEL_PATH="${COLIBRI_MODEL_DIR}/${COLI_MODEL_FILE}"
COLI_MODEL_URL="https://huggingface.co/${COLI_MODEL_REPO}/resolve/${COLI_MODEL_REVISION}/${COLI_MODEL_FILE}"
mkdir -p "${COLIBRI_MODEL_DIR}"
if [[ -f "${COLI_MODEL_PATH}" ]] &&
  [[ "$(sha256sum "${COLI_MODEL_PATH}" | cut -d' ' -f1)" == "${COLI_MODEL_SHA256}" ]]; then
  msg_ok "colibri model already present and verified"
else
  COLI_FREE_BYTES="$(df --output=avail -B1 "${COLIBRI_MODEL_DIR}" | tail -n 1 | tr -d ' ')"
  if [[ ! "$COLI_MODEL_EXPECTED_BYTES" =~ ^[0-9]+$ ]]; then
    msg_error "Internal error: unexpected model size for ${COLIBRI_MODEL}; aborting the download."
    exit 1
  fi
  # Work out how much of the model is already on disk before the
  # space check: a usable partial download is resumed with curl -C -,
  # so only the remaining bytes still need to fit. A same-path file
  # of unexpected size is stale or foreign; resume is only meaningful
  # for a partial download of this exact file, so drop anything that
  # cannot be a prefix of it and count it as not downloaded.
  COLI_EXISTING_BYTES=0
  if [[ -f "${COLI_MODEL_PATH}" ]]; then
    COLI_EXISTING_BYTES="$(stat -c %s "${COLI_MODEL_PATH}" 2>/dev/null || echo -1)"
    if [[ ! "$COLI_EXISTING_BYTES" =~ ^[0-9]+$ ]] || ((COLI_EXISTING_BYTES > COLI_MODEL_EXPECTED_BYTES)); then
      rm -f "${COLI_MODEL_PATH}"
      COLI_EXISTING_BYTES=0
    fi
  fi
  COLI_NEEDED_BYTES=$((COLI_MODEL_EXPECTED_BYTES - COLI_EXISTING_BYTES))
  if [[ "$COLI_FREE_BYTES" =~ ^[0-9]+$ ]] && ((COLI_FREE_BYTES < COLI_NEEDED_BYTES)); then
    msg_error "Not enough free disk for the colibri model (${COLIBRI_MODEL} needs ${COLI_NEEDED_BYTES} more bytes: ${COLI_MODEL_EXPECTED_BYTES} total, ${COLI_EXISTING_BYTES} already downloaded; ${COLI_FREE_BYTES} available in ${COLIBRI_MODEL_DIR}). Enlarge the container disk and re-run the installer."
    exit 1
  fi
  $STD curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 5 --retry-delay 10 --connect-timeout 30 -C - \
    -o "${COLI_MODEL_PATH}" "${COLI_MODEL_URL}"
  if [[ "$(sha256sum "${COLI_MODEL_PATH}" | cut -d' ' -f1)" != "${COLI_MODEL_SHA256}" ]]; then
    msg_error "SHA-256 mismatch for the colibri model; deleting the corrupt download. Re-run the installer to retry."
    rm -f "${COLI_MODEL_PATH}"
    exit 1
  fi
  msg_ok "Downloaded and verified colibri model"
fi
msg_ok "Prepared colibri model"

# colibri import writes the model directory next to the GGUF file (the
# gguf.json pointer records that absolute path), so the GGUF must be at
# its final path before import. Completion is tracked with our own
# marker, written only after a successful import: upstream writes
# config.json first, so its presence alone does not prove a complete
# import (a retry must not skip a half-written directory). A directory
# without the marker is incomplete and is rebuilt from the GGUF.
COLI_IMPORTED_DIR="${COLIBRI_MODEL_DIR}/${COLI_MODEL_FILE%.gguf}.colibri"
COLI_IMPORT_MARKER="${COLI_IMPORTED_DIR}/.import-complete"
if [[ ! -f "${COLI_IMPORT_MARKER}" ]]; then
  msg_info "Importing colibri model"
  if [[ -e "${COLI_IMPORTED_DIR}" ]]; then
    rm -rf "${COLI_IMPORTED_DIR}"
  fi
  $STD python3 /opt/colibri/coli import --out "${COLI_IMPORTED_DIR}" "${COLI_MODEL_PATH}"
  printf '%s\n' "${COLIBRI_MODEL}" >"${COLI_IMPORT_MARKER}"
  msg_ok "Imported colibri model"
else
  msg_info "colibri model directory already imported"
fi
# The engine (running as the colibri user) writes usage/KV state into
# the model directory and reads the GGUF in place, so both must be
# owned by that user (the download and import above ran as root).
chown -R colibri:colibri "${COLIBRI_MODEL_DIR}"

msg_info "Creating colibri Configuration"
mkdir -p /etc/colibri
if [[ ! -f /etc/colibri/model.env ]]; then
  cat <<EOF >/etc/colibri/model.env
# Colibri operator configuration. Edit, then run: systemctl restart colibri
# COLI_MODEL=<imported model directory> (default: the imported default model)
COLI_MODEL=${COLI_IMPORTED_DIR}
# COLI_PORT=8000
# COLI_API_KEY=<bearer token; unset means unauthenticated>
# COLI_ALLOW_INSECURE_BIND=0 (refuse the wildcard bind when no key is set;
# the launcher defaults it to 1 for the unauthenticated LAN default above)
# COLI_VULKAN=1 (enable the Vulkan GPU tier; requires GPU passthrough)
EOF
  chmod 0640 /etc/colibri/model.env
  chown root:colibri /etc/colibri/model.env 2>/dev/null || chmod 0644 /etc/colibri/model.env
fi
msg_ok "Created colibri Configuration"

# GPU preflight (honest, non-fatal): Colibri runs on CPU with no GPU
# (upstream: "no GPU required"), so a missing GPU only means the
# faster Vulkan/CUDA tiers are unavailable.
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
  msg_warn "No GPU detected inside this container. Colibri runs on CPU without a GPU; for Vulkan/CUDA acceleration pass a GPU through to this container - see /opt/colibri/GPU_PASSTHROUGH.md.${gpu_detail:+ Host GPU: ${gpu_detail}}"
fi
msg_ok "Checked GPU"

msg_info "Creating colibri Service"
cat <<'LAUNCH_EOF' >/usr/local/bin/colibri-serve
#!/usr/bin/env bash
set -euo pipefail

# Operator configuration: /etc/colibri/model.env (COLI_MODEL,
# COLI_PORT, COLI_API_KEY, COLI_VULKAN). Sourced when present so the
# service never depends on systemd EnvironmentFile parsing.
if [[ -f /etc/colibri/model.env ]]; then
  set -a
  # shellcheck disable=SC1091
  . /etc/colibri/model.env
  set +a
fi

COLI_SERVE_ARGS=(
  serve
  --model "${COLI_MODEL:-/var/lib/colibri/models}"
  --host 0.0.0.0
  --port "${COLI_PORT:-8000}"
)
# CPU-only by default for determinism; COLI_VULKAN=1 opts into the
# GPU tier (the operator wires GPU passthrough first).
if [[ "${COLI_VULKAN:-0}" != "1" ]]; then
  COLI_SERVE_ARGS+=(--gpu none)
else
  export COLI_VULKAN=1
fi
if [[ -n "${COLI_API_KEY:-}" ]]; then
  COLI_SERVE_ARGS+=(--api-key "$COLI_API_KEY")
else
  # Upstream v2.4.0 refuses a non-loopback bind without an API key
  # unless COLI_ALLOW_INSECURE_BIND=1. The documented default for
  # this LXC is unauthenticated LAN access (see the catalog warning),
  # so opt in explicitly here; an operator may set it to 0 and the
  # service will then refuse the wildcard bind as upstream intends.
  export COLI_ALLOW_INSECURE_BIND="${COLI_ALLOW_INSECURE_BIND:-1}"
fi

exec /usr/local/bin/coli "${COLI_SERVE_ARGS[@]}"
LAUNCH_EOF
chmod +x /usr/local/bin/colibri-serve

cat <<'EOF' >/etc/systemd/system/colibri.service
[Unit]
Description=Colibri MoE inference server (OpenAI-compatible)
After=network-online.target
Wants=network-online.target
Documentation=https://github.com/JustVugg/colibri

[Service]
Type=simple
User=colibri
Group=colibri
ExecStart=/usr/local/bin/colibri-serve
WorkingDirectory=/opt/colibri
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=60
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/colibri /etc/colibri
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable colibri
msg_ok "Created colibri Service"

# GPU passthrough notes (llamacpp pattern): this container is
# unprivileged; the host must pass the device through explicitly.
# The default service runs on CPU (--gpu none); enabling a GPU tier
# is an operator choice documented here, never automatic.
cat <<'EOF' >/opt/colibri/GPU_PASSTHROUGH.md
# GPU Passthrough for Colibri

Colibri runs on CPU with no GPU (upstream: "no GPU required"). The
default service runs CPU-only (`--gpu none`). A Vulkan or CUDA GPU
makes inference faster but is never required; the CPU path needs only
RAM and disk bandwidth.

## Enabling a GPU tier (optional)

For Vulkan (any GPU with a Vulkan 1.2 driver):

1. Pass the GPU through (below) and restart the container.
2. Set `COLI_VULKAN=1` in `/etc/colibri/model.env` and restart:
   `systemctl restart colibri`. (The launcher drops the default
   CPU-only `--gpu none` flag when `COLI_VULKAN=1` is set.)

For CUDA (NVIDIA only): upstream builds the CUDA engine from source
with the CUDA toolkit (`make <engine> CUDA=1` in `c/`); the prebuilt
Linux archives ship the Vulkan engines. See
https://github.com/JustVugg/colibri/blob/main/docs/cuda.md

## Required Proxmox configuration

Add the following lines to the container config on the host
(`/etc/pve/lxc/<CTID>.conf`), then restart the container:

### AMD (Vulkan / ROCm devices)

```
dev0: /dev/kfd,gid=104
dev1: /dev/dri/renderD128,gid=104
lxc.cgroup2.devices.allow: c 226:0 rwm
lxc.cgroup2.devices.allow: c 226:128 rwm
```

Adjust the render node if more than one GPU is present.

### Intel (Vulkan)

```
dev0: /dev/dri/renderD128,gid=104
lxc.cgroup2.devices.allow: c 226:128 rwm
```

### NVIDIA (Vulkan; CUDA also needs the toolkit build above)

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

Verify inside the container with `nvidia-smi` (NVIDIA), `rocm-smi`
(AMD) or `ls /dev/dri` (Intel).

## Change model

Edit `/etc/colibri/model.env`: set `COLI_MODEL` appropriately, then:

  systemctl daemon-reload
  systemctl restart colibri

For a native Colibri model directory, point `COLI_MODEL` directly at
that directory; do not run `coli import` on it (import expects a
GGUF file). For a GGUF file, import it first with
`coli import --out <dir> <file.gguf>` and point `COLI_MODEL` at the
imported directory. Import is never automatic at service start.

Models live in `/var/lib/colibri/models/`. The default model is
Ternary-Bonsai-2-4B (1.2 GB). Supported `var_colibri_model` values
(short aliases in parentheses, expanded by the installer):

- `prism-ml/Ternary-Bonsai-2-4B-gguf/Ternary-Bonsai-2-4B-Q2_0.gguf` (`bonsai-4b`, 1.2 GB)
- `prism-ml/Ternary-Bonsai-2-9B-gguf/Ternary-Bonsai-2-9B-Q2_0.gguf` (`bonsai-9b`, 2.6 GB)
- `unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF/Qwen3-Coder-30B-A3B-Instruct-UD-Q3_K_XL.gguf` (`qwen3-coder-q3`, 13.8 GB; needs at least 7 GB RAM)

## Update

The normal update command is `/usr/bin/update` inside the container
(it exists only there, not on the Proxmox host). From the Proxmox
host, run it inside the container with
`pct exec <CTID> -- /usr/bin/update`. The update entrypoint checks
for the configured release, deploys it, restarts the service, waits
for readiness and rolls back to the previous bundle on failure.

`colibri-deploy <version>` is a separate, manual file-only helper:
it replaces the files in `/opt/colibri` but does not restart the
running service and performs no readiness or rollback sequence.
After using it by hand, restart the service yourself
(`systemctl restart colibri`) and check the health endpoint.
EOF
msg_ok "Wrote GPU passthrough notes"

msg_info "Starting colibri Service"
$STD systemctl start colibri
msg_ok "Started colibri Service"

msg_info "Waiting for colibri to become healthy"
# BEGIN colibri-port-parser
# Parse COLI_PORT with the same semantics as the launcher, which
# sources model.env: quoted values, trailing comments, an optional
# export prefix, and a later assignment winning over an earlier one.
# A preserved operator config may set a non-default port; probing
# the hardcoded default would time out on a healthy service.
COLI_HEALTH_PORT="8000"
if [[ -r /etc/colibri/model.env ]]; then
  _coli_port_line="" _coli_port_value=""
  while IFS= read -r _coli_port_line || [[ -n "$_coli_port_line" ]]; do
    if [[ "$_coli_port_line" =~ ^[[:space:]]*(export[[:space:]]+)?COLI_PORT[[:space:]]*=[[:space:]]*(.*)$ ]]; then
      _coli_port_value="${BASH_REMATCH[2]}"
      case "$_coli_port_value" in
      \"*)
        _coli_port_value="${_coli_port_value#\"}"
        _coli_port_value="${_coli_port_value%%\"*}"
        ;;
      \'*)
        _coli_port_value="${_coli_port_value#\'}"
        _coli_port_value="${_coli_port_value%%\'*}"
        ;;
      *)
        _coli_port_value="${_coli_port_value%%[[:space:]]*}"
        ;;
      esac
    fi
  done </etc/colibri/model.env
  if [[ "$_coli_port_value" =~ ^[0-9]+$ ]]; then
    COLI_HEALTH_PORT="$_coli_port_value"
  fi
fi
# END colibri-port-parser
COLI_HEALTHY=""
COLI_HEALTH_DEADLINE=$((SECONDS + 300))
while ((SECONDS < COLI_HEALTH_DEADLINE)); do
  if curl -fsS --max-time 10 "http://127.0.0.1:${COLI_HEALTH_PORT}/health" >/dev/null 2>&1; then
    COLI_HEALTHY="yes"
    break
  fi
  sleep 5
done
if [[ -n "$COLI_HEALTHY" ]]; then
  msg_ok "colibri is healthy (http://127.0.0.1:${COLI_HEALTH_PORT}/health)"
else
  msg_error "colibri did not become healthy within 300 seconds. Check: journalctl -u colibri"
  exit 1
fi

# Health gate passed: record the installed release in the
# core-compatible stamp check_for_gh_release compares against
# ($HOME/.colibri). The deploy helper's /opt/colibri/VERSION is a
# different file and is seeded from on the next update check.
printf '%s\n' "${COLIBRI_VERSION}" >"${HOME:-/root}/.colibri"

motd_ssh
customize
cleanup_lxc
