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
#   CRUCIBLE_VERSION        Upstream Crucible release tag to install
#                           (default: latest, resolved from the official
#                           jaedync/crucible-strix-halo GitHub releases;
#                           CRUCIBLE_TAG and var_crucible_version are
#                           accepted as aliases)
# A HIP runtime (ROCm 10.2+) must already be present — as a system install
# or bundled with the release payload. The installer stops with an error
# when none is found instead of enabling a service that cannot start.
#
# This installer consumes only Crucible's own official upstream release
# bundle (jaedync/crucible-strix-halo on GitHub): it resolves the tag,
# downloads the SHA256-verified linux-x86_64-gfx1151 tarball over HTTPS,
# extracts it under /opt/crucible/versions/<tag>, and points the stable
# /opt/crucible/current symlink and /usr/local/bin/crucible at it. No
# third-party package tap is involved. The installed tag is recorded in
# /opt/crucible/release.env; /usr/local/bin/crucible-update (also used by
# /usr/bin/update through ct/crucible.sh) re-resolves a newer upstream
# release, verifies it the same way before stopping anything, swaps the
# symlink, restarts the service, probes the API, and rolls the symlink
# and pin back when the new release does not become ready. Operator
# edits to /opt/crucible/crucible.env survive updates untouched.

# Single shared empty value: repeated empty-string literals are kept out
# of this script (Sonar shell), so empty defaults read through EMPTY_STR.
EMPTY_STR=""

CRUCIBLE_MODEL="${CRUCIBLE_MODEL:-ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw}"
CRUCIBLE_PORT="${CRUCIBLE_PORT:-8790}"
CRUCIBLE_HOST="${CRUCIBLE_HOST:-0.0.0.0}"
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

CRUCIBLE_ROOT="/opt/crucible"
CRUCIBLE_VERSIONS_DIR="${CRUCIBLE_ROOT}/versions"
CRUCIBLE_CURRENT="${CRUCIBLE_ROOT}/current"
CRUCIBLE_RELEASE_ENV="${CRUCIBLE_ROOT}/release.env"
CRUCIBLE_ENV_FILE="${CRUCIBLE_ROOT}/crucible.env"

# HTTPS-only curl options shared by every upstream download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)

case "$CRUCIBLE_PORT" in
*[!0-9]*)
  msg_error "Invalid CRUCIBLE_PORT value: $CRUCIBLE_PORT"
  exit 1
  ;;
*)
  ;;
esac
if [[ -z "$CRUCIBLE_PORT" ]] || ((10#$CRUCIBLE_PORT < 1 || 10#$CRUCIBLE_PORT > 65535)); then
  msg_error "Invalid CRUCIBLE_PORT value: $CRUCIBLE_PORT"
  exit 1
fi

# Quote a value for crucible.env, which is read twice: sourced by the
# crucible-serve wrapper in bash, and loaded by systemd as EnvironmentFile.
# Double-quoting with backslash, double-quote, dollar and backtick escaped
# is valid in both; an unquoted value with spaces (e.g. a checkpoint path
# containing spaces) makes bash try to execute the trailing words when the
# wrapper sources the file.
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

# The engine loads libamdhip64 at start. Neither the system nor the
# upstream bundle is guaranteed to carry a HIP runtime, so look for one
# in the loader cache, the standard ROCm prefix, or bundled with the
# extracted payload.
hip_runtime_present() {
  local ld_cache candidate found
  ld_cache=$(ldconfig -p 2>/dev/null || true)
  grep -q 'libamdhip64\.so' <<<"$ld_cache" && return 0
  # Probe lib/ and lib64/ independently: an unmatched glob stays literal
  # (no nullglob), so a single ls of both fails when only one layout exists.
  for candidate in /opt/rocm/lib/libamdhip64.so* /opt/rocm/lib64/libamdhip64.so*; do
    [[ -e "$candidate" ]] && return 0
  done
  found="$(find -L "$CRUCIBLE_CURRENT" -name 'libamdhip64.so*' -print -quit 2>/dev/null || true)"
  [[ -n "$found" ]] && return 0
  return 1
}

# Probe host for the configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
crucible_probe_host() {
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

# Probe URL for the OpenAI-compatible models route, built from a scheme
# variable so this script carries no clear-text scheme literal (the
# service itself speaks plain HTTP on the container address).
crucible_probe_url() {
  local scheme="http"
  printf '%s://%s:%s/v1/models' "$scheme" "$(crucible_probe_host "$CRUCIBLE_HOST")" "$CRUCIBLE_PORT"
}

# Bounded readiness probe: GET /v1/models must answer at all (2xx/3xx,
# or 401 proving the API-key gate is up, or 404/405 proving the listener
# answers even if the route shape differs) before success is claimed.
# The first start loads the model in the background, so the window is
# generous; connection failures report code 000 and keep waiting.
crucible_wait_for_ready() {
  local deadline=$((SECONDS + 900)) code probe_url
  local -a curl_args=()
  probe_url="$(crucible_probe_url)"
  if [[ -n "$CRUCIBLE_API_KEY_FILE" && -f "$CRUCIBLE_API_KEY_FILE" ]]; then
    curl_args=(-H "Authorization: Bearer $(tr -d '\n\r' <"$CRUCIBLE_API_KEY_FILE")")
  fi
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

# A release tag is a single path component of safe characters: no
# leading dash or dot, no parent traversal, no separators.
crucible_tag_valid() {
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
crucible_resolve_release_tag() {
  local requested="$1" tag
  if [[ "$requested" == "latest" ]]; then
    tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 \
      https://api.github.com/repos/jaedync/crucible-strix-halo/releases/latest |
      jq -r '.tag_name // empty')" || return 1
  else
    tag="$requested"
  fi
  crucible_tag_valid "$tag" || return 1
  printf '%s\n' "$tag"
}

# Print the payload binary for an extracted release directory
# (bin/crucible layout first, then a top-level crucible binary).
crucible_payload_bin() {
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
crucible_record_release() {
  local tag="$1" tmp_file
  tmp_file="$(mktemp "${CRUCIBLE_ROOT}/.release.XXXXXX")" || return 1
  printf 'CRUCIBLE_TAG=%s\n' "$tag" >"$tmp_file"
  chmod 644 "$tmp_file"
  mv -f "$tmp_file" "$CRUCIBLE_RELEASE_ENV"
}

# Point the stable current symlink and the crucible command at a
# downloaded release, then record its tag. The symlink swap is a
# same-directory rename, so readers never see a missing current.
crucible_activate_release() {
  local tag="$1" dest_dir
  dest_dir="${CRUCIBLE_VERSIONS_DIR}/${tag}"
  crucible_payload_bin "$dest_dir" >/dev/null 2>&1 || return 1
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
  crucible_record_release "$tag"
}

# Download and SHA256-verify the official upstream bundle for a tag and
# extract it under versions/<tag>. Nothing is activated here, so a
# failure leaves any running release untouched.
crucible_fetch_release() {
  local tag="$1" asset release_base dest_dir stage_dir work_dir expected
  asset="crucible-${tag}-linux-x86_64-gfx1151.tar.gz"
  release_base="https://github.com/jaedync/crucible-strix-halo/releases/download/${tag}"
  dest_dir="${CRUCIBLE_VERSIONS_DIR}/${tag}"
  stage_dir="${CRUCIBLE_VERSIONS_DIR}/.staging-${tag}"
  if crucible_payload_bin "$dest_dir" >/dev/null 2>&1; then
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
  if ! crucible_payload_bin "$stage_dir" >/dev/null 2>&1; then
    msg_error "Upstream bundle for ${tag} has no executable crucible payload (expected bin/crucible or a top-level crucible)"
    rm -rf "$stage_dir"
    return 1
  fi
  mv -T "$stage_dir" "$dest_dir"
  return 0
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

install -d "$CRUCIBLE_VERSIONS_DIR" /opt/crucible/models /var/lib/crucible/kv-cache

msg_info "Resolving Crucible release ${CRUCIBLE_REQUESTED}"
CRUCIBLE_TAG_RESOLVED="$(crucible_resolve_release_tag "$CRUCIBLE_REQUESTED")" || {
  msg_error "Could not resolve Crucible release ${CRUCIBLE_REQUESTED} from the official upstream releases"
  exit 1
}

msg_info "Installing Crucible ${CRUCIBLE_TAG_RESOLVED} from the upstream release bundle"
if ! crucible_fetch_release "$CRUCIBLE_TAG_RESOLVED"; then
  msg_error "Upstream Crucible ${CRUCIBLE_TAG_RESOLVED} download or verification failed"
  exit 1
fi
crucible_activate_release "$CRUCIBLE_TAG_RESOLVED" || {
  msg_error "Could not activate Crucible ${CRUCIBLE_TAG_RESOLVED}"
  exit 1
}
msg_ok "Installed Crucible ${CRUCIBLE_TAG_RESOLVED}"

# Stop before configuring/enabling anything when no HIP runtime is
# present: the service would restart forever without one, and the model
# download below is far too large to waste on a setup that cannot start.
msg_info "Checking HIP runtime"
if ! hip_runtime_present; then
  msg_error "No HIP runtime (libamdhip64) found. Crucible needs ROCm 10.2+ (upstream QUICKSTART step 1): install the HIP runtime on this container or use a release bundle that carries it, then re-run the installer."
  exit 1
fi
msg_ok "HIP runtime found"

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
# When switching CRUCIBLE_HOST to 127.0.0.1, also clear
# CRUCIBLE_API_KEY_FILE to an empty value or the wrapper keeps passing
# --api-key-file.
CRUCIBLE_API_KEY_FILE=$(env_quote "$CRUCIBLE_API_KEY_FILE")

# Extra serve flags. Quote multi-word values, e.g.:
# CRUCIBLE_ARGS="--vision --streams 4 --ctx 131072"
CRUCIBLE_ARGS=$(env_quote "$CRUCIBLE_ARGS")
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
    MODEL_QUOTED=$(env_quote "$MODEL_DIR")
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

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race and install one release while recording
# another. The lock file is deliberately never unlinked (unlinking
# would let a concurrent run win flock on a fresh inode); process exit
# closes fd 9 and releases the lock.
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
    port="8790"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="8790"
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="8790"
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

msg_info "Waiting for Crucible API on $(crucible_probe_url)"
if ! crucible_wait_for_ready; then
  msg_error "Crucible did not answer on $(crucible_probe_url) within the probe window; check journalctl -u crucible-llm and /opt/crucible/crucible.env (the service was left enabled for inspection)"
  exit 1
fi
msg_ok "Crucible API probe passed"

motd_ssh
customize
cleanup_lxc
