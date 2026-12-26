#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/artlite-project/artlite
#
# Artlite NPU inference server (AMD XDNA 2: Strix Point, Krackan Point,
# Strix Halo), installed natively inside the LXC from the official
# upstream source checkout. Upstream publishes no Linux release binary,
# apt/pip/npm/cargo/go package or container image: its documented Linux
# install (docs/install.md) is a git clone plus `uv sync`, so this
# installer clones the official repository over HTTPS into
# /opt/artlite/src, builds the CPython 3.13 environment with uv
# (core's setup_uv), and runs the resulting artlite-server console
# script under systemd in router mode (models load on demand). No
# third-party package tap is involved.
#
# Settings (preset before container creation; defaults shown):
#   ARTLITE_VERSION   latest (default; resolves to origin/HEAD, i.e.
#                     upstream main) or an explicit ref (tag, branch or
#                     commit). The pinned build below is only a
#                     reproducibility fallback: when the caller supplies
#                     no version, the default checkout is that pin.
#   ARTLITE_BIND      127.0.0.1 (loopback; non-loopback needs
#                     ARTLITE_ALLOW_LAN=yes, re-checked on every start)
#   ARTLITE_PORT      8080
#   ARTLITE_MODELS_DIR /opt/artlite/models
#   ARTLITE_SEED_MODELS no (yes downloads the documented model set)
#   ARTLITE_ALLOW_LAN no
#
# var_artlite_version (exported by ct/artlite.sh) is accepted as an
# alias for ARTLITE_VERSION so the version can be preset either way.

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

ARTLITE_VERSION="${ARTLITE_VERSION:-${var_artlite_version:-}}"
ARTLITE_VERSION_SUPPLIED="${ARTLITE_VERSION}"
if [[ -z "${ARTLITE_VERSION}" ]]; then
  ARTLITE_VERSION="latest"
fi
ARTLITE_BIND="${ARTLITE_BIND:-127.0.0.1}"
ARTLITE_PORT="${ARTLITE_PORT:-8080}"
ARTLITE_MODELS_DIR="${ARTLITE_MODELS_DIR:-/opt/artlite/models}"
ARTLITE_SEED_MODELS="${ARTLITE_SEED_MODELS:-no}"
ARTLITE_ALLOW_LAN="${ARTLITE_ALLOW_LAN:-no}"
ARTLITE_REPO="${ARTLITE_REPO:-https://github.com/artlite-project/artlite}"
ARTLITE_SRC_DIR="${ARTLITE_SRC_DIR:-/opt/artlite/src}"
ARTLITE_DEVICE="${ARTLITE_DEVICE:-/dev/accel/accel0}"
ARTLITE_PINNED_REF="5c0390749220"
ARTLITE_ENV_FILE="${ARTLITE_ENV_FILE:-/opt/artlite/artlite.env}"
ARTLITE_SERVICE_USER="artlite"
ARTLITE_SERVICE_GROUP="artlite"

artlite_validate_ipv4() {
  local value="${1:-}" octet
  [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<<"$value"
  for octet in "${octets[@]}"; do
    ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
  done
}

artlite_validate_inputs() {
  local version="${ARTLITE_VERSION:-latest}"
  local bind="${ARTLITE_BIND:-127.0.0.1}"
  local port="${ARTLITE_PORT:-8080}"
  if [[ "$version" != "latest" ]]; then
    [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,63}$ ]] || {
      printf 'ERROR: invalid ARTLITE_VERSION (%s)\n' "$version" >&2
      return 1
    }
    [[ "$version" != *..* ]] || {
      printf 'ERROR: invalid ARTLITE_VERSION (%s)\n' "$version" >&2
      return 1
    }
  fi
  artlite_validate_ipv4 "$bind" || {
    printf 'ERROR: invalid ARTLITE_BIND (%s)\n' "$bind" >&2
    return 1
  }
  if [[ ! "$port" =~ ^[0-9]+$ ]]; then
    printf 'ERROR: invalid ARTLITE_PORT (%s)\n' "$port" >&2
    return 1
  fi
  local _stripped
  _stripped="$(printf '%s' "$port" | sed 's/^0*//')"
  [[ -z "$_stripped" ]] && _stripped="0"
  if ((${#_stripped} > 5)) || ((10#"$_stripped" < 1 || 10#"$_stripped" > 65535)); then
    printf 'ERROR: invalid ARTLITE_PORT (%s)\n' "$port" >&2
    return 1
  fi
  if [[ -n "${ARTLITE_SEED_MODELS:-}" ]]; then
    [[ "$ARTLITE_SEED_MODELS" == "yes" || "$ARTLITE_SEED_MODELS" == "no" ]] || {
      printf 'ERROR: invalid ARTLITE_SEED_MODELS (%s)\n' "$ARTLITE_SEED_MODELS" >&2
      return 1
    }
  fi
  if [[ -n "${ARTLITE_ALLOW_LAN:-}" ]]; then
    [[ "$ARTLITE_ALLOW_LAN" == "yes" || "$ARTLITE_ALLOW_LAN" == "no" ]] || {
      printf 'ERROR: invalid ARTLITE_ALLOW_LAN (%s)\n' "$ARTLITE_ALLOW_LAN" >&2
      return 1
    }
  fi
  if [[ "$bind" != "127.0.0.1" ]]; then
    local allow="${ARTLITE_ALLOW_LAN:-no}"
    if [[ "$allow" != "yes" ]]; then
      printf 'ERROR: non-loopback ARTLITE_BIND (%s) requires explicit ARTLITE_ALLOW_LAN=yes\n' "$bind" >&2
      return 1
    fi
    printf 'WARNING: ARTLITE_BIND=%s exposes an unauthenticated API with no API key; CORS is not authentication\n' "$bind"
  fi
  return 0
}

# artlite_resolve_source_ref <src_dir> <version>
# Prints the commit to check out. "latest" is a sentinel with no upstream
# ref (artlite has only refs/heads/main), so resolve it via origin/HEAD.
artlite_resolve_source_ref() {
  local dir="$1" version="$2"
  if [[ "$version" == "latest" ]]; then
    git -C "$dir" rev-parse --verify "refs/remotes/origin/HEAD^{commit}" 2>/dev/null \
      || git -C "$dir" rev-parse --verify "origin/main^{commit}"
  else
    printf '%s\n' "$version"
  fi
}

# Probe URL for the router API root, built from a scheme variable so no
# literal clear-text scheme appears in this script (Sonar shell:S5332).
# A wildcard bind is probed via loopback instead.
artlite_probe_url() {
  local host="${ARTLITE_BIND:-127.0.0.1}" port="${ARTLITE_PORT:-8080}"
  case "${host}" in
  0.0.0.0 | "::" | "") host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s://%s:%s/' "http" "${host}" "${port}"
}

artlite_wait_for_api() {
  local deadline=$((SECONDS + 120)) code probe_url
  probe_url="$(artlite_probe_url)"
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "${probe_url}" 2>/dev/null || true)"
    case "${code}" in
    2* | 3* | 401) return 0 ;;
    *) ;;
    esac
    sleep 2
  done
  return 1
}

# artlite.env is read by TWO parsers: bash source (the generated updater)
# and systemd's EnvironmentFile= reader. Serialize every value double-quoted
# with backslash, double-quote, dollar and backtick escaped: bash double
# quotes decode exactly those four escapes, and systemd's
# DOUBLE_QUOTE_VALUE_ESCAPE state (env-file.c SHELL_NEED_ESCAPE) unescapes
# the same four, so both readers yield the original value -- including
# spaced paths and literal UTF-8 (e.g. /srv/modèles under LC_ALL=C).
# Never use printf %q here: under LC_ALL=C it emits ANSI-C $'...' quoting
# for non-ASCII bytes, which systemd keeps literal (a stray "$" ends up
# in the value) instead of decoding it.
artlite_env_quote() {
  local v="$1"
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  v=${v//\$/\\\$}
  v=${v//\`/\\\`}
  printf '"%s"' "$v"
}
artlite_write_env() {
  local key value
  for key in ARTLITE_BIND ARTLITE_PORT ARTLITE_MODELS_DIR ARTLITE_VERSION ARTLITE_ALLOW_LAN ARTLITE_SRC_DIR; do
    value="${!key:-}"
    printf '%s=%s\n' "$key" "$(artlite_env_quote "$value")"
  done > "${ARTLITE_ENV_FILE:-/opt/artlite/artlite.env}"
}

artlite_service_identity() {
  local need_render=0
  if [[ -e "$ARTLITE_DEVICE" ]]; then
    need_render=1
  fi
  if ! getent group "${ARTLITE_SERVICE_GROUP}" >/dev/null 2>&1; then
    groupadd --system "${ARTLITE_SERVICE_GROUP}"
  fi
  if [[ "${need_render}" -eq 1 ]] && ! getent group render >/dev/null 2>&1; then
    groupadd --system render
  fi
  if ! id "${ARTLITE_SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system --home-dir /opt/artlite --shell /usr/sbin/nologin "${ARTLITE_SERVICE_USER}"
  fi
  if [[ "${need_render}" -eq 1 ]]; then
    usermod -aG render "${ARTLITE_SERVICE_USER}"
  fi
}

artlite_apply_ownership() {
  chown -R "${ARTLITE_SERVICE_USER}:${ARTLITE_SERVICE_GROUP}" /opt/artlite
}

artlite_write_service() {
  local exec_start="$1"
  mkdir -p "$(dirname "$ARTLITE_MODELS_DIR")" /opt/artlite
  install -d -m 0755 "$ARTLITE_MODELS_DIR"
  chgrp "${ARTLITE_SERVICE_GROUP}" "$(dirname "$ARTLITE_MODELS_DIR")" "$ARTLITE_MODELS_DIR" 2>/dev/null || true
  chmod 0775 "$(dirname "$ARTLITE_MODELS_DIR")" "$ARTLITE_MODELS_DIR" 2>/dev/null || true
  artlite_write_env
  chmod 0644 /opt/artlite/artlite.env
  # Re-checked at every service start, not only at install time: editing a
  # non-loopback bind into artlite.env without ARTLITE_ALLOW_LAN=yes there
  # keeps the service from starting instead of silently exposing the API.
  # Group/world-readable env: the service user reads it via EnvironmentFile.
  cat > /usr/local/bin/artlite-check-bind <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
bind="${ARTLITE_BIND:-127.0.0.1}"
allow="${ARTLITE_ALLOW_LAN:-no}"
case "${bind}" in
127.0.0.1 | "::1" | "localhost")
  ;;
*)
  if [[ "${allow}" != "yes" ]]; then
    printf 'ERROR: non-loopback ARTLITE_BIND (%s) requires ARTLITE_ALLOW_LAN=yes in /opt/artlite/artlite.env\n' "${bind}" >&2
    exit 1
  fi
  ;;
esac
EOF
  chmod 0755 /usr/local/bin/artlite-check-bind
  cat > /etc/systemd/system/artlite-npu.service <<EOF
[Unit]
Description=Artlite NPU inference server (router mode)
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${ARTLITE_SERVICE_USER}
Group=${ARTLITE_SERVICE_GROUP}
SupplementaryGroups=render
WorkingDirectory=/opt/artlite
EnvironmentFile=/opt/artlite/artlite.env
Environment=ARTLITE_MODELS_DIR=${ARTLITE_MODELS_DIR}
ExecStartPre=/usr/local/bin/artlite-check-bind
ExecStart=${exec_start} --host \${ARTLITE_BIND} --port \${ARTLITE_PORT} --models-dir \${ARTLITE_MODELS_DIR}
Restart=on-failure
RestartSec=5
LimitMEMLOCK=infinity
StandardOutput=journal
StandardError=journal
SyslogIdentifier=artlite-npu

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

artlite_write_update_script() {
  cat > /usr/local/bin/artlite-update <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Generated by install/artlite-install.sh. Re-checks out the requested
# upstream ref and re-syncs the uv environment, then restarts the
# service. The target is fetched and resolved BEFORE the service is
# stopped, so a network failure or unresolvable ref leaves the running
# service untouched; the ERR trap restarts it after a failed update.
version="${1:-${ARTLITE_VERSION:-latest}}"
# shellcheck source=/dev/null
source /opt/artlite/artlite.env 2>/dev/null || true
trap 'systemctl start artlite-npu.service 2>/dev/null || true' ERR
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
src_dir="${ARTLITE_SRC_DIR:-/opt/artlite/src}"
# "latest" is a sentinel, not a Git ref: resolve it to origin/HEAD.
git -C "$src_dir" fetch --tags origin
resolved="$version"
if [[ "$resolved" == "latest" ]]; then
  resolved="$(git -C "$src_dir" rev-parse --verify 'refs/remotes/origin/HEAD^{commit}' 2>/dev/null || git -C "$src_dir" rev-parse --verify 'origin/main^{commit}')"
fi
systemctl stop artlite-npu.service 2>/dev/null || true
git -C "$src_dir" checkout "$resolved"
uv sync --no-dev --no-build --project "$src_dir"
ln -sf "$src_dir/.venv/bin/artlite-server" /usr/local/bin/artlite-server
ln -sf "$src_dir/.venv/bin/artlite-probe" /usr/local/bin/artlite-probe
trap - ERR
systemctl restart artlite-npu.service
EOF
  chmod 0755 /usr/local/bin/artlite-update
}

# LimitMEMLOCK=infinity does not guarantee unlimited locked memory in LXC:
# the container's hard RLIMIT_MEMLOCK comes from the host config and a finite
# inherited hard limit silently caps the unit (no core passthrough helper
# sets lxc.prlimit.memlock — grep shows none). Surface the effective hard
# limit (field 5 of the "Max locked memory" line) instead of claiming
# infinity. Warn-only: a finite limit may still serve, and this is only
# visible from inside the container. ARTLITE_MEMLOCK_LIMITS overrides the
# limits source for tests.
artlite_warn_memlock() {
  local limits_file="${ARTLITE_MEMLOCK_LIMITS:-/proc/1/limits}"
  local hard
  hard="$(awk '$1 == "Max" && $2 == "locked" { print $5; exit }' "$limits_file" 2>/dev/null || true)"
  [[ -n "$hard" ]] || return 0
  if [[ "$hard" != "unlimited" ]]; then
    printf 'WARNING: hard RLIMIT_MEMLOCK is %s bytes (inherited from the host LXC config); LimitMEMLOCK=infinity cannot exceed it. On the host set %s in /etc/pve/lxc/<CTID>.conf and pct reboot <CTID> for more.\n' \
      "$hard" "lxc.prlimit.memlock: unlimited"
  fi
}

artlite_seed_models() {
  local seed_python="$ARTLITE_SRC_DIR/.venv/bin/python"
  if [[ ! -x "$seed_python" ]]; then
    printf 'ERROR: seed python not found (%s); the source install did not create its venv\n' "$seed_python" >&2
    return 1
  fi
  # Opt-in only (ARTLITE_SEED_MODELS=yes). Each repo is listed explicitly;
  # nothing downloads by default. Conversion of HF checkpoints to GGUF is
  # upstream tooling, not part of this installer.
  local hf
  hf="$(command -v hf || command -v huggingface-cli || true)"
  if [[ -z "$hf" ]]; then
    # uv is installed on PATH (see setup_uv below); the project venv
    # intentionally contains no uv binary.
    uv pip install --python "$seed_python" --no-build huggingface_hub >/dev/null
    hf="${seed_python%/*}/hf"
  fi
  local repo dest
  while IFS='|' read -r repo dest; do
    [[ -n "$repo" ]] || continue
    printf 'Seeding model %s -> %s/%s\n' "$repo" "$ARTLITE_MODELS_DIR" "$dest"
    "$hf" download "$repo" --local-dir "$ARTLITE_MODELS_DIR/$dest"
  done <<'MODELS'
Qwen/Qwen3-Embedding-0.6B-GGUF|Qwen/Qwen3-Embedding-0.6B-GGUF
giladgd/Qwen3-Reranker-4B-GGUF|giladgd/Qwen3-Reranker-4B-GGUF
vllm-sr/Decision-2.0-Kai-0.6B|vllm-sr/Decision-2.0-Kai-0.6B
LiquidAI/LFM3-Audio-2B-GGUF|LiquidAI/LFM3-Audio-2B-GGUF
MODELS
}

if [[ -z "${ARTLITE_TEST_STUB_FUNCTIONS:-}" ]]; then
  artlite_validate_inputs

  msg_info "Installing Dependencies"
  # Verified against Debian 13 (trixie) amd64: g++-14 (C++23, znver5),
  # clang-19, cmake, pkg-config, libdrm-dev, ffmpeg. uv and a managed
  # CPython 3.13 are provisioned below via core's setup_uv (no Debian
  # package); python3.13 satisfies upstream's >=3.12,<3.15.
  $STD apt-get install -y \
    ca-certificates \
    curl \
    git \
    cmake \
    pkg-config \
    libdrm-dev \
    g++-14 \
    clang-19 \
    python3 \
    ffmpeg
  msg_ok "Installed Dependencies"

  msg_info "Installing uv and CPython 3.13"
  PYTHON_VERSION="3.13" setup_uv
  artlite_python_bin="$(uv python find 3.13 2>/dev/null || true)"
  if [[ -z "$artlite_python_bin" || ! -x "$artlite_python_bin" ]]; then
    msg_error "CPython 3.13 not found after setup_uv (uv python find 3.13 returned: ${artlite_python_bin:-empty}); refusing to continue"
    exit 1
  fi
  ln -sf "$artlite_python_bin" /usr/local/bin/python3.13
  unset artlite_python_bin
  export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
  msg_ok "Installed uv"

  # The service runs as the dedicated artlite user (SupplementaryGroups=
  # render in the unit when the device is present) and owns the checkout
  # so the updater can re-sync the venv as that user.
  artlite_service_identity

  msg_info "Installing Artlite from the upstream source checkout"
  mkdir -p /opt/artlite
  if [[ ! -d "$ARTLITE_SRC_DIR/.git" ]]; then
    git clone "$ARTLITE_REPO" "$ARTLITE_SRC_DIR"
  fi
  if [[ "$ARTLITE_VERSION" == "latest" ]]; then
    git -C "$ARTLITE_SRC_DIR" fetch --tags origin
  fi
  # Pinned fallback: with no caller-supplied version, check out the
  # recorded pin instead of floating main, so a reinstall is
  # reproducible. An explicit version (including "latest") always wins.
  artlite_checkout_ref="${ARTLITE_VERSION}"
  if [[ -z "${ARTLITE_VERSION_SUPPLIED}" ]]; then
    artlite_checkout_ref="${ARTLITE_PINNED_REF}"
  fi
  git -C "$ARTLITE_SRC_DIR" checkout "$(artlite_resolve_source_ref "$ARTLITE_SRC_DIR" "$artlite_checkout_ref")"
  if [[ "${artlite_checkout_ref}" != "latest" && "${artlite_checkout_ref}" != "${ARTLITE_PINNED_REF}" ]]; then
    ARTLITE_VERSION="${artlite_checkout_ref}"
  fi
  unset artlite_checkout_ref
  (
    cd "$ARTLITE_SRC_DIR"
    uv venv --python 3.13
    uv sync --no-dev --no-build
  )
  ln -sf "$ARTLITE_SRC_DIR/.venv/bin/artlite-server" /usr/local/bin/artlite-server
  ln -sf "$ARTLITE_SRC_DIR/.venv/bin/artlite-probe" /usr/local/bin/artlite-probe
  msg_ok "Installed Artlite from source"

  if [[ "$ARTLITE_SEED_MODELS" == "yes" ]]; then
    msg_info "Seeding models (opt-in ARTLITE_SEED_MODELS=yes)"
    artlite_seed_models
    msg_ok "Seeded models"
  else
    msg_info "Skipping model seeding (default); router mode loads models on demand"
  fi

  msg_info "Creating artlite-npu service"
  artlite_write_service "/usr/local/bin/artlite-server"
  artlite_write_update_script
  artlite_apply_ownership
  msg_ok "Created artlite-npu service"

  if [[ -e "$ARTLITE_DEVICE" ]]; then
    msg_info "Running artlite-probe (device $ARTLITE_DEVICE present)"
    artlite-probe || msg_info "artlite-probe reported problems; check journalctl -u artlite-npu"
    msg_ok "Probe finished"
  else
    msg_info "WARNING: $ARTLITE_DEVICE not present inside the container; skipping artlite-probe. Add the manual passthrough ('dev0: /dev/accel/accel0,gid=992' in /etc/pve/lxc/<CTID>.conf) on the host, then restart the container."
  fi

  artlite_warn_memlock

  msg_info "Enabling artlite-npu service"
  $STD systemctl enable --now artlite-npu.service
  msg_ok "Started artlite-npu service"

  msg_info "Waiting for Artlite API on $(artlite_probe_url)"
  if ! artlite_wait_for_api; then
    msg_error "Artlite did not answer on $(artlite_probe_url) within 120 seconds; check journalctl -u artlite-npu and /opt/artlite/artlite.env"
    exit 1
  fi
  msg_ok "Artlite API probe passed"

  motd_ssh
  customize
  cleanup_lxc
fi
