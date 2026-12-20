#!/usr/bin/env bash
set -euo pipefail

# Artlite NPU installer (Heretek-owned). Two install paths, chosen by probing
# the tap manifest at install time:
#   tap    — Heretek-AI/homebrew-tap publishes an artlite standalone package
#            (heretek/lib/tap-pkg.func: tap_pkg_install / tap_pkg_update).
#   source — pinned uv sync --no-dev checkout under /opt/artlite.
# The tap package is not published yet (Heretek-AI/homebrew-tap#157), so the
# source path is the one that runs today. No model downloads by default.

# Remember whether the caller supplied a version: the SHA default below is
# a source pin, never a valid tap package version (tap mode wants latest).
ARTLITE_VERSION_SUPPLIED="${ARTLITE_VERSION:-}"
ARTLITE_VERSION="${ARTLITE_VERSION:-latest}"
ARTLITE_BIND="${ARTLITE_BIND:-127.0.0.1}"
ARTLITE_PORT="${ARTLITE_PORT:-8080}"
ARTLITE_MODELS_DIR="${ARTLITE_MODELS_DIR:-/opt/artlite/models}"
ARTLITE_SEED_MODELS="${ARTLITE_SEED_MODELS:-no}"
ARTLITE_ALLOW_LAN="${ARTLITE_ALLOW_LAN:-no}"
ARTLITE_TAP_PROBE="${ARTLITE_TAP_PROBE:-yes}"
ARTLITE_REPO="${ARTLITE_REPO:-https://github.com/artlite-project/artlite}"
ARTLITE_SRC_DIR="${ARTLITE_SRC_DIR:-/opt/artlite/src}"
ARTLITE_DEVICE="${ARTLITE_DEVICE:-/dev/accel/accel0}"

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
    [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]] || {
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
  if [[ -n "${ARTLITE_TAP_PROBE:-}" ]]; then
    [[ "$ARTLITE_TAP_PROBE" == "yes" || "$ARTLITE_TAP_PROBE" == "no" ]] || {
      printf 'ERROR: invalid ARTLITE_TAP_PROBE (%s)\n' "$ARTLITE_TAP_PROBE" >&2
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

# True when the tap manifest already publishes an artlite entry for this
# arch. Any probe failure (no network, no manifest) means "not published":
# the caller falls back to the source install instead of failing.
artlite_tap_available() {
  local base="${TAP_RELEASE_BASE:-}"
  local arch="${TAP_ARCH:-linux-x86_64}"
  local ver="${ARTLITE_VERSION:-latest}"
  if [[ -z "$base" ]]; then
    local repo="${TAP_REPO:-Heretek-AI/homebrew-tap}"
    if [[ "$ver" == "latest" ]]; then
      local reg
      reg="$(curl -fsSL --proto '=https' --tlsv1.2 --max-time 15 "https://raw.githubusercontent.com/${repo}/main/pkg/packages.json" 2>/dev/null)" || return 1
      ver="$(printf '%s' "$reg" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    data = {}
entry = (data.get("packages") or {}).get(sys.argv[1])
if isinstance(entry, dict) and isinstance(entry.get("version"), str):
    ver = entry["version"].strip()
    if ver:
        print(ver)
' "artlite")" || return 1
      [[ -n "$ver" ]] || return 1
    elif [[ ! "$ver" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ver" == *..* ]]; then
      return 1
    fi
    base="https://github.com/${repo}/releases/download/artlite-${ver}"
  fi
  local tmp found
  tmp="$(curl -fsSL --proto '=https' --tlsv1.2 --max-time 15 "$base/manifest.json" 2>/dev/null)" || return 1
  found="$(printf '%s' "$tmp" | python3 -c '
import json, sys
pkg, arch = sys.argv[1:3]
try:
    data = json.load(sys.stdin)
except Exception:
    data = {}
if isinstance(data.get("releases"), dict) and data.get("package") == pkg:
    for entries in data["releases"].values():
        if isinstance(entries, dict) and isinstance(entries.get(arch), dict):
            print("1")
            raise SystemExit
items = data.get("packages") or data.get("artifacts") or []
for item in items:
    if isinstance(item, dict) and (item.get("name") or item.get("pkg") or "") == pkg and (item.get("arch") or "") == arch:
        print("1")
        raise SystemExit
' "artlite" "$arch")" || return 1
  [[ "$found" == "1" ]]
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

artlite_write_service() {
  local exec_start="$1"
  mkdir -p "$(dirname "$ARTLITE_MODELS_DIR")" /opt/artlite
  install -d -m 0755 "$ARTLITE_MODELS_DIR"
  artlite_write_env
  chmod 0644 /opt/artlite/artlite.env
  # Re-checked at every service start, not only at install time: editing a
  # non-loopback bind into artlite.env without ARTLITE_ALLOW_LAN=yes there
  # keeps the service from starting instead of silently exposing the API.
  cat > /usr/local/bin/artlite-check-bind <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
bind="${ARTLITE_BIND:-127.0.0.1}"
allow="${ARTLITE_ALLOW_LAN:-no}"
if [[ "$bind" != "127.0.0.1" && "$allow" != "yes" ]]; then
  printf 'ERROR: non-loopback ARTLITE_BIND (%s) requires ARTLITE_ALLOW_LAN=yes in /opt/artlite/artlite.env\n' "$bind" >&2
  exit 1
fi
EOF
  chmod 0755 /usr/local/bin/artlite-check-bind
  cat > /etc/systemd/system/artlite-npu.service <<EOF
[Unit]
Description=Artlite NPU inference server (router mode)
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/artlite
EnvironmentFile=/opt/artlite/artlite.env
Environment=ARTLITE_MODELS_DIR=${ARTLITE_MODELS_DIR}
ExecStartPre=/usr/local/bin/artlite-check-bind
ExecStart=${exec_start} --host \${ARTLITE_BIND} --port \${ARTLITE_PORT} --models-dir \${ARTLITE_MODELS_DIR}
Restart=on-failure
RestartSec=5
LimitMEMLOCK=infinity
SupplementaryGroups=render
StandardOutput=journal
StandardError=journal
SyslogIdentifier=artlite-npu

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

artlite_write_update_script() {
  local mode="$1"
  cat > /usr/local/bin/artlite-update <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Generated by install/artlite-install.sh.mode=${mode}
version="\${1:-\${ARTLITE_VERSION:-latest}}"
source /opt/artlite/artlite.env 2>/dev/null || true
# Restart the service on any failure below: a failed update must not leave
# a previously working installation stopped (Restart=on-failure does not
# restart an explicitly stopped unit).
trap 'systemctl start artlite-npu.service 2>/dev/null || true' ERR
EOF
  if [[ "$mode" == "tap" ]]; then
    cat >> /usr/local/bin/artlite-update <<'EOF'
# shellcheck source=/dev/null
source "${ARTLITE_TAP_FUNC:-/opt/artlite/tap-pkg.func}"
tap_pkg_update artlite "$version" "${TAP_ARCH:-linux-x86_64}"
trap - ERR
systemctl restart artlite-npu.service
EOF
  else
    cat >> /usr/local/bin/artlite-update <<'EOF'
src_dir="${ARTLITE_SRC_DIR:-/opt/artlite/src}"
# Fetch and resolve the target BEFORE stopping the service, so a network
# failure or unresolvable ref leaves the running service untouched.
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
  fi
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
  local mode="${1:-source}"
  local seed_python
  if [[ "$mode" == "tap" ]]; then
    # Tap installs have no source checkout/venv; seed from a dedicated env.
    seed_python="/opt/artlite/seed-venv/bin/python"
    if [[ ! -x "$seed_python" ]]; then
      uv venv --python 3.13 /opt/artlite/seed-venv
    fi
  else
    seed_python="$ARTLITE_SRC_DIR/.venv/bin/python"
    if [[ ! -x "$seed_python" ]]; then
      printf 'ERROR: seed python not found (%s); the source install did not create its venv\n' "$seed_python" >&2
      return 1
    fi
  fi
  # Opt-in only (ARTLITE_SEED_MODELS=yes). Each repo is listed explicitly;
  # nothing downloads by default. Conversion of HF checkpoints to GGUF is
  # upstream tooling, not part of this installer.
  local hf
  hf="$(command -v hf || command -v huggingface-cli || true)"
  if [[ -z "$hf" ]]; then
    # uv is installed on PATH (/usr/local/bin/uv, see the install step); the
    # project venv intentionally contains no uv binary.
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
  source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
  color
  verb_ip6
  catch_errors
  setting_up_container
  network_check
  update_os

  artlite_validate_inputs

  msg_info "Installing Dependencies"
  # Verified against Debian 13 (trixie) amd64: g++-14 (C++23, znver5),
  # clang-19, cmake, pkg-config, libdrm-dev, ffmpeg. uv is installed below
  # (no Debian package); python3.13 satisfies upstream's >=3.12,<3.15.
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

  msg_info "Installing uv"
  if ! command -v uv >/dev/null 2>&1; then
    curl -fsSL --proto '=https' --tlsv1.2 https://astral.sh/uv/install.sh | sh
    cp "$HOME/.local/bin/uv" /usr/local/bin/uv 2>/dev/null || true
    cp "$HOME/.local/bin/uvx" /usr/local/bin/uvx 2>/dev/null || true
  fi
  export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
  msg_ok "Installed uv"

  # The service runs as root in this LXC and needs render-group access to
  # /dev/accel/accel0 (SupplementaryGroups=render in the unit). groupadd is
  # a no-op when the group already exists.
  getent group render >/dev/null 2>&1 || groupadd --system render

  mode="source"
  if [[ "${ARTLITE_TAP_PROBE:-yes}" == "yes" ]] && artlite_tap_available; then
    mode="tap"
  fi

  if [[ "$mode" == "tap" ]]; then
    msg_info "Installing Artlite from the Heretek tap"
    # tap-pkg.func is shipped by this repository; fetch it next to the env
    # file so the generated updater can source it later.
    mkdir -p /opt/artlite
    curl -fsSL --proto '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func" -o /opt/artlite/tap-pkg.func
    # shellcheck source=/dev/null
    source /opt/artlite/tap-pkg.func
    # The SHA default is a source pin, not a tap package version: with no
    # caller-supplied version, let the tap helper resolve "latest".
    ARTLITE_VERSION="${ARTLITE_VERSION_SUPPLIED:-latest}"
    tap_pkg_install artlite "$ARTLITE_VERSION" "${TAP_ARCH:-linux-x86_64}"
    ln -sf /opt/artlite/current/bin/artlite-server /usr/local/bin/artlite-server
    ln -sf /opt/artlite/current/bin/artlite-probe /usr/local/bin/artlite-probe
    msg_ok "Installed Artlite from the tap"
  else
    msg_info "Installing Artlite from source (pinned ${ARTLITE_VERSION})"
    mkdir -p /opt/artlite
    if [[ ! -d "$ARTLITE_SRC_DIR/.git" ]]; then
      git clone "$ARTLITE_REPO" "$ARTLITE_SRC_DIR"
    fi
    if [[ "$ARTLITE_VERSION" == "latest" ]]; then
      git -C "$ARTLITE_SRC_DIR" fetch --tags origin
    fi
    git -C "$ARTLITE_SRC_DIR" checkout "$(artlite_resolve_source_ref "$ARTLITE_SRC_DIR" "$ARTLITE_VERSION")"
    (
      cd "$ARTLITE_SRC_DIR"
      uv venv --python 3.13
      uv sync --no-dev --no-build
    )
    ln -sf "$ARTLITE_SRC_DIR/.venv/bin/artlite-server" /usr/local/bin/artlite-server
    ln -sf "$ARTLITE_SRC_DIR/.venv/bin/artlite-probe" /usr/local/bin/artlite-probe
    msg_ok "Installed Artlite from source"
  fi

  if [[ "$ARTLITE_SEED_MODELS" == "yes" ]]; then
    msg_info "Seeding models (opt-in ARTLITE_SEED_MODELS=yes)"
    artlite_seed_models "$mode"
    msg_ok "Seeded models"
  else
    msg_info "Skipping model seeding (default); router mode loads models on demand"
  fi

  msg_info "Creating artlite-npu service"
  artlite_warn_memlock
  artlite_write_service "/usr/local/bin/artlite-server"
  artlite_write_update_script "$mode"
  msg_ok "Created artlite-npu service"

  if [[ -e "$ARTLITE_DEVICE" ]]; then
    msg_info "Running artlite-probe (device $ARTLITE_DEVICE present)"
    artlite-probe || msg_info "artlite-probe reported problems; check journalctl -u artlite-npu"
    msg_ok "Probe finished"
  else
    msg_info "WARNING: $ARTLITE_DEVICE not present inside the container; skipping artlite-probe. Add the manual passthrough ('dev0: /dev/accel/accel0,gid=992' in /etc/pve/lxc/<CTID>.conf) on the host, then restart the container."
  fi

  msg_info "Enabling artlite-npu service"
  $STD systemctl enable --now artlite-npu.service
  msg_ok "Started artlite-npu service"

  motd_ssh
  customize
  cleanup_lxc
fi
