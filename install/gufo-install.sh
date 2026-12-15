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

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  xz-utils \
  zstd
msg_ok "Installed Dependencies"

mkdir -p /opt/gufo/models /usr/local/lib/heretek

# Save the tap helper inside the container so update_script() can reuse it.
# The file is fetched from this repository; override with TAP_PKG_URL for a
# pinned mirror. A failed fetch only disables the tap path (Nix fallback).
TAP_PKG_URL="${TAP_PKG_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main/heretek/lib/tap-pkg.func}"
if curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 "$TAP_PKG_URL" -o /usr/local/lib/heretek/tap-pkg.func; then
  chmod 0644 /usr/local/lib/heretek/tap-pkg.func
else
  msg_error "Could not fetch tap-pkg.func; Gufo will use the Nix fallback"
  rm -f /usr/local/lib/heretek/tap-pkg.func
fi

# The tap build of Gufo links the shared rocm-runtime libraries. Both
# packages install under one prefix (/opt/gufo-tap) so the $ORIGIN/../lib
# RPATH in the standalone binary resolves libamdhip64.so and friends from
# the sibling lib/ directory, and /usr/local/bin/gufo stays a stable path
# for the service unit and operator commands. If the published tap
# manifest or package is missing, or the binary does not load, fall back
# to the Nix release build below.
#
# TAP_ROOT: /opt/gufo-tap holds both packages' current/ versions/ layouts:
#   /opt/gufo-tap/gufo/current/bin/gufo
#   /opt/gufo-tap/rocm-runtime/current/lib/libamdhip64.so ...
# The gufo payload's lib/ is merged from rocm-runtime/current/lib so the
# relative RPATH resolves without LD_LIBRARY_PATH.
GUFO_TAP_OK=0
if [[ -s /usr/local/lib/heretek/tap-pkg.func ]]; then
  # TAP_ROOT must be set before sourcing: tap-pkg.func defaults it to
  # /opt at source time, which would install under the wrong prefix.
  export TAP_ROOT="${TAP_ROOT:-/opt/gufo-tap}"
  # shellcheck disable=SC1091
  source /usr/local/lib/heretek/tap-pkg.func
  msg_info "Trying prebuilt Gufo tap package"
  if tap_pkg_install rocm-runtime && tap_pkg_install gufo; then
    gufo_bin="${TAP_ROOT}/gufo/current/bin/gufo"
    mkdir -p "${TAP_ROOT}/gufo/current/lib"
    cp -a "${TAP_ROOT}/rocm-runtime/current/lib/." "${TAP_ROOT}/gufo/current/lib/"
    if [[ -x "$gufo_bin" ]] && ! ldd "$gufo_bin" 2>&1 | grep -q 'not found'; then
      ln -sf "$gufo_bin" /usr/local/bin/gufo
      echo "tap" >"${HOME:-/root}/.gufo"
      GUFO_TAP_OK=1
      msg_ok "Installed Gufo from the Heretek tap"
    else
      msg_error "Tap Gufo binary does not load cleanly; falling back to Nix"
    fi
  else
    msg_error "No published Gufo tap package; falling back to Nix"
  fi
fi

if [[ "$GUFO_TAP_OK" != "1" ]]; then
  # Nix fallback: Gufo's release build is the Nix flake output, with ROCm
  # and the patched ROCr prebuilt on gufo.cachix.org.
  confirm_external_installer "https://nixos.org/" "https://nixos.org/nix/install"

  msg_info "Installing Nix"
  NIX_INSTALLER=$(mktemp)
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 300 https://nixos.org/nix/install -o "$NIX_INSTALLER"
  $STD sh "$NIX_INSTALLER" --daemon --yes
  rm -f "$NIX_INSTALLER"
  cat <<'EOF' >>/etc/nix/nix.conf
experimental-features = nix-command flakes
sandbox = false
extra-substituters = https://gufo.cachix.org
extra-trusted-public-keys = gufo.cachix.org-1:rfZe3n4lHINgyoACKzs5EthIZmBNvEyCCtufUpth0PE=
EOF
  systemctl restart nix-daemon
  msg_ok "Installed Nix"

  cat <<'EOF' >/usr/local/bin/gufo-build
#!/usr/bin/env bash
# Builds a Gufo release tag and points /opt/gufo/result at it.
set -euo pipefail
tag="${1:?usage: gufo-build <tag>}"
export PATH="/nix/var/nix/profiles/default/bin:${PATH}"
nix build --print-build-logs "github:gufo-org/gufo/${tag}#release" --out-link /opt/gufo/result
ln -sf /opt/gufo/result/bin/gufo /usr/local/bin/gufo
echo "${tag#v}" >"${HOME:-/root}/.gufo"
EOF
  chmod +x /usr/local/bin/gufo-build

  RELEASE=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 https://api.github.com/repos/gufo-org/gufo/releases/latest | jq -r '.tag_name')
  [[ -n "$RELEASE" && "$RELEASE" != "null" ]] || {
    msg_error "Could not read the latest Gufo release"
    exit 1
  }
  msg_info "Building Gufo ${RELEASE} (can take a while if not cached)"
  $STD /usr/local/bin/gufo-build "$RELEASE"
  msg_ok "Built Gufo ${RELEASE}"
fi

# GPU passthrough check. The service runs as root, so no group remapping
# is needed; warn only when the device nodes are missing inside the
# container, which causes a silent CPU fallback or a device-open error.
if [[ ! -e /dev/kfd ]]; then
  msg_error "Warning: /dev/kfd is missing inside the container; Gufo needs GPU passthrough for ROCm"
fi
if ! ls /dev/dri/renderD* >/dev/null 2>&1; then
  msg_error "Warning: no /dev/dri/renderD* node found inside the container; Gufo needs GPU passthrough for ROCm"
fi

msg_info "Configuring Gufo"
# Current Gufo versions have no --api-key server option and ignore any
# Authorization header, so no credential is generated here. Server
# options are accepted on either side of the modality (see
# `gufo serve --help`); GUFO_SERVER_ARGS stays for operator options
# such as --sessions. ROCm target overrides are left unset; Strix Halo
# services in this repository run without HSA_OVERRIDE_GFX_VERSION.
cat <<'EOF' >/opt/gufo/gufo.env
# Gufo server settings. Apply changes with: systemctl restart gufo
# Options are listed by: gufo serve --help and gufo serve llm --help
# Gufo ignores API keys. Clients may send any Bearer token; it is not checked.

# Model file. If it is missing and GUFO_MODEL_URL is set, the service
# downloads it before starting.
GUFO_MODEL=/opt/gufo/models/Qwen3.8-27B-UD-Q4_K_XL.gguf
GUFO_MODEL_URL=https://huggingface.co/unsloth/Qwen3.8-27B-GGUF/resolve/4ca720788d1e01f1bff70c033e0d0028fd02e502/Qwen3.8-27B-UD-Q4_K_XL.gguf

# llm, image, video, tts, asr or embedding
GUFO_MODALITY=llm

GUFO_HOST=0.0.0.0
GUFO_PORT=8080
# Server options before the modality, for example: --sessions 2
GUFO_SERVER_ARGS=
# Model options after the modality, for example:
# --speculative dflash2 --dflash-model /opt/gufo/models/Qwen3.8-27B-DFlash2-Q4_K_M.gguf
GUFO_ARGS=--context 32768
# Uncomment only if your ROCm build requires it, for example on Strix Halo:
# HSA_OVERRIDE_GFX_VERSION=11.5.1
EOF
chmod 0644 /opt/gufo/gufo.env

cat <<'EOF' >/usr/local/bin/gufo-model-fetch
#!/usr/bin/env bash
# Downloads GUFO_MODEL from GUFO_MODEL_URL when the file is missing.
set -euo pipefail
[[ -e "$GUFO_MODEL" || -z "${GUFO_MODEL_URL:-}" ]] && exit 0
mkdir -p "$(dirname "$GUFO_MODEL")"
# A partial download from another URL can't be resumed.
if [[ "$(cat "${GUFO_MODEL}.url" 2>/dev/null)" != "$GUFO_MODEL_URL" ]]; then
  rm -f "${GUFO_MODEL}.part"
  echo "$GUFO_MODEL_URL" >"${GUFO_MODEL}.url"
fi
echo "Downloading ${GUFO_MODEL_URL} to ${GUFO_MODEL}"
# A stalled transfer fails after 5 minutes; the service then retries and resumes.
curl -fL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  -C - -o "${GUFO_MODEL}.part" "$GUFO_MODEL_URL"
mv "${GUFO_MODEL}.part" "$GUFO_MODEL"
rm -f "${GUFO_MODEL}.url"
EOF
chmod +x /usr/local/bin/gufo-model-fetch
msg_ok "Configured Gufo"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/gufo.service
[Unit]
Description=Gufo inference server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/gufo/gufo.env
ExecStartPre=/usr/local/bin/gufo-model-fetch
ExecStart=/usr/local/bin/gufo serve --host ${GUFO_HOST} --port ${GUFO_PORT} $GUFO_SERVER_ARGS $GUFO_MODALITY --model ${GUFO_MODEL} $GUFO_ARGS
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=10
LimitNOFILE=65535
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q gufo
# The first start downloads the default model (about 17 GB) in the background.
systemctl start --no-block gufo
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
