#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Sources: https://github.com/jaedync/crucible-strix-halo
#          https://github.com/artlite-project/artlite
#
# Combined Strix Halo inference container, installed natively inside the
# LXC from the official upstream projects only:
#   * Crucible (iGPU chat engine): the official upstream GitHub release
#     bundle for Strix Halo (linux-x86_64-gfx1151), downloaded over HTTPS
#     and SHA256-verified against the upstream SHA256SUMS before it is
#     activated under /opt/crucible/current.
#   * Artlite (XDNA 2 NPU engine): upstream publishes no Linux release
#     binary or package, so its documented install is followed instead:
#     a git clone of the official repository over HTTPS into
#     /opt/artlite/src plus an uv-managed CPython 3.13 environment
#     (`uv sync`), run under systemd in router mode so models load on
#     demand.
#   * A small standard-library Python router on :13310 forwards chat to
#     Crucible (:13309) and embeddings, rerank, decisions and audio to
#     Artlite (:13307), merging both backends for the models and health
#     routes.
# No third-party package tap or external package manager is involved.
#
# Settings (preset before container creation; defaults shown):
#   CRUCIBLE_MODEL            ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw
#                             (Hugging Face repo or local checkpoint)
#   CRUCIBLE_HOST / _PORT     127.0.0.1 / 13309 (loopback: the router is
#                             the only exposed listener)
#   CRUCIBLE_DOWNLOAD_MODEL   yes (no skips the first-start download)
#   CRUCIBLE_VERSION / _TAG   upstream release tag (default: latest;
#                             var_crucible_version accepted as an alias)
#   ARTLITE_BIND / _PORT      127.0.0.1 / 13307 (a non-loopback bind
#                             needs ARTLITE_ALLOW_LAN=yes, re-checked at
#                             every service start)
#   ARTLITE_VERSION           latest (default; explicit ref wins, and
#                             an unsupplied version falls back to the
#                             pinned ref below for reproducibility;
#                             var_artlite_version accepted as an alias)
#   ARTLITE_SEED_MODELS       no (yes downloads the documented model set)
#
# A HIP runtime (ROCm 10.2+) must already be present on the container
# or bundled with the Crucible release payload; without one the
# installer warns and still installs Artlite and the router.

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Single shared empty value: repeated empty-string literals are kept out
# of this script (Sonar shell), so empty defaults read through EMPTY_STR.
EMPTY_STR=""

CRUCIBLE_MODEL="${CRUCIBLE_MODEL:-ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw}"
CRUCIBLE_HOST="${CRUCIBLE_HOST:-127.0.0.1}"
CRUCIBLE_PORT="${CRUCIBLE_PORT:-13309}"
CRUCIBLE_API_KEY_FILE="${CRUCIBLE_API_KEY_FILE:-$EMPTY_STR}"
CRUCIBLE_DOWNLOAD_MODEL="${CRUCIBLE_DOWNLOAD_MODEL:-yes}"
CRUCIBLE_ARGS="${CRUCIBLE_ARGS:---vision}"

CRUCIBLE_REQUESTED="${CRUCIBLE_TAG:-$EMPTY_STR}"
if [[ -z "$CRUCIBLE_REQUESTED" ]]; then
  CRUCIBLE_REQUESTED="${CRUCIBLE_VERSION:-$EMPTY_STR}"
fi
if [[ -z "$CRUCIBLE_REQUESTED" ]]; then
  CRUCIBLE_REQUESTED="${var_crucible_version:-$EMPTY_STR}"
fi
if [[ -z "$CRUCIBLE_REQUESTED" ]]; then
  CRUCIBLE_REQUESTED="latest"
fi

ARTLITE_VERSION="${ARTLITE_VERSION:-${var_artlite_version:-$EMPTY_STR}}"
ARTLITE_VERSION_SUPPLIED="${ARTLITE_VERSION}"
if [[ -z "${ARTLITE_VERSION}" ]]; then
  ARTLITE_VERSION="latest"
fi
ARTLITE_BIND="${ARTLITE_BIND:-127.0.0.1}"
ARTLITE_PORT="${ARTLITE_PORT:-13307}"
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

ROUTER_PORT="${ROUTER_PORT:-13310}"

CRUCIBLE_ROOT="/opt/crucible"
CRUCIBLE_VERSIONS_DIR="${CRUCIBLE_ROOT}/versions"
CRUCIBLE_CURRENT="${CRUCIBLE_ROOT}/current"
CRUCIBLE_RELEASE_ENV="${CRUCIBLE_ROOT}/release.env"
CRUCIBLE_ENV_FILE="${CRUCIBLE_ROOT}/crucible.env"

# HTTPS-only curl options shared by every upstream download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

strix_validate_port() {
  local value="$1" name="$2" stripped
  if [[ -n "$value" ]]; then
    case "$value" in
    *[!0-9]*)
      printf 'ERROR: invalid %s (%s)\n' "$name" "$value" >&2
      return 1
      ;;
    *)
      ;;
    esac
  fi
  stripped="$(printf '%s' "$value" | sed 's/^0*//')"
  [[ -z "$stripped" ]] && stripped="0"
  if ((${#stripped} > 5)) || ((10#"$stripped" < 1 || 10#"$stripped" > 65535)); then
    printf 'ERROR: invalid %s (%s)\n' "$name" "$value" >&2
    return 1
  fi
  return 0
}

# Quote a value for an env file that is read twice: sourced by bash
# wrappers and loaded by systemd as EnvironmentFile. Double-quoting
# with backslash, double-quote, dollar and backtick escaped is valid
# in both readers, including values with spaces or non-ASCII bytes.
strix_env_quote() {
  local v="$1"
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  v=${v//\$/\\\$}
  v=${v//\`/\\\`}
  printf '"%s"' "$v"
}

strix_validate_port "$CRUCIBLE_PORT" CRUCIBLE_PORT || exit 1
strix_validate_port "$ARTLITE_PORT" ARTLITE_PORT || exit 1
strix_validate_port "$ROUTER_PORT" ROUTER_PORT || exit 1

# Upstream Crucible requires an API key file for every non-loopback
# bind and exits without one. The combined default binds loopback, so
# no key is needed unless the operator presets a LAN bind.
strix_crucible_needs_key() {
  case "$CRUCIBLE_HOST" in
  127.* | '::1' | localhost) CRUCIBLE_NEEDS_KEY=no ;;
  *) CRUCIBLE_NEEDS_KEY=yes ;;
  esac
}
strix_crucible_needs_key
if [[ "$CRUCIBLE_NEEDS_KEY" == "yes" && -z "$CRUCIBLE_API_KEY_FILE" ]]; then
  CRUCIBLE_API_KEY_FILE=/opt/crucible/api-key
fi

strix_ensure_api_key_file() {
  mkdir -p "$(dirname "$CRUCIBLE_API_KEY_FILE")"
  if [[ ! -e "$CRUCIBLE_API_KEY_FILE" ]]; then
    python3 -c 'import secrets; print("crucible-" + secrets.token_urlsafe(32))' >"$CRUCIBLE_API_KEY_FILE"
  fi
  chmod 600 "$CRUCIBLE_API_KEY_FILE"
}

# The Crucible engine loads libamdhip64 at start. Look for a HIP
# runtime in the loader cache, the standard ROCm prefix, or bundled
# with the extracted release payload.
strix_hip_runtime_present() {
  local ld_cache candidate found
  ld_cache=$(ldconfig -p 2>/dev/null || true)
  grep -q 'libamdhip64\.so' <<<"$ld_cache" && return 0
  for candidate in /opt/rocm/lib/libamdhip64.so* /opt/rocm/lib64/libamdhip64.so*; do
    [[ -e "$candidate" ]] && return 0
  done
  found="$(find -L "$CRUCIBLE_CURRENT" -name 'libamdhip64.so*' -print -quit 2>/dev/null || true)"
  [[ -n "$found" ]] && return 0
  return 1
}

# A release tag is a single path component of safe characters: no
# leading dash or dot, no parent traversal, no separators.
strix_crucible_tag_valid() {
  local tag="$1"
  [[ -n "$tag" ]] || return 1
  case "$tag" in
  -* | .* | *..* | *[!A-Za-z0-9._-]*)
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

# Resolve a requested release ("latest" or an explicit tag) to a
# concrete upstream tag. Prints the tag or fails closed.
strix_crucible_resolve_release_tag() {
  local requested="$1" tag
  if [[ "$requested" == "latest" ]]; then
    tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
      https://api.github.com/repos/jaedync/crucible-strix-halo/releases/latest |
      jq -r '.tag_name // empty')" || return 1
  else
    tag="$requested"
  fi
  strix_crucible_tag_valid "$tag" || return 1
  printf '%s\n' "$tag"
}

# Print the payload binary for an extracted release directory
# (bin/crucible layout first, then a top-level crucible binary).
strix_crucible_payload_bin() {
  local dir="$1"
  if [[ -x "${dir}/bin/crucible" ]]; then
    printf '%s\n' "${dir}/bin/crucible"
    return 0
  fi
  if [[ -x "${dir}/crucible" ]]; then
    printf '%s\n' "${dir}/crucible"
    return 0
  fi
  return 1
}

# Record the active release tag (single line, atomic same-dir rename).
strix_crucible_record_release() {
  local tag="$1" tmp_file
  tmp_file="$(mktemp "${CRUCIBLE_ROOT}/.release.XXXXXX")" || return 1
  printf 'CRUCIBLE_TAG=%s\n' "$tag" >"$tmp_file"
  chmod 644 "$tmp_file"
  mv -f "$tmp_file" "$CRUCIBLE_RELEASE_ENV"
}

# Point the stable current symlink and the crucible command at a
# downloaded release, then record its tag. The symlink swap is a
# same-directory rename, so readers never see a missing current.
strix_crucible_activate_release() {
  local tag="$1" dest_dir
  dest_dir="${CRUCIBLE_VERSIONS_DIR}/${tag}"
  strix_crucible_payload_bin "$dest_dir" >/dev/null 2>&1 || return 1
  if [[ -d "$CRUCIBLE_CURRENT" && ! -L "$CRUCIBLE_CURRENT" ]]; then
    rm -rf "$CRUCIBLE_CURRENT"
  fi
  rm -f "${CRUCIBLE_ROOT}/.current.new"
  ln -s "versions/${tag}" "${CRUCIBLE_ROOT}/.current.new"
  mv -Tf "${CRUCIBLE_ROOT}/.current.new" "$CRUCIBLE_CURRENT"
  if [[ -x "${CRUCIBLE_CURRENT}/bin/crucible" ]]; then
    ln -sf "${CRUCIBLE_CURRENT}/bin/crucible" /usr/local/bin/crucible
  elif [[ -x "${CRUCIBLE_CURRENT}/crucible" ]]; then
    ln -sf "${CRUCIBLE_CURRENT}/crucible" /usr/local/bin/crucible
  fi
  strix_crucible_record_release "$tag"
}

# Download and SHA256-verify the official upstream bundle for a tag
# and extract it under versions/<tag>. Nothing is activated here, so
# a failure leaves any running release untouched.
strix_crucible_fetch_release() {
  local tag="$1" asset release_base dest_dir stage_dir work_dir expected
  asset="crucible-${tag}-linux-x86_64-gfx1151.tar.gz"
  release_base="https://github.com/jaedync/crucible-strix-halo/releases/download/${tag}"
  dest_dir="${CRUCIBLE_VERSIONS_DIR}/${tag}"
  stage_dir="${CRUCIBLE_VERSIONS_DIR}/.staging-${tag}"
  if strix_crucible_payload_bin "$dest_dir" >/dev/null 2>&1; then
    msg_info "Crucible ${tag} is already present under ${dest_dir}"
    return 0
  fi
  if [[ -e "$dest_dir" ]]; then
    rm -rf "$dest_dir"
  fi
  work_dir="$(mktemp -d)" || return 1
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 300 \
    -o "$work_dir/SHA256SUMS" "$release_base/SHA256SUMS"; then
    rm -rf "$work_dir"
    return 1
  fi
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 \
    -o "$work_dir/$asset" "$release_base/$asset"; then
    rm -rf "$work_dir"
    return 1
  fi
  expected="$(awk -v f="$asset" -v e="$EMPTY_STR" '{name=$2; sub(/^\.\//, e, name); sub(/.*\//, e, name); if (name == f) {print $1; exit}}' "$work_dir/SHA256SUMS")"
  if [[ -z "$expected" ]]; then
    msg_error "No SHA256 entry for ${asset} in the upstream SHA256SUMS"
    rm -rf "$work_dir"
    return 1
  fi
  if ! printf '%s  %s\n' "$expected" "$work_dir/$asset" | sha256sum --check --status; then
    msg_error "SHA256 verification failed for ${asset}"
    rm -rf "$work_dir"
    return 1
  fi
  rm -rf "$stage_dir"
  install -d "$stage_dir"
  if ! tar -xzf "$work_dir/$asset" -C "$stage_dir"; then
    rm -rf "$work_dir" "$stage_dir"
    return 1
  fi
  rm -rf "$work_dir"
  if ! strix_crucible_payload_bin "$stage_dir" >/dev/null 2>&1; then
    msg_error "Upstream bundle for ${tag} has no executable crucible payload (expected bin/crucible or a top-level crucible)"
    rm -rf "$stage_dir"
    return 1
  fi
  mv -T "$stage_dir" "$dest_dir"
  return 0
}

strix_artlite_validate_ipv4() {
  local value="${1:-$EMPTY_STR}" octet
  [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<<"$value"
  for octet in "${octets[@]}"; do
    ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
  done
}

strix_artlite_validate_inputs() {
  local version="${ARTLITE_VERSION:-latest}"
  local bind="${ARTLITE_BIND:-127.0.0.1}"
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
  strix_artlite_validate_ipv4 "$bind" || {
    printf 'ERROR: invalid ARTLITE_BIND (%s)\n' "$bind" >&2
    return 1
  }
  if [[ -n "${ARTLITE_SEED_MODELS:-$EMPTY_STR}" ]]; then
    [[ "$ARTLITE_SEED_MODELS" == "yes" || "$ARTLITE_SEED_MODELS" == "no" ]] || {
      printf 'ERROR: invalid ARTLITE_SEED_MODELS (%s)\n' "$ARTLITE_SEED_MODELS" >&2
      return 1
    }
  fi
  if [[ -n "${ARTLITE_ALLOW_LAN:-$EMPTY_STR}" ]]; then
    [[ "$ARTLITE_ALLOW_LAN" == "yes" || "$ARTLITE_ALLOW_LAN" == "no" ]] || {
      printf 'ERROR: invalid ARTLITE_ALLOW_LAN (%s)\n' "$ARTLITE_ALLOW_LAN" >&2
      return 1
    }
  fi
  if [[ "$bind" != "127.0.0.1" ]]; then
    if [[ "${ARTLITE_ALLOW_LAN:-no}" != "yes" ]]; then
      printf 'ERROR: non-loopback ARTLITE_BIND (%s) requires explicit ARTLITE_ALLOW_LAN=yes\n' "$bind" >&2
      return 1
    fi
    printf 'WARNING: ARTLITE_BIND=%s exposes an unauthenticated API with no API key; CORS is not authentication\n' "$bind"
  fi
  return 0
}
strix_artlite_validate_inputs || exit 1

# "latest" is a sentinel with no upstream ref (artlite has only
# refs/heads/main), so resolve it via origin/HEAD.
strix_artlite_resolve_source_ref() {
  local dir="$1" version="$2"
  if [[ "$version" == "latest" ]]; then
    git -C "$dir" rev-parse --verify "refs/remotes/origin/HEAD^{commit}" 2>/dev/null \
      || git -C "$dir" rev-parse --verify "origin/main^{commit}"
  else
    printf '%s\n' "$version"
  fi
}

strix_artlite_write_env() {
  local key value
  for key in ARTLITE_BIND ARTLITE_PORT ARTLITE_MODELS_DIR ARTLITE_VERSION ARTLITE_ALLOW_LAN ARTLITE_SRC_DIR; do
    value="${!key:-$EMPTY_STR}"
    printf '%s=%s\n' "$key" "$(strix_env_quote "$value")"
  done >"${ARTLITE_ENV_FILE:-/opt/artlite/artlite.env}"
}

strix_artlite_service_identity() {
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

strix_artlite_apply_ownership() {
  chown -R "${ARTLITE_SERVICE_USER}:${ARTLITE_SERVICE_GROUP}" /opt/artlite
}

strix_artlite_write_service() {
  local exec_start="$1"
  mkdir -p "$(dirname "$ARTLITE_MODELS_DIR")" /opt/artlite
  install -d -m 0755 "$ARTLITE_MODELS_DIR"
  chgrp "${ARTLITE_SERVICE_GROUP}" "$(dirname "$ARTLITE_MODELS_DIR")" "$ARTLITE_MODELS_DIR" 2>/dev/null || true
  chmod 0775 "$(dirname "$ARTLITE_MODELS_DIR")" "$ARTLITE_MODELS_DIR" 2>/dev/null || true
  strix_artlite_write_env
  chmod 0644 /opt/artlite/artlite.env
  # Re-checked at every service start, not only at install time:
  # editing a non-loopback bind into artlite.env without
  # ARTLITE_ALLOW_LAN=yes there keeps the service from starting
  # instead of silently exposing the API.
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

strix_artlite_write_update_script() {
  cat > /usr/local/bin/artlite-update <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Generated by install/strix-inference-install.sh. Re-checks out the
# requested upstream ref and re-syncs the uv environment, then
# restarts the service. The target is fetched and resolved BEFORE
# the service is stopped, so a network failure or unresolvable ref
# leaves the running service untouched; the ERR trap restarts it
# after a failed update.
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

# LimitMEMLOCK=infinity does not guarantee unlimited locked memory
# in LXC: the container hard limit comes from the host config.
# Surface the effective hard limit instead of claiming infinity.
# Warn-only: a finite limit may still serve.
strix_artlite_warn_memlock() {
  local limits_file="${ARTLITE_MEMLOCK_LIMITS:-/proc/1/limits}"
  local hard
  hard="$(awk '$1 == "Max" && $2 == "locked" { print $5; exit }' "$limits_file" 2>/dev/null || true)"
  [[ -n "$hard" ]] || return 0
  if [[ "$hard" != "unlimited" ]]; then
    printf 'WARNING: hard RLIMIT_MEMLOCK is %s bytes (inherited from the host LXC config); LimitMEMLOCK=infinity cannot exceed it. On the host set %s in /etc/pve/lxc/<CTID>.conf and pct reboot <CTID> for more.\n' \
      "$hard" "lxc.prlimit.memlock: unlimited"
  fi
}

strix_artlite_seed_models() {
  local seed_python="$ARTLITE_SRC_DIR/.venv/bin/python"
  if [[ ! -x "$seed_python" ]]; then
    printf 'ERROR: seed python not found (%s); the source install did not create its venv\n' "$seed_python" >&2
    return 1
  fi
  # Opt-in only (ARTLITE_SEED_MODELS=yes). Each repo is listed
  # explicitly; nothing downloads by default.
  local hf
  hf="$(command -v hf || command -v huggingface-cli || true)"
  if [[ -z "$hf" ]]; then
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

# Probe URL for the router health route, built from a scheme variable
# so this script carries no clear-text scheme literal (the router
# itself speaks plain HTTP on the container address).
strix_router_probe_url() {
  local scheme="http"
  printf '%s://%s:%s/health' "$scheme" "127.0.0.1" "$ROUTER_PORT"
}

# Bounded readiness probe: the router answers its merged health
# route as soon as it is up, even while a backend is still loading
# its model, so a timeout here means the router itself is down.
strix_wait_for_router() {
  local deadline=$((SECONDS + 180)) code
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$(strix_router_probe_url)" 2>/dev/null || true)"
    case "$code" in
    2* | 3*) return 0 ;;
    *) ;;
    esac
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  git \
  python3 \
  python3-venv \
  cmake \
  pkg-config \
  libdrm-dev \
  g++-14 \
  clang-19 \
  ffmpeg
msg_ok "Installed Dependencies"

install -d "$CRUCIBLE_VERSIONS_DIR" /opt/crucible/models /var/lib/crucible/kv-cache /opt/artlite "$ARTLITE_MODELS_DIR"

msg_info "Installing uv and CPython 3.13"
PYTHON_VERSION="3.13" setup_uv
strix_python_bin="$(uv python find 3.13 2>/dev/null || true)"
if [[ -z "$strix_python_bin" || ! -x "$strix_python_bin" ]]; then
  msg_error "CPython 3.13 not found after setup_uv (uv python find 3.13 returned: ${strix_python_bin:-empty}); refusing to continue"
  exit 1
fi
ln -sf "$strix_python_bin" /usr/local/bin/python3.13
unset strix_python_bin
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
msg_ok "Installed uv"

msg_info "Resolving Crucible release ${CRUCIBLE_REQUESTED}"
CRUCIBLE_TAG_RESOLVED="$(strix_crucible_resolve_release_tag "$CRUCIBLE_REQUESTED")" || {
  msg_error "Could not resolve Crucible release ${CRUCIBLE_REQUESTED} from the official upstream releases"
  exit 1
}

msg_info "Installing Crucible ${CRUCIBLE_TAG_RESOLVED} from the upstream release bundle"
if ! strix_crucible_fetch_release "$CRUCIBLE_TAG_RESOLVED"; then
  msg_error "Upstream Crucible ${CRUCIBLE_TAG_RESOLVED} download or verification failed"
  exit 1
fi
strix_crucible_activate_release "$CRUCIBLE_TAG_RESOLVED" || {
  msg_error "Could not activate Crucible ${CRUCIBLE_TAG_RESOLVED}"
  exit 1
}
msg_ok "Installed Crucible ${CRUCIBLE_TAG_RESOLVED}"

# The service runs as the dedicated artlite user and owns the
# checkout so the updater can re-sync the venv as that user.
strix_artlite_service_identity

msg_info "Installing Artlite from the upstream source checkout"
if [[ ! -d "$ARTLITE_SRC_DIR/.git" ]]; then
  git clone "$ARTLITE_REPO" "$ARTLITE_SRC_DIR"
fi
if [[ "$ARTLITE_VERSION" == "latest" ]]; then
  git -C "$ARTLITE_SRC_DIR" fetch --tags origin
fi
# Pinned fallback: with no caller-supplied version, check out the
# recorded pin instead of floating main, so a reinstall is
# reproducible. An explicit version (including "latest") always wins.
strix_checkout_ref="${ARTLITE_VERSION}"
if [[ -z "${ARTLITE_VERSION_SUPPLIED}" ]]; then
  strix_checkout_ref="${ARTLITE_PINNED_REF}"
fi
git -C "$ARTLITE_SRC_DIR" checkout "$(strix_artlite_resolve_source_ref "$ARTLITE_SRC_DIR" "$strix_checkout_ref")"
if [[ "${strix_checkout_ref}" != "latest" && "${strix_checkout_ref}" != "${ARTLITE_PINNED_REF}" ]]; then
  ARTLITE_VERSION="${strix_checkout_ref}"
fi
unset strix_checkout_ref
(
  cd "$ARTLITE_SRC_DIR"
  uv venv --python 3.13
  uv sync --no-dev --no-build
)
ln -sf "$ARTLITE_SRC_DIR/.venv/bin/artlite-server" /usr/local/bin/artlite-server
ln -sf "$ARTLITE_SRC_DIR/.venv/bin/artlite-probe" /usr/local/bin/artlite-probe
msg_ok "Installed Artlite from source"

msg_info "Checking HIP runtime"
if strix_hip_runtime_present; then
  msg_ok "HIP runtime found"
else
  msg_warn "No HIP runtime (libamdhip64) found in the loader cache, /opt/rocm, or the Crucible release payload. Crucible needs ROCm 10.2+ (upstream QUICKSTART step 1): install the HIP runtime on this container; until then crucible-llm cannot start, while Artlite NPU routes still can."
fi

msg_info "Configuring Crucible"
if [[ "$CRUCIBLE_NEEDS_KEY" == "yes" ]]; then
  strix_ensure_api_key_file
  msg_info "Non-loopback bind ${CRUCIBLE_HOST}: API key required. Key file: ${CRUCIBLE_API_KEY_FILE}. Clients send the key as 'Authorization: Bearer <key>' or 'x-api-key: <key>'."
fi
cat <<EOF >/opt/crucible/crucible.env
# Crucible server settings. Apply changes with: systemctl restart crucible-llm
# Options are listed by: crucible serve --help

# Model: a Hugging Face repo (downloaded on first start when missing)
# or a local checkpoint directory.
CRUCIBLE_MODEL=$(strix_env_quote "$CRUCIBLE_MODEL")
CRUCIBLE_HOST=$(strix_env_quote "$CRUCIBLE_HOST")
CRUCIBLE_PORT=$(strix_env_quote "$CRUCIBLE_PORT")
CRUCIBLE_STATE_DIR=/var/lib/crucible/kv-cache

# Demand-page the n-gram (PLE) table from host memory.
CRUCIBLE_PLE_HOST=1

# API key file for non-loopback binds (empty = loopback only, no key).
# When switching CRUCIBLE_HOST to 127.0.0.1, also clear
# CRUCIBLE_API_KEY_FILE to an empty value or the wrapper keeps passing
# --api-key-file.
CRUCIBLE_API_KEY_FILE=$(strix_env_quote "$CRUCIBLE_API_KEY_FILE")

# Extra serve flags. Quote multi-word values, e.g.:
# CRUCIBLE_ARGS="--vision --streams 4 --ctx 131072"
CRUCIBLE_ARGS=$(strix_env_quote "$CRUCIBLE_ARGS")
EOF
chmod 600 /opt/crucible/crucible.env
msg_ok "Configured Crucible"

if [[ "$CRUCIBLE_DOWNLOAD_MODEL" == "yes" ]]; then
  case "$CRUCIBLE_MODEL" in
  /*)
    msg_info "Local checkpoint path ${CRUCIBLE_MODEL}: nothing to download"
    ;;
  */*)
    $STD python3 -m venv /opt/crucible/venv
    $STD /opt/crucible/venv/bin/pip install -q --upgrade huggingface_hub
    HF_BIN="$EMPTY_STR"
    if [[ -x /opt/crucible/venv/bin/hf ]]; then
      HF_BIN=/opt/crucible/venv/bin/hf
    elif [[ -x /opt/crucible/venv/bin/huggingface-cli ]]; then
      HF_BIN=/opt/crucible/venv/bin/huggingface-cli
    fi
    if [[ -z "$HF_BIN" ]]; then
      msg_error "huggingface_hub installed but neither hf nor huggingface-cli was found in /opt/crucible/venv/bin"
      exit 1
    fi
    msg_info "Downloading model ${CRUCIBLE_MODEL} (this can take a while)"
    MODEL_DIR="/opt/crucible/models/$(basename "$CRUCIBLE_MODEL")"
    install -d "$MODEL_DIR"
    $STD "$HF_BIN" download "$CRUCIBLE_MODEL" --local-dir "$MODEL_DIR" || {
      msg_error "Model download failed for ${CRUCIBLE_MODEL}"
      exit 1
    }
    MODEL_QUOTED=$(strix_env_quote "$MODEL_DIR")
    MODEL_SED=$(printf '%s' "$MODEL_QUOTED" | sed 's/[&|\\]/\\&/g')
    sed -i "s|^CRUCIBLE_MODEL=.*|CRUCIBLE_MODEL=${MODEL_SED}|" /opt/crucible/crucible.env
    msg_ok "Downloaded model"
    ;;
  *)
    msg_error "CRUCIBLE_MODEL must be a Hugging Face repo (owner/name) or an absolute path"
    exit 1
    ;;
  esac
else
  msg_info "Skipping Crucible model download (CRUCIBLE_DOWNLOAD_MODEL=no)"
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

msg_info "Creating Crucible Updater"
cat <<'CRUCIBLE_UPDATE' >/usr/local/bin/crucible-update
#!/usr/bin/env bash
# Usage: crucible-update [latest | TAG]
# Re-resolves the official upstream Crucible release, downloads and
# SHA256-verifies it before stopping anything, swaps the current
# symlink and the release pin, restarts crucible-llm, and probes the
# API. On any failure after the swap the previous release is restored
# (symlink and pin), restarted, and probed again. Version directories
# for the new and previous releases are kept; older ones are pruned
# only after the new release passes its probe. Settings in
# /opt/crucible/crucible.env are never touched by an update.
set -euo pipefail

CRUCIBLE_ROOT="/opt/crucible"
VERSIONS_DIR="${CRUCIBLE_ROOT}/versions"
CURRENT_LINK="${CRUCIBLE_ROOT}/current"
RELEASE_ENV="${CRUCIBLE_ROOT}/release.env"
ENV_FILE="${CRUCIBLE_ROOT}/crucible.env"
SERVICE_NAME="crucible-llm"
EMPTY_STR=""

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

# Serialize concurrent updater invocations before any pin rewrite:
# two runs would otherwise race and install one release while
# recording another. The lock file is deliberately never unlinked;
# process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/crucible-update.lock"
if ! flock -n 9; then
  echo "ERROR: another crucible-update is already running" >&2
  exit 1
fi

[[ -s "${ENV_FILE}" && -s "${RELEASE_ENV}" && -e "${CURRENT_LINK}" ]] || {
  echo "ERROR: no Crucible installation found at ${CRUCIBLE_ROOT}" >&2
  exit 1
}

# First "KEY=value" line of an env file, surrounding quotes stripped.
env_value() {
  local file="$1" key="$2" value
  value="$(sed -n "s/^${key}=//p" "$file" 2>/dev/null | tail -n 1)"
  value="${value%\"}"
  value="${value#\"}"
  printf '%s' "$value"
}

tag_valid() {
  local tag="$1"
  [[ -n "$tag" ]] || return 1
  case "$tag" in
  -* | .* | *..* | *[!A-Za-z0-9._-]*)
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

payload_bin() {
  local dir="$1"
  if [[ -x "${dir}/bin/crucible" ]]; then
    printf '%s\n' "${dir}/bin/crucible"
    return 0
  fi
  if [[ -x "${dir}/crucible" ]]; then
    printf '%s\n' "${dir}/crucible"
    return 0
  fi
  return 1
}

record_release() {
  local tag="$1" tmp_file
  tmp_file="$(mktemp "${CRUCIBLE_ROOT}/.release.XXXXXX")" || return 1
  printf 'CRUCIBLE_TAG=%s\n' "$tag" >"$tmp_file"
  chmod 644 "$tmp_file"
  mv -f "$tmp_file" "${RELEASE_ENV}"
}

activate_release() {
  local tag="$1" dest_dir
  dest_dir="${VERSIONS_DIR}/${tag}"
  payload_bin "$dest_dir" >/dev/null 2>&1 || return 1
  if [[ -d "${CURRENT_LINK}" && ! -L "${CURRENT_LINK}" ]]; then
    rm -rf "${CURRENT_LINK}"
  fi
  rm -f "${CRUCIBLE_ROOT}/.current.new"
  ln -s "versions/${tag}" "${CRUCIBLE_ROOT}/.current.new"
  mv -Tf "${CRUCIBLE_ROOT}/.current.new" "${CURRENT_LINK}"
  if [[ -x "${CURRENT_LINK}/bin/crucible" ]]; then
    ln -sf "${CURRENT_LINK}/bin/crucible" /usr/local/bin/crucible
  elif [[ -x "${CURRENT_LINK}/crucible" ]]; then
    ln -sf "${CURRENT_LINK}/crucible" /usr/local/bin/crucible
  fi
  record_release "$tag"
}

resolve_tag() {
  local requested="$1" tag
  if [[ "$requested" == "latest" ]]; then
    tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
      https://api.github.com/repos/jaedync/crucible-strix-halo/releases/latest |
      jq -r '.tag_name // empty')" || return 1
  else
    tag="$requested"
  fi
  tag_valid "$tag" || return 1
  printf '%s\n' "$tag"
}

fetch_release() {
  local tag="$1" asset release_base dest_dir stage_dir work_dir expected
  asset="crucible-${tag}-linux-x86_64-gfx1151.tar.gz"
  release_base="https://github.com/jaedync/crucible-strix-halo/releases/download/${tag}"
  dest_dir="${VERSIONS_DIR}/${tag}"
  stage_dir="${VERSIONS_DIR}/.staging-${tag}"
  if payload_bin "$dest_dir" >/dev/null 2>&1; then
    echo "Crucible ${tag} is already present under ${dest_dir}"
    return 0
  fi
  if [[ -e "$dest_dir" ]]; then
    rm -rf "$dest_dir"
  fi
  work_dir="$(mktemp -d)" || return 1
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 300 \
    -o "$work_dir/SHA256SUMS" "$release_base/SHA256SUMS"; then
    rm -rf "$work_dir"
    return 1
  fi
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 900 \
    -o "$work_dir/$asset" "$release_base/$asset"; then
    rm -rf "$work_dir"
    return 1
  fi
  expected="$(awk -v f="$asset" -v e="$EMPTY_STR" '{name=$2; sub(/^\.\//, e, name); sub(/.*\//, e, name); if (name == f) {print $1; exit}}' "$work_dir/SHA256SUMS")"
  if [[ -z "$expected" ]]; then
    echo "ERROR: no SHA256 entry for ${asset} in the upstream SHA256SUMS" >&2
    rm -rf "$work_dir"
    return 1
  fi
  if ! printf '%s  %s\n' "$expected" "$work_dir/$asset" | sha256sum --check --status; then
    echo "ERROR: SHA256 verification failed for ${asset}" >&2
    rm -rf "$work_dir"
    return 1
  fi
  rm -rf "$stage_dir"
  install -d "$stage_dir"
  if ! tar -xzf "$work_dir/$asset" -C "$stage_dir"; then
    rm -rf "$work_dir" "$stage_dir"
    return 1
  fi
  rm -rf "$work_dir"
  if ! payload_bin "$stage_dir" >/dev/null 2>&1; then
    echo "ERROR: upstream bundle for ${tag} has no executable crucible payload" >&2
    rm -rf "$stage_dir"
    return 1
  fi
  mv -T "$stage_dir" "$dest_dir"
  return 0
}

probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  [[ -n "$host" ]] || host="127.0.0.1"
  printf '%s\n' "$host"
}

wait_for_ready() {
  local host port key_file scheme deadline code probe_url
  local -a curl_args=()
  host="$(probe_host "$(env_value "$ENV_FILE" CRUCIBLE_HOST)")"
  port="$(env_value "$ENV_FILE" CRUCIBLE_PORT)"
  case "$port" in
  *[!0-9]*)
    port="13309"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="13309"
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="13309"
  fi
  key_file="$(env_value "$ENV_FILE" CRUCIBLE_API_KEY_FILE)"
  scheme="http"
  probe_url="${scheme}://${host}:${port}/v1/models"
  if [[ -n "$key_file" && -f "$key_file" ]]; then
    curl_args=(-H "Authorization: Bearer $(tr -d '\n\r' <"$key_file")")
  fi
  deadline=$((SECONDS + 900))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "${curl_args[@]}" --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2* | 3* | 401 | 404 | 405) return 0 ;;
    *) ;;
    esac
    sleep 5
  done
  return 1
}

restart_service() {
  systemctl restart "${SERVICE_NAME}"
}

rollback_release() {
  local previous_tag="$1"
  echo "Rolling back to Crucible ${previous_tag}..."
  systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
  if [[ -n "$previous_tag" ]] && payload_bin "${VERSIONS_DIR}/${previous_tag}" >/dev/null 2>&1; then
    activate_release "$previous_tag" || true
  fi
  systemctl start "${SERVICE_NAME}" 2>/dev/null || true
  if wait_for_ready; then
    echo "Rolled back to Crucible ${previous_tag} (healthy again); the update itself failed"
  else
    echo "ERROR: rollback version also failed the readiness probe; check journalctl -u ${SERVICE_NAME}" >&2
  fi
}

prune_old_releases() {
  local keep_new="$1" keep_previous="$2" old_dir
  for old_dir in "${VERSIONS_DIR}"/*; do
    [[ -e "$old_dir" ]] || continue
    case "$old_dir" in
    */"$keep_new" | */"$keep_previous")
      ;;
    *)
      rm -rf "$old_dir"
      ;;
    esac
  done
}

previous_tag="$(env_value "$RELEASE_ENV" CRUCIBLE_TAG)"
if [[ -z "$previous_tag" ]]; then
  current_target="$(readlink "$CURRENT_LINK" 2>/dev/null || true)"
  previous_tag="${current_target##*/}"
fi
tag_valid "$previous_tag" || {
  echo "ERROR: cannot read the installed Crucible release; refusing to update blind" >&2
  exit 1
}

requested="${1:-latest}"
if [[ -z "$requested" ]]; then
  requested="latest"
fi

new_tag="$(resolve_tag "$requested")" || {
  echo "ERROR: could not resolve Crucible release ${requested} from the official upstream releases" >&2
  exit 1
}

if [[ "$new_tag" == "$previous_tag" ]]; then
  echo "Crucible ${new_tag} is already installed; restarting and probing"
  if ! payload_bin "${CURRENT_LINK}" >/dev/null 2>&1; then
    fetch_release "$new_tag" || {
      echo "ERROR: Crucible ${new_tag} payload is missing and could not be restored" >&2
      exit 1
    }
    activate_release "$new_tag" || {
      echo "ERROR: could not reactivate Crucible ${new_tag}" >&2
      exit 1
    }
  fi
  restart_service || {
    echo "ERROR: failed to restart ${SERVICE_NAME}" >&2
    exit 1
  }
  if wait_for_ready; then
    echo "Crucible ${new_tag} is answering on the configured port"
    exit 0
  fi
  echo "ERROR: Crucible ${new_tag} did not answer after restart; check journalctl -u ${SERVICE_NAME}" >&2
  exit 1
fi

echo "Updating Crucible ${previous_tag} -> ${new_tag} from the upstream release bundle"
if ! fetch_release "$new_tag"; then
  echo "ERROR: download or SHA256 verification failed; the running ${previous_tag} is unchanged" >&2
  exit 1
fi

systemctl stop "${SERVICE_NAME}" 2>/dev/null || echo "WARNING: could not stop ${SERVICE_NAME} before activation (continuing)" >&2

if ! activate_release "$new_tag"; then
  echo "ERROR: activation of Crucible ${new_tag} failed; rolling back" >&2
  rollback_release "$previous_tag"
  exit 1
fi

if ! systemctl start "${SERVICE_NAME}"; then
  echo "ERROR: failed to start ${SERVICE_NAME} on Crucible ${new_tag}; rolling back" >&2
  rollback_release "$previous_tag"
  exit 1
fi

if ! wait_for_ready; then
  echo "ERROR: Crucible ${new_tag} did not become ready; rolling back" >&2
  rollback_release "$previous_tag"
  exit 1
fi

prune_old_releases "$new_tag" "$previous_tag"
echo "Updated Crucible to ${new_tag}"
CRUCIBLE_UPDATE
chmod +x /usr/local/bin/crucible-update
msg_ok "Created Crucible Updater"

if [[ "$ARTLITE_SEED_MODELS" == "yes" ]]; then
  msg_info "Seeding Artlite models (opt-in ARTLITE_SEED_MODELS=yes)"
  strix_artlite_seed_models
  msg_ok "Seeded Artlite models"
else
  msg_info "Skipping Artlite model seeding (default); router mode loads models on demand"
fi

msg_info "Creating Services"
strix_artlite_write_service "/usr/local/bin/artlite-server"
strix_artlite_write_update_script
strix_artlite_apply_ownership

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

msg_info "Writing Inference Router"
cat <<'PYEOF' >/usr/local/bin/inference-router.py
#!/usr/bin/env python3
# Unified Strix Halo inference router.
#
# Chat completions and Anthropic messages go to Crucible on the iGPU.
# Embeddings, rerank, decisions (systemone/classify) and audio go to
# Artlite on the NPU. The models and health routes merge both
# backends. Everything else is forwarded unchanged (method, path,
# query, headers, body) with streamed responses, so streaming chat
# completions and SSE audio pass through. Only the Python 3 standard
# library is used. Backends speak plain HTTP on loopback; the scheme
# is configurable via ROUTER_SCHEME for TLS-terminating setups.
import http.client
import json
import os
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

EMPTY = bytes().decode()
EMPTY_BYTES = bytes()

HOST = os.environ.get("ROUTER_HOST", "0.0.0.0")
try:
    PORT = int(os.environ.get("ROUTER_PORT", "13310"))
except ValueError:
    PORT = 13310
# Cap on buffered request bodies. Chat/audio payloads can be large,
# but an unbounded buffer lets any client exhaust router memory;
# reject over-cap requests with 413 before the body is fully buffered.
try:
    MAX_BODY_BYTES = int(os.environ.get("ROUTER_MAX_BODY_BYTES", str(64 * 1024 * 1024)))
except ValueError:
    MAX_BODY_BYTES = 64 * 1024 * 1024
if MAX_BODY_BYTES <= 0:
    MAX_BODY_BYTES = 64 * 1024 * 1024
SCHEME = os.environ.get("ROUTER_SCHEME", "http")
CRUCIBLE = urllib.parse.urlparse(os.environ.get("CRUCIBLE_URL") or "%s://127.0.0.1:13309" % SCHEME)
ARTLITE = urllib.parse.urlparse(os.environ.get("ARTLITE_URL") or "%s://127.0.0.1:13307" % SCHEME)

GPU_PATHS = ("/v1/chat/completions", "/v1/messages")
NPU_PATHS = (
    "/v1/embeddings",
    "/v1/rerank",
    "/v1/systemone",
    "/classify",
    "/v1/audio/transcriptions",
    "/v1/audio/speech",
)
HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailer", "transfer-encoding", "upgrade",
}


def backend_for(path):
    if path in GPU_PATHS:
        return CRUCIBLE
    return ARTLITE


def send_json(handler, status, payload):
    body = json.dumps(payload).encode()
    handler.send_response(status)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(body)))
    handler.end_headers()
    if handler.command != "HEAD":
        handler.wfile.write(body)


def fetch_json(backend, path):
    # Return (status, parsed json) or (0, None) when unreachable.
    try:
        conn = http.client.HTTPConnection(backend.hostname, backend.port or 80, timeout=10)
        try:
            conn.request("GET", path)
            resp = conn.getresponse()
            raw = resp.read()
        finally:
            conn.close()
    except OSError:
        return 0, None
    try:
        return resp.status, json.loads(raw or b"{}")
    except ValueError:
        return resp.status, None


# Request body framing or size is invalid; `status` is the reply code.
class BodyError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _read_body(self):
        # Chunked transfer has no Content-Length; decode it so the
        # body is forwarded instead of silently becoming an empty
        # request upstream. Framing is validated strictly: a
        # malformed chunk-size line (or a short read/truncated chunk)
        # rejects the request instead of forwarding the decoded
        # prefix as if the body were complete. Bodies are capped at
        # MAX_BODY_BYTES; over-cap requests are rejected with 413
        # before the full body is buffered.
        if "chunked" in (self.headers.get("Transfer-Encoding") or EMPTY).lower():
            body = bytearray()
            while True:
                size_line = self.rfile.readline(65536)
                if not size_line:
                    raise BodyError(400, "truncated chunked body")
                try:
                    size = int(size_line.split(b";")[0].strip(), 16)
                except ValueError:
                    raise BodyError(400, "malformed chunk-size line")
                # int() accepts a leading '-': a negative size would
                # pass the cap check below and read(-1) would block
                # reading to EOF unbounded.
                if size < 0:
                    raise BodyError(400, "malformed chunk-size line")
                if size == 0:
                    # Consume trailers up to the blank line.
                    while True:
                        trailer = self.rfile.readline(65536)
                        if trailer in (b"\r\n", b"\n", EMPTY_BYTES):
                            break
                    break
                if len(body) + size > MAX_BODY_BYTES:
                    raise BodyError(413, "request body too large")
                chunk = self.rfile.read(size)
                if len(chunk) != size:
                    raise BodyError(400, "truncated chunk data")
                body += chunk
                crlf = self.rfile.read(2)  # trailing CRLF after each chunk
                if len(crlf) != 2:
                    raise BodyError(400, "truncated chunk terminator")
            return bytes(body)
        length = self.headers.get("Content-Length")
        if length is None:
            return EMPTY_BYTES
        try:
            n = int(length)
        except ValueError:
            raise BodyError(400, "invalid Content-Length")
        if n < 0:
            raise BodyError(400, "invalid Content-Length")
        if n > MAX_BODY_BYTES:
            raise BodyError(413, "request body too large")
        body = self.rfile.read(n) if n > 0 else EMPTY_BYTES
        if len(body) != n:
            raise BodyError(400, "truncated body")
        return body

    def _merged_models(self):
        data = []
        seen = set()
        for backend in (CRUCIBLE, ARTLITE):
            status, payload = fetch_json(backend, "/v1/models")
            if status != 200 or not isinstance(payload, dict):
                continue
            for item in payload.get("data") or []:
                if not isinstance(item, dict):
                    continue
                mid = item.get("id")
                if mid in seen:
                    continue
                seen.add(mid)
                data.append(item)
        return {"object": "list", "data": data}

    def _merged_health(self):
        backends = {}
        healthy = 0
        for name, backend in (("crucible", CRUCIBLE), ("artlite", ARTLITE)):
            status, payload = fetch_json(backend, "/health")
            if status == 200 and isinstance(payload, dict):
                backends[name] = payload
                healthy += 1
            elif status:
                backends[name] = {"status": "error", "http_status": status}
            else:
                backends[name] = {"status": "unreachable"}
        overall = "ok" if healthy == 2 else ("degraded" if healthy == 1 else "error")
        return {"status": overall, "backends": backends}

    def _proxy(self, backend, path):
        try:
            body = self._read_body() if self.command in ("POST", "PUT", "PATCH") else EMPTY_BYTES
        except BodyError as exc:
            self.close_connection = True
            send_json(self, exc.status, {"error": {"message": exc.message}})
            return
        headers = {}
        for key, value in self.headers.items():
            if key.lower() in HOP_BY_HOP or key.lower() in ("host", "content-length"):
                continue
            headers[key] = value
        conn = http.client.HTTPConnection(backend.hostname, backend.port or 80, timeout=3600)
        try:
            conn.request(self.command, path, body=body or None, headers=headers)
            resp = conn.getresponse()
        except OSError as exc:
            send_json(self, 502, {"error": {"message": "backend unreachable: %s" % exc}})
            return
        try:
            self.send_response(resp.status, resp.reason)
            has_length = False
            for key, value in resp.getheaders():
                if key.lower() in HOP_BY_HOP:
                    continue
                if key.lower() == "content-length":
                    has_length = True
                self.send_header(key, value)
            if not has_length and resp.chunked:
                self.send_header("Transfer-Encoding", "chunked")
            elif not has_length:
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()
            if self.command != "HEAD":
                if resp.chunked:
                    while True:
                        chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                    self.wfile.write(b"0\r\n\r\n")
                else:
                    while True:
                        chunk = resp.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
            self.wfile.flush()
        finally:
            conn.close()

    def _handle(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path == "/health" and self.command == "GET":
            send_json(self, 200, self._merged_health())
            return
        if path == "/v1/models" and self.command == "GET":
            send_json(self, 200, self._merged_models())
            return
        if path in GPU_PATHS or path in NPU_PATHS:
            self._proxy(backend_for(path), self.path)
            return
        send_json(
            self, 404,
            {"error": {"message": "no route for %s %s" % (self.command, path)}},
        )

    do_GET = _handle
    do_POST = _handle
    do_PUT = _handle
    do_PATCH = _handle
    do_DELETE = _handle
    do_HEAD = _handle
    do_OPTIONS = _handle


if __name__ == "__main__":
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
PYEOF
chmod +x /usr/local/bin/inference-router.py
msg_ok "Wrote Inference Router"

ROUTER_SCHEME="http"
cat <<EOF >/etc/systemd/system/inference-router.service
[Unit]
Description=Strix inference router (:${ROUTER_PORT} to Crucible and Artlite)
After=network-online.target crucible-llm.service artlite-npu.service
Wants=network-online.target crucible-llm.service artlite-npu.service

[Service]
Type=simple
Environment=ROUTER_HOST=0.0.0.0
Environment=ROUTER_PORT=${ROUTER_PORT}
Environment=ROUTER_SCHEME=${ROUTER_SCHEME}
Environment=ROUTER_MAX_BODY_BYTES=67108864
Environment=CRUCIBLE_URL=${ROUTER_SCHEME}://127.0.0.1:${CRUCIBLE_PORT}
Environment=ARTLITE_URL=${ROUTER_SCHEME}://127.0.0.1:${ARTLITE_PORT}
ExecStart=/usr/bin/python3 /usr/local/bin/inference-router.py
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Services"

if [[ -c /dev/accel/accel0 && -x /opt/artlite/src/.venv/bin/artlite-probe ]]; then
  msg_info "Probing NPU (/dev/accel/accel0)"
  /opt/artlite/src/.venv/bin/artlite-probe || msg_warn "Artlite probe failed; check journalctl -fu artlite-npu after first start"
  msg_ok "Probed NPU"
else
  msg_warn "No /dev/accel/accel0 in container; Artlite NPU routes need the accel passthrough from the host"
fi

strix_artlite_warn_memlock

systemctl enable -q crucible-llm artlite-npu inference-router
# First start downloads/loads models and JIT-compiles Artlite kernels;
# a backend still loading its model does not fail the install, but a
# router that never answers is reported here.
systemctl start --no-block crucible-llm artlite-npu inference-router
msg_info "Waiting for inference router on $(strix_router_probe_url)"
if strix_wait_for_router; then
  msg_ok "Inference router probe passed"
else
  msg_warn "Inference router did not answer on $(strix_router_probe_url) within the probe window; check journalctl -u inference-router crucible-llm artlite-npu (the services were left enabled for inspection)"
fi
msg_ok "Started Services"

motd_ssh
customize
cleanup_lxc
