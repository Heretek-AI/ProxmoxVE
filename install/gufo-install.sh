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
  git \
  gnupg \
  jq \
  xz-utils \
  zstd
msg_ok "Installed Dependencies"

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

mkdir -p /opt/gufo/models /usr/local/lib/heretek

# Save the tap helper inside the container so update_script() can reuse it.
# The file is fetched from this repository; override with TAP_PKG_URL for a
# pinned mirror. A failed fetch only disables the tap path (Nix fallback).
TAP_PKG_URL="${TAP_PKG_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main/heretek/lib/tap-pkg.func}"
if curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 "$TAP_PKG_URL" -o /usr/local/lib/heretek/tap-pkg.func; then
  chmod 0644 /usr/local/lib/heretek/tap-pkg.func
else
  msg_error "Could not fetch tap-pkg.func; Gufo will use the fallback installers"
  rm -f /usr/local/lib/heretek/tap-pkg.func
fi

# The tap build of Gufo links the shared rocm-runtime libraries. Both
# packages install under one prefix (/opt/gufo-tap) so the $ORIGIN/../lib
# RPATH in the standalone binary resolves libamdhip64.so and friends from
# the sibling lib/ directory, and /usr/local/bin/gufo stays a stable path
# for the service unit and operator commands. If the published tap
# manifest or package is missing, or the binary does not load, fall back
# to the Debian package and then the Homebrew/Nix paths below.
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
  # TAP_ROOT must be absolute: the load check resolves it from the
  # installer's working directory, but the /usr/local/bin/gufo link below
  # resolves the same string from /usr/local/bin. A relative TAP_ROOT would
  # record tap success while the service cannot execute the link.
  if [[ "$TAP_ROOT" != /* ]]; then
    TAP_ROOT="${PWD}/${TAP_ROOT}"
  fi
  export TAP_ROOT
  # shellcheck disable=SC1091
  source /usr/local/lib/heretek/tap-pkg.func
  msg_info "Trying prebuilt Gufo tap package"
  if tap_pkg_install rocm-runtime latest "${TAP_ARCH:-linux-x86_64}" && tap_pkg_install gufo latest "${TAP_ARCH:-linux-x86_64}" &&
    mkdir -p "${TAP_ROOT}/gufo/current/lib" &&
    cp -a "${TAP_ROOT}/rocm-runtime/current/lib/." "${TAP_ROOT}/gufo/current/lib/"; then
    gufo_bin="${TAP_ROOT}/gufo/current/bin/gufo"
    if [[ -x "$gufo_bin" ]] && ldd_output="$(ldd "$gufo_bin" 2>&1)" && ! grep -q 'not found' <<<"$ldd_output"; then
      ln -sf "$gufo_bin" /usr/local/bin/gufo
      # Persist the prefix so ct/gufo.sh update derives the same TAP_ROOT
      # (the default /opt/gufo-tap would miss a custom TAP_ROOT install).
      printf '%s\n' "$TAP_ROOT" >/usr/local/lib/heretek/gufo-tap-root
      echo "tap" >"${HOME:-/root}/.gufo"
      GUFO_TAP_OK=1
      msg_ok "Installed Gufo from the Heretek tap"
    else
      msg_error "Tap Gufo binary does not load cleanly; falling back"
    fi
  else
    msg_error "No published Gufo tap package; falling back"
  fi
fi

# The service unit template names the stable /usr/local/bin/gufo path;
# only the Debian package binary (/usr/bin/gufo) needs the final rewrite.
# Tap/Nix/Brew installs all create /usr/local/bin/gufo, so they must keep
# GUFO_BIN there or the rewrite would point ExecStart at a missing binary.
GUFO_BIN=/usr/local/bin/gufo
GUFO_INSTALLED=0
if [[ "$GUFO_TAP_OK" != "1" ]]; then
  # Debian package fallback (preserved from the #51 line): install the
  # upstream gufo package from the AMD ROCm and Gufo apt repositories.
  # Its ROCm 10.1 dependencies come first from AMD's apt repository, then
  # the gufo-archive-keyring package from apt.gufo.blog adds Gufo's own
  # repository.
  confirm_external_installer "https://apt.gufo.blog/" "https://apt.gufo.blog/gufo-archive-keyring.deb"

  msg_info "Configuring Gufo Apt Repository"
  # Every repository-setup step is checked explicitly: under errexit a
  # failed keyring download / AMD key import / apt-get update would abort
  # before the final install guard and never reach the Homebrew/Nix
  # fallbacks below. On any failure skip straight to those fallbacks.
  GUFO_DEB_REPO_OK=1
  install -m 0755 -d /etc/apt/keyrings || GUFO_DEB_REPO_OK=0
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]]; then
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      https://stable.repo.amd.com/rocm/gpg/packages.gpg | gpg --batch --yes --dearmor -o /etc/apt/keyrings/amdrocm.gpg || GUFO_DEB_REPO_OK=0
  fi
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]]; then
    chmod a+r /etc/apt/keyrings/amdrocm.gpg || GUFO_DEB_REPO_OK=0
    printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/amdrocm.gpg] https://stable.repo.amd.com/rocm/core/packages/debian13/ stable main\n' \
      >/etc/apt/sources.list.d/amdrocm.list || GUFO_DEB_REPO_OK=0
  fi
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]]; then
    GUFO_KEYRING_TMP=$(mktemp --suffix=.deb) || GUFO_DEB_REPO_OK=0
  fi
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]]; then
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      -o "$GUFO_KEYRING_TMP" https://apt.gufo.blog/gufo-archive-keyring.deb || GUFO_DEB_REPO_OK=0
  fi
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]]; then
    $STD apt-get install -y "$GUFO_KEYRING_TMP" || GUFO_DEB_REPO_OK=0
  fi
  rm -f "${GUFO_KEYRING_TMP:-}"
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]]; then
    $STD apt-get update || GUFO_DEB_REPO_OK=0
  fi
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]]; then
    msg_ok "Configured Gufo Apt Repository"
  else
    msg_error "Gufo Debian repository setup failed; falling back to Homebrew"
  fi

  msg_info "Installing Gufo"
  if [[ "$GUFO_DEB_REPO_OK" == "1" ]] && $STD apt-get install -y gufo && [[ -x /usr/bin/gufo ]]; then
    GUFO_INSTALLED=1
    GUFO_VERSION=$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)
    GUFO_BIN=/usr/bin/gufo
    msg_ok "Installed Gufo${GUFO_VERSION:+ ${GUFO_VERSION}}"
    # Seed the release marker with the upstream version (strip the Debian
    # revision) so check_for_gh_release compares 0.42.0 == 0.42.0 on update.
    [[ -n "$GUFO_VERSION" ]] && printf '%s\n' "${GUFO_VERSION%%-*}" >"${HOME:-/root}/.gufo"
  else
    msg_error "The gufo Debian package did not install /usr/bin/gufo; falling back to Homebrew"
  fi
fi
if [[ "$GUFO_TAP_OK" != "1" && "$GUFO_INSTALLED" != "1" ]]; then
  # Homebrew fallback (preserved from the #48 line): install the
  # heretek-ai/tap bottle as linuxbrew when the tap and Debian
  # packages are unavailable. update_script() keeps both backends
  # updatable.
  # A failed brew bootstrap/install falls through to the Nix build below
  # (see the guarded bootstrap and install condition) instead of
  # aborting, matching the tap path's fallback contract.
  GUFO_BREW_OK=0
  msg_info "Installing Homebrew & Gufo (${HERETEK_TAP:-heretek-ai/tap})"
  if ! id -u linuxbrew >/dev/null 2>&1; then
    useradd -m -s /bin/bash linuxbrew
    echo "linuxbrew ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/linuxbrew
  fi
  if [[ ! -x /home/linuxbrew/.linuxbrew/bin/brew ]]; then
    # Non-fatal: a failed bootstrap must fall through to the Nix path below
    # (the brew tap/install condition then simply fails), not abort the
    # whole install under errexit.
    if ! su - linuxbrew -c "NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""; then
      msg_error "Homebrew bootstrap failed; falling back to Nix"
    fi
  fi
  if [[ -x /home/linuxbrew/.linuxbrew/bin/brew ]] &&
    su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew tap heretek-ai/tap' &&
    su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew install heretek-ai/tap/gufo'; then
    ln -sf /home/linuxbrew/.linuxbrew/bin/gufo /usr/local/bin/gufo
    GUFO_BIN=/usr/local/bin/gufo
    GUFO_BREW_OK=1
    msg_ok "Installed Gufo via Homebrew"
    if [[ "${GUFO_INSTALL_DS41:-0}" == "1" ]]; then
      su - linuxbrew -c '/home/linuxbrew/.linuxbrew/bin/brew install heretek-ai/tap/gufo-ds41'
      ln -sf /home/linuxbrew/.linuxbrew/bin/gufo-ds41 /usr/local/bin/gufo-ds41
    fi
  else
    msg_error "Homebrew install failed; falling back to Nix"
  fi
fi

if [[ "$GUFO_TAP_OK" != "1" && "$GUFO_INSTALLED" != "1" && "${GUFO_BREW_OK:-0}" != "1" ]]; then
  # Nix fallback: Gufo's release build is the Nix flake output, with ROCm
  # and the patched ROCr prebuilt on gufo.cachix.org.
  confirm_external_installer "https://nixos.org/" "https://nixos.org/nix/install"

  msg_info "Installing Nix"
  NIX_INSTALLER=$(mktemp --suffix=.deb)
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

# GPU passthrough check. Render GID alignment ran above; warn only when
# the device nodes are missing inside the container, which causes a
# silent CPU fallback or a device-open error.
if [[ ! -e /dev/kfd ]]; then
  msg_error "Warning: /dev/kfd is missing inside the container; Gufo needs GPU passthrough for ROCm"
fi
if ! ls /dev/dri/renderD* >/dev/null 2>&1; then
  msg_error "Warning: no /dev/dri/renderD* node found inside the container; Gufo needs GPU passthrough for ROCm"
fi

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
# Split GGUFs need every shard next to GUFO_MODEL: shard 1 alone cannot
# load. For a split model (e.g. ...-00001-of-00002.gguf) also set
# GUFO_MODEL2 and GUFO_MODEL_URL2 to the second shard, e.g.:
# GUFO_MODEL2=/opt/gufo/models/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf
# GUFO_MODEL_URL2=https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf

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
# Downloads GUFO_MODEL (and GUFO_MODEL2 when set) when missing.
# Split GGUFs face the same directory: shard 1 alone cannot load, so a
# second shard configured via GUFO_MODEL2/GUFO_MODEL_URL2 is fetched too.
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
# Apply the detected Strix Halo override only (from #51); the env file
# keeps the commented example for other ROCm builds.
if [[ -n "${HSA_GFX_VERSION:-}" ]]; then
  sed -i "/^ExecStartPre=/i Environment=\"HSA_OVERRIDE_GFX_VERSION=${HSA_GFX_VERSION}\"" /etc/systemd/system/gufo.service
fi
# The unit template names the stable /usr/local/bin/gufo path; point it at
# the Debian package binary when that path installed Gufo instead.
if [[ "$GUFO_BIN" != "/usr/local/bin/gufo" ]]; then
  sed -i "s|^ExecStart=/usr/local/bin/gufo|ExecStart=${GUFO_BIN}|" /etc/systemd/system/gufo.service
fi
systemctl enable -q gufo
# The first start downloads the default model (about 17 GB) in the background.
systemctl start --no-block gufo
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
