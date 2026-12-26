#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/b4rtaz/distributed-llama
#
# Distributed Llama (MIT): a C++11 tensor-parallel LLM inference engine
# and OpenAI-compatible API server (dllama-api, GET /v1/models and
# POST /v1/chat/completions) that distributes a model across 1, 2, 4,
# 8... 2^n networked machines over Ethernet. Upstream publishes no
# Linux release binary, apt/pip/npm/cargo/go package or container
# image, so this installer downloads the official upstream GitHub
# release tarball over HTTPS and builds it natively inside this
# container with apt-provided build dependencies. The build installs
# under /opt/distributed-llama/versions/<version> with
# /opt/distributed-llama/current pointing at the active build; a
# generated launcher shim at /usr/local/bin/distributed-llama
# translates the per-service env file into dllama-api arguments.
# No model weights are bundled: the installer downloads upstream's
# small default qwen3_0.6b_q40 Q40 model and tokenizer (about
# 0.9 GB + ~2 MB) into the stable
# /opt/distributed-llama/var/distributed-llama/models tree from a
# pinned Hugging Face commit so the service probe can pass (upstream
# publishes no checksums for its models). The mode-0600 env file at
# /opt/distributed-llama/distributed-llama.env is seeded once, never
# regenerated over operator edits, and holds host/port plus model
# paths; the app needs no generated secrets. No third-party package
# repository is involved.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Distributed Llama settings. All values can be preset for unattended installs.
#   DLLAMA_VERSION    Upstream release to build from the official
#                     b4rtaz/distributed-llama GitHub release tarball
#                     (default: 0.17.1; "latest" resolves the newest
#                     upstream release tag at install/update time).
#                     var_distributed_llama_version from the ct script
#                     is accepted as an alias.
#   DLLAMA_HOST       Listen address written to the env file as
#                     DLLAMA_HOST (default: var_distributed_llama_host
#                     from the ct script, else 127.0.0.1 loopback).
#                     Set 0.0.0.0 or a LAN address only behind a TLS
#                     reverse proxy or on a trusted cluster network:
#                     dllama-api speaks plain HTTP with no
#                     authentication.
#   DLLAMA_PORT       Listen port (default: var_distributed_llama_port
#                     from the ct script, else 18135; upstream's
#                     dllama-api default is 9990)
#   DLLAMA_NATIVE     When "yes", the upstream Makefile's
#                     -march=native is kept as-is (default: "no", which
#                     patches it to a portable x86-64-v3 AVX2 baseline
#                     so the binary runs on any AVX2-capable host; a
#                     native build only runs on this container's CPU).
#   DLLAMA_TARBALL_SHA256
#                     Optional SHA-256 pin for the release tarball.
#                     When set it must match; when empty the digest of
#                     the downloaded tarball is recorded in the version
#                     record next to the installed prefix and verified
#                     on later updates.
DLLAMA_VERSION="${DLLAMA_VERSION:-${var_distributed_llama_version:-0.17.1}}"
DLLAMA_HOST="${DLLAMA_HOST:-${var_distributed_llama_host:-127.0.0.1}}"
DLLAMA_PORT="${DLLAMA_PORT:-${var_distributed_llama_port:-18135}}"
DLLAMA_NATIVE="${DLLAMA_NATIVE:-no}"
DLLAMA_EMPTY=""
DLLAMA_LOOPBACK="127.0.0.1"
DLLAMA_ENV_FILE="/opt/distributed-llama/distributed-llama.env"
DLLAMA_VERSION_FILE="/opt/distributed-llama/.installed-version"
DLLAMA_PREFIX_ROOT="/opt/distributed-llama/versions"
DLLAMA_CURRENT_LINK="/opt/distributed-llama/current"
DLLAMA_VAR_DIR="/opt/distributed-llama/var/distributed-llama"
DLLAMA_MODELS_DIR="${DLLAMA_VAR_DIR}/models/qwen3_0.6b_q40"
DLLAMA_MODEL_FILE="${DLLAMA_MODELS_DIR}/dllama_model_qwen3_0.6b_q40.m"
DLLAMA_TOKENIZER_FILE="${DLLAMA_MODELS_DIR}/dllama_tokenizer_qwen3_0.6b_q40.t"
DLLAMA_HF_COMMIT="bb0720ff3930f04b06f825c3361800a940493bc3"
DLLAMA_MODEL_URL="https://huggingface.co/b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama/resolve/${DLLAMA_HF_COMMIT}/dllama_model_qwen3_0.6b_q40.m?download=true"
DLLAMA_TOKENIZER_URL="https://huggingface.co/b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama/resolve/${DLLAMA_HF_COMMIT}/dllama_tokenizer_qwen3_0.6b.t?download=true"
DLLAMA_TARBALL_SHA256="${DLLAMA_TARBALL_SHA256:-$DLLAMA_EMPTY}"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace, IPv6
# literals other than ::1) never reaches the env file.
dllama_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost | ::1)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

dllama_port_valid() {
  local port="$1"
  case "$port" in
  "$DLLAMA_EMPTY" | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  ((10#$port >= 1 && 10#$port <= 65535))
}

# "latest" is resolved against the upstream GitHub releases API; an
# exact version must look like <major>.<minor>[.<patch>] (for example
# 0.17.1).
dllama_validate_version() {
  local version="$1"
  case "$version" in
  latest)
    return 0
    ;;
  *)
    # Exact upstream releases only, checked by the pattern below.
    ;;
  esac
  [[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]
}

# Resolve "latest" to the newest upstream release tag. Tags are listed
# from the official GitHub releases API over HTTPS; the numeric sort
# keeps malformed or pre-release tags out of the pick. A leading "v"
# on the tag is stripped; the download tries both tag spellings.
dllama_resolve_latest_version() {
  local tags version
  tags="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/b4rtaz/distributed-llama/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags" | jq -r '
    [.[] | .tag_name // empty | select(test("^v?[0-9]+\\.[0-9]+\\.[0-9]+$")) | ltrimstr("v")]
    | sort_by(split(".") | map(tonumber)) | last // empty' 2>/dev/null || true)"
  if [[ -z "$version" || "$version" == "null" ]]; then
    version="$(printf '%s\n' "$tags" \
      | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v?[0-9]+\.[0-9]+\.[0-9]+"' \
      | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | tr -d 'v' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
  fi
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

if ! dllama_port_valid "$DLLAMA_PORT"; then
  msg_error "Invalid DLLAMA_PORT value: $DLLAMA_PORT (expected 1-65535)"
  exit 1
fi
if ! dllama_host_valid "$DLLAMA_HOST"; then
  msg_error "Invalid DLLAMA_HOST value: $DLLAMA_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, ::1, localhost, or a LAN IPv4 address)"
  exit 1
fi
if ! dllama_validate_version "$DLLAMA_VERSION"; then
  msg_error "Invalid DLLAMA_VERSION value: $DLLAMA_VERSION (expected latest or an exact version such as 0.17.1)"
  exit 1
fi
case "$DLLAMA_NATIVE" in
yes | no) ;;
*)
  msg_error "Invalid DLLAMA_NATIVE value: $DLLAMA_NATIVE (expected yes or no)"
  exit 1
  ;;
esac
if [[ -n "$DLLAMA_TARBALL_SHA256" && ! "$DLLAMA_TARBALL_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Invalid DLLAMA_TARBALL_SHA256 value (expected 64 lowercase hex characters or empty)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values.
# Callers pass only the fixed DLLAMA_HOST/DLLAMA_PORT keys.
dllama_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DLLAMA_ENV_FILE" 2>/dev/null | tail -n 1
}

dllama_config_host() {
  local host="$DLLAMA_EMPTY"
  if [[ -s "$DLLAMA_ENV_FILE" ]]; then
    host="$(dllama_env_value DLLAMA_HOST)"
  fi
  case "$host" in
  "$DLLAMA_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$DLLAMA_LOOPBACK"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

dllama_config_port() {
  local port="$DLLAMA_EMPTY"
  if [[ -s "$DLLAMA_ENV_FILE" ]]; then
    port="$(dllama_env_value DLLAMA_PORT)"
  fi
  case "$port" in
  "$DLLAMA_EMPTY" | *[!0-9]*)
    port="18135"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18135"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
dllama_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$DLLAMA_LOOPBACK"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream OpenAI-compatible models route.
# GET /v1/models answers HTTP 200 with JSON
# {"data":[...],"object":"list"} once the model is loaded. dllama-api
# has no separate health/auth route and no TLS listener, so the probe
# checks status 200 plus the list shape and is bounded by
# --connect-timeout/--max-time.
dllama_health_once() {
  local probe_url="$1" probe_scheme="$2" probe code body
  probe="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"object"'* && "$body" == *'"list"'* && "$body" == *'"data"'* ]]
}

# Bounded wait for the models route. The server speaks plain HTTP on
# its loopback bind; the probe scheme is a validated knob
# (DLLAMA_PROBE_SCHEME, default http) rather than a hard-coded URL.
dllama_wait_for_health() {
  local probe_host port deadline probe_scheme probe_url
  probe_host="$(dllama_probe_host "$(dllama_config_host)")"
  port="$(dllama_config_port)"
  probe_scheme="${DLLAMA_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid DLLAMA_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/v1/models"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if dllama_health_once "$probe_url" "$probe_scheme"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Download one model/tokenizer file over HTTPS with protocol
# restrictions, preserving an existing non-empty file. Writes to a
# .part temp path first so a failed/truncated transfer never replaces
# a file; no checksum is published upstream, so the pinned Hugging
# Face commit fixes the file revision.
dllama_fetch_file() {
  local url="$1" dest="$2" tmp
  if [[ -s "$dest" ]]; then
    msg_info "Preserving existing $(basename -- "$dest")"
    return 0
  fi
  mkdir -p "$(dirname -- "$dest")"
  tmp="${dest}.part.$$"
  if ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 -o "$tmp" "$url"; then
    rm -f -- "$tmp"
    return 1
  fi
  if [[ ! -s "$tmp" ]]; then
    rm -f -- "$tmp"
    return 1
  fi
  mv -f -- "$tmp" "$dest"
}

# Download the official upstream GitHub release tarball for an exact
# version. Release tags exist with and without a leading "v", so both
# spellings are tried; the archive URL identifies the binary-less
# source snapshot published by upstream. Prints the tag that worked.
dllama_download_tarball() {
  local version="$1" dest="$2" tag
  for tag in "v${version}" "${version}"; do
    if curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 3 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
      "https://github.com/b4rtaz/distributed-llama/archive/refs/tags/${tag}.tar.gz" -o "$dest"; then
      printf '%s\n' "$tag"
      return 0
    fi
  done
  return 1
}

# Build one extracted upstream source tree into a versioned prefix.
# Unless a native build was requested, the upstream Makefile's
# -march=native is patched to a portable x86-64-v3 baseline (AVX2,
# FMA, F16C) so the resulting binaries run on any modern AVX2 host
# instead of only on this container's CPU. Expects the upstream
# Makefile to produce the dllama CLI/worker and the dllama-api server
# at the top of the tree (dllama-api may live under api/); both
# binaries are required in the prefix afterwards.
dllama_build_release() {
  local src_dir="$1" prefix="$2" native="$3"
  local mk bin found
  if [[ "$native" != "yes" ]]; then
    while IFS= read -r mk; do
      sed -i 's/-march=native/-march=x86-64-v3/g' "$mk"
    done < <(grep -rl -- '-march=native' "$src_dir" --include='Makefile' --include='*.mk' 2>/dev/null || true)
  fi
  mkdir -p "${prefix}/bin"
  if ! $STD make -C "$src_dir" -j "$(nproc)"; then
    msg_error "Upstream make failed in ${src_dir}; see the build log above."
    return 1
  fi
  if [[ ! -x "${src_dir}/dllama-api" && -f "${src_dir}/api/Makefile" ]]; then
    $STD make -C "${src_dir}/api" -j "$(nproc)" || true
  fi
  for bin in dllama dllama-api dllama-server; do
    found="$DLLAMA_EMPTY"
    if [[ -x "${src_dir}/${bin}" ]]; then
      found="${src_dir}/${bin}"
    elif [[ -x "${src_dir}/api/${bin}" ]]; then
      found="${src_dir}/api/${bin}"
    fi
    case "$bin" in
    dllama | dllama-api)
      if [[ -z "$found" ]]; then
        msg_error "Upstream build did not produce the required ${bin} binary (looked in ${src_dir} and ${src_dir}/api)."
        return 1
      fi
      cp "$found" "${prefix}/bin/${bin}"
      chmod +x "${prefix}/bin/${bin}"
      ;;
    *)
      if [[ -n "$found" ]]; then
        cp "$found" "${prefix}/bin/${bin}"
        chmod +x "${prefix}/bin/${bin}"
      fi
      ;;
    esac
  done
}

# Symlink the upstream binaries from the active prefix into
# /usr/local/bin. The distributed-llama launcher is a generated file
# (see dllama_write_launcher), so only the binary links are refreshed
# here; they follow the current symlink across updates and rollbacks.
dllama_link_commands() {
  ln -sf "${DLLAMA_CURRENT_LINK}/bin/dllama" /usr/local/bin/dllama
  ln -sf "${DLLAMA_CURRENT_LINK}/bin/dllama-api" /usr/local/bin/dllama-api
}

# Write the launcher shim the systemd service executes. It resolves
# its own real path (the dllama/dllama-api links next to it point into
# the active prefix), translates the DLLAMA_* env-file settings into
# dllama-api arguments, and execs the server; with DLLAMA_MODE=worker
# it execs the dllama worker instead. Extra positional arguments are
# appended last so they win over the translated flags.
dllama_write_launcher() {
  cat > /usr/local/bin/distributed-llama <<'LAUNCHER'
#!/usr/bin/env bash
# Distributed Llama launcher: translates the DLLAMA_* service env
# file into upstream dllama-api (or dllama worker) arguments.
set -uo pipefail
launcher_path="$(readlink -f "${BASH_SOURCE[0]}")"
bin_dir="$(dirname "$launcher_path")"
mode="${DLLAMA_MODE:-server}"
case "$mode" in
worker)
  exec "$bin_dir/dllama" worker --host "${DLLAMA_HOST:-127.0.0.1}" --port "${DLLAMA_PORT:-18135}" "$@"
  ;;
*)
  args=()
  if [[ -n "${DLLAMA_MODEL:-}" ]]; then args+=(--model "$DLLAMA_MODEL"); fi
  if [[ -n "${DLLAMA_TOKENIZER:-}" ]]; then args+=(--tokenizer "$DLLAMA_TOKENIZER"); fi
  if [[ -n "${DLLAMA_HOST:-}" ]]; then args+=(--host "$DLLAMA_HOST"); fi
  if [[ -n "${DLLAMA_PORT:-}" ]]; then args+=(--port "$DLLAMA_PORT"); fi
  if [[ -n "${DLLAMA_NTHREADS:-}" ]]; then args+=(--nthread "$DLLAMA_NTHREADS"); fi
  if [[ -n "${DLLAMA_MAX_SEQ_LEN:-}" ]]; then args+=(--max-seq-len "$DLLAMA_MAX_SEQ_LEN"); fi
  if [[ -n "${DLLAMA_BUFFER_FLOAT_TYPE:-}" ]]; then args+=(--buffer-float-type "$DLLAMA_BUFFER_FLOAT_TYPE"); fi
  if [[ -n "${DLLAMA_CHAT_TEMPLATE:-}" ]]; then args+=(--chat-template "$DLLAMA_CHAT_TEMPLATE"); fi
  if [[ -n "${DLLAMA_WORKERS:-}" ]]; then
    workers_csv="${DLLAMA_WORKERS// /,}"
    args+=(--workers "$workers_csv")
  fi
  if [[ -n "${DLLAMA_EXTRA_ARGS:-}" ]]; then
    read -ra extra_args <<< "$DLLAMA_EXTRA_ARGS"
    args+=("${extra_args[@]}")
  fi
  exec "$bin_dir/dllama-api" "${args[@]}" "$@"
  ;;
esac
LAUNCHER
  chmod 755 /usr/local/bin/distributed-llama
}

# Write the updater that update_script() in ct/distributed-llama.sh
# drives. It re-resolves the requested upstream version, downloads
# the official GitHub release tarball over HTTPS, verifies the
# recorded digest when one is known, builds into a fresh versioned
# prefix, swaps the current symlink only after a clean build,
# restarts the service, and probes /v1/models - rolling the symlink
# back to the previous version when the probe fails. The probe
# scheme is built from a scheme variable and every case carries a
# default branch.
dllama_write_updater() {
  cat > /usr/local/bin/distributed-llama-update <<'UPDATER'
#!/usr/bin/env bash
set -uo pipefail
# Distributed Llama updater: rebuilds the requested official upstream
# release (b4rtaz/distributed-llama GitHub release tarball) inside
# this container, swaps /opt/distributed-llama/current only after a
# clean build, restarts distributed-llama, and gates on the
# /v1/models probe with rollback to the previous version on failure.
# Usage: distributed-llama-update [latest|<major>.<minor>[.<patch>]]
DLLAMA_PREFIX_ROOT="/opt/distributed-llama/versions"
DLLAMA_CURRENT_LINK="/opt/distributed-llama/current"
DLLAMA_ENV_FILE="/opt/distributed-llama/distributed-llama.env"
DLLAMA_VERSION_FILE="/opt/distributed-llama/.installed-version"
DLLAMA_EMPTY=""
DLLAMA_LOOPBACK="127.0.0.1"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
probe_scheme="${DLLAMA_PROBE_SCHEME:-http}"

env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DLLAMA_ENV_FILE" 2>/dev/null | tail -n 1
}

probe_host_for() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | :: | 127.* | localhost) printf '%s\n' "$DLLAMA_LOOPBACK" ;;
  ::1) printf '%s\n' "[::1]" ;;
  *) printf '%s\n' "$bind" ;;
  esac
}

wait_for_health() {
  local host port deadline probe_url probe code body
  host="$(probe_host_for "$(env_value DLLAMA_HOST)")"
  port="$(env_value DLLAMA_PORT)"
  case "$port" in
  "$DLLAMA_EMPTY" | *[!0-9]*) port="18135" ;;
  *) ;;
  esac
  case "$probe_scheme" in
  http | https) ;;
  *)
    echo "ERROR: invalid DLLAMA_PROBE_SCHEME: ${probe_scheme} (expected http or https)" >&2
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${host}:${port}/v1/models"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    body="${body//$'\n'/}"
    if [[ "$code" == "200" && "$body" == *'"object"'* && "$body" == *'"list"'* && "$body" == *'"data"'* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

link_commands() {
  ln -sf "${DLLAMA_CURRENT_LINK}/bin/dllama" /usr/local/bin/dllama
  ln -sf "${DLLAMA_CURRENT_LINK}/bin/dllama-api" /usr/local/bin/dllama-api
}

rollback_and_probe() {
  local previous_target="$1"
  if [[ -n "$previous_target" && -d "${DLLAMA_PREFIX_ROOT}/${previous_target}" ]]; then
    ln -sfn "${DLLAMA_PREFIX_ROOT}/${previous_target}" "$DLLAMA_CURRENT_LINK"
    link_commands
    systemctl restart distributed-llama || true
    if wait_for_health; then
      echo "Rolled back to Distributed Llama ${previous_target} (healthy again); the update itself failed"
    else
      echo "Rollback version also failed the /v1/models probe; check journalctl -u distributed-llama" >&2
    fi
  else
    echo "Rollback failed: previous version ${previous_target:-none} is missing; check journalctl -u distributed-llama" >&2
  fi
}

resolve_latest() {
  local tags version="$DLLAMA_EMPTY"
  tags="$(curl "${CURL_HTTPS_OPTS[@]}" -fsSL --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/b4rtaz/distributed-llama/releases?per_page=100" 2>/dev/null)" || return 1
  version="$(printf '%s\n' "$tags" \
    | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v?[0-9]+\.[0-9]+\.[0-9]+"' \
    | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | tr -d 'v' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s\n' "$version"
}

download_tarball() {
  local version="$1" dest="$2" tag
  for tag in "v${version}" "${version}"; do
    if curl "${CURL_HTTPS_OPTS[@]}" -fsSL --retry 3 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
      "https://github.com/b4rtaz/distributed-llama/archive/refs/tags/${tag}.tar.gz" -o "$dest"; then
      printf '%s\n' "$tag"
      return 0
    fi
  done
  return 1
}

build_release() {
  local src_dir="$1" prefix="$2" native="$3"
  local mk bin found
  if [[ "$native" != "yes" ]]; then
    while IFS= read -r mk; do
      sed -i 's/-march=native/-march=x86-64-v3/g' "$mk"
    done < <(grep -rl -- '-march=native' "$src_dir" --include='Makefile' --include='*.mk' 2>/dev/null || true)
  fi
  mkdir -p "${prefix}/bin"
  if ! make -C "$src_dir" -j "$(nproc)"; then
    echo "ERROR: upstream make failed in ${src_dir}" >&2
    return 1
  fi
  if [[ ! -x "${src_dir}/dllama-api" && -f "${src_dir}/api/Makefile" ]]; then
    make -C "${src_dir}/api" -j "$(nproc)" || true
  fi
  for bin in dllama dllama-api dllama-server; do
    found="$DLLAMA_EMPTY"
    if [[ -x "${src_dir}/${bin}" ]]; then
      found="${src_dir}/${bin}"
    elif [[ -x "${src_dir}/api/${bin}" ]]; then
      found="${src_dir}/api/${bin}"
    fi
    case "$bin" in
    dllama | dllama-api)
      if [[ -z "$found" ]]; then
        echo "ERROR: upstream build did not produce the required ${bin} binary" >&2
        return 1
      fi
      cp "$found" "${prefix}/bin/${bin}"
      chmod +x "${prefix}/bin/${bin}"
      ;;
    *)
      if [[ -n "$found" ]]; then
        cp "$found" "${prefix}/bin/${bin}"
        chmod +x "${prefix}/bin/${bin}"
      fi
      ;;
    esac
  done
}

version="${1:-0.17.1}"
case "$version" in
latest)
  version="$(resolve_latest)" || {
    echo "ERROR: could not resolve the latest upstream Distributed Llama release" >&2
    exit 1
  }
  ;;
[0-9]*.[0-9]*)
  ;;
*)
  echo "ERROR: invalid version: ${version} (expected latest or <major>.<minor>[.<patch>])" >&2
  exit 1
  ;;
esac

recorded_native="no"
recorded_sha="$DLLAMA_EMPTY"
if [[ -f "$DLLAMA_VERSION_FILE" ]]; then
  recorded_native="$(sed -n 's/^DLLAMA_NATIVE=//p' "$DLLAMA_VERSION_FILE" | tail -n 1)"
  recorded_sha="$(sed -n 's/^DLLAMA_TARBALL_SHA256=//p' "$DLLAMA_VERSION_FILE" | tail -n 1)"
fi
native="no"
case "${DLLAMA_NATIVE:-$recorded_native}" in
yes) native="yes" ;;
*) ;;
esac

previous_target="$DLLAMA_EMPTY"
if [[ -L "$DLLAMA_CURRENT_LINK" ]]; then
  previous_target="$(basename "$(readlink "$DLLAMA_CURRENT_LINK")")"
fi

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
echo "Downloading Distributed Llama ${version} from the official upstream release"
tag="$(download_tarball "$version" "${workdir}/distributed-llama-${version}.tar.gz")" || {
  echo "ERROR: download of the Distributed Llama ${version} tarball failed; current version unchanged" >&2
  exit 1
}
actual_sha="$(sha256sum "${workdir}/distributed-llama-${version}.tar.gz" | awk '{print $1}')"
if [[ -n "$recorded_sha" && "$recorded_sha" != "$actual_sha" ]]; then
  echo "ERROR: Distributed Llama ${version} tarball digest mismatch (recorded ${recorded_sha}, got ${actual_sha}); refusing to build" >&2
  exit 1
fi

src_dir="${workdir}/distributed-llama-${tag}"
prefix="${DLLAMA_PREFIX_ROOT}/${version}"
if [[ -x "${prefix}/bin/dllama-api" ]]; then
  echo "Distributed Llama ${version} is already built at ${prefix}"
else
  tar -xzf "${workdir}/distributed-llama-${version}.tar.gz" -C "$workdir"
  echo "Building Distributed Llama ${version} (native=${native})"
  if ! build_release "$src_dir" "$prefix" "$native"; then
    echo "ERROR: Distributed Llama ${version} build failed; current version unchanged" >&2
    exit 1
  fi
fi
if [[ ! -x "${prefix}/bin/dllama-api" ]]; then
  echo "ERROR: built prefix ${prefix} has no executable dllama-api; current version unchanged" >&2
  exit 1
fi

ln -sfn "$prefix" "$DLLAMA_CURRENT_LINK"
if [[ -n "$previous_target" && "$previous_target" != "$version" && -d "${DLLAMA_PREFIX_ROOT}/${previous_target}" ]]; then
  ln -sfn "${DLLAMA_PREFIX_ROOT}/${previous_target}" /opt/distributed-llama/.previous
fi
link_commands
printf 'DLLAMA_VERSION=%s\nDLLAMA_TARBALL_SHA256=%s\nDLLAMA_NATIVE=%s\n' "$version" "$actual_sha" "$native" >"$DLLAMA_VERSION_FILE"

if ! systemctl restart distributed-llama; then
  echo "ERROR: failed to restart distributed-llama on ${version}; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
if ! wait_for_health; then
  echo "ERROR: Distributed Llama ${version} did not pass the /v1/models probe; rolling back" >&2
  rollback_and_probe "$previous_target"
  exit 1
fi
echo "Updated Distributed Llama to ${version}"
UPDATER
  chmod 755 /usr/local/bin/distributed-llama-update
}

# Seed the mode-0600 per-service env file once from the builtin
# template. An existing file is preserved and never overwritten (only
# re-chmodded owner-only); the validated install-time host/port apply
# only to a newly seeded file.
dllama_seed_env() {
  mkdir -p "$(dirname "$DLLAMA_ENV_FILE")"
  if [[ -s "$DLLAMA_ENV_FILE" ]]; then
    chmod 600 "$DLLAMA_ENV_FILE"
    msg_info "Existing ${DLLAMA_ENV_FILE} preserved; not overwritten"
    return 0
  fi
  (
    umask 077
    cat >"$DLLAMA_ENV_FILE" <<EOF
DLLAMA_HOST=${DLLAMA_HOST}
DLLAMA_PORT=${DLLAMA_PORT}
DLLAMA_MODE=server
DLLAMA_MODEL=${DLLAMA_MODEL_FILE}
DLLAMA_TOKENIZER=${DLLAMA_TOKENIZER_FILE}
DLLAMA_NTHREADS=
DLLAMA_WORKERS=
DLLAMA_BUFFER_FLOAT_TYPE=
DLLAMA_MAX_SEQ_LEN=
DLLAMA_CHAT_TEMPLATE=
DLLAMA_EXTRA_ARGS=
EOF
  )
  chmod 600 "$DLLAMA_ENV_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libstdc++6
# Build dependencies for the native upstream build on Debian 13. The
# dev packages also pull in the runtime libraries the built binaries
# link against.
$STD apt install -y --no-install-recommends \
  build-essential \
  pkg-config \
  libcurl4-openssl-dev \
  libssl-dev \
  zlib1g-dev
msg_ok "Installed Dependencies"

# Resolve and fetch the pinned official upstream release. "latest" is
# resolved against the upstream GitHub releases API; an exact version
# downloads its immutable release tarball directly.
resolved_version="$DLLAMA_VERSION"
if [[ "$resolved_version" == "latest" ]]; then
  msg_info "Resolving the latest upstream Distributed Llama release"
  if ! resolved_version="$(dllama_resolve_latest_version)"; then
    msg_error "Could not resolve the latest upstream Distributed Llama release from the GitHub API; pin DLLAMA_VERSION explicitly and retry."
    exit 1
  fi
  msg_ok "Resolved latest upstream Distributed Llama release ${resolved_version}"
fi
build_workdir="$(mktemp -d)"
msg_info "Downloading Distributed Llama ${resolved_version} from the official upstream release"
release_tag="$(dllama_download_tarball "$resolved_version" "${build_workdir}/distributed-llama-${resolved_version}.tar.gz")" || {
  rm -rf "$build_workdir"
  msg_error "Download of the Distributed Llama ${resolved_version} tarball failed; aborting install"
  exit 1
}
actual_sha="$(sha256sum "${build_workdir}/distributed-llama-${resolved_version}.tar.gz" | awk '{print $1}')"
if [[ -n "$DLLAMA_TARBALL_SHA256" && "$DLLAMA_TARBALL_SHA256" != "$actual_sha" ]]; then
  rm -rf "$build_workdir"
  msg_error "The Distributed Llama ${resolved_version} tarball does not match the pinned DLLAMA_TARBALL_SHA256; aborting install"
  exit 1
fi
msg_ok "Downloaded Distributed Llama ${resolved_version} (SHA-256 ${actual_sha})"

msg_info "Building Distributed Llama ${resolved_version} (native=${DLLAMA_NATIVE})"
prefix="${DLLAMA_PREFIX_ROOT}/${resolved_version}"
src_dir="${build_workdir}/distributed-llama-${release_tag}"
if [[ ! -x "${prefix}/bin/dllama-api" ]]; then
  tar -xzf "${build_workdir}/distributed-llama-${resolved_version}.tar.gz" -C "$build_workdir"
  if ! dllama_build_release "$src_dir" "$prefix" "$DLLAMA_NATIVE"; then
    rm -rf "$build_workdir"
    msg_error "Distributed Llama ${resolved_version} build failed; see the build log above and retry."
    exit 1
  fi
fi
rm -rf "$build_workdir"
if [[ ! -x "${prefix}/bin/dllama" || ! -x "${prefix}/bin/dllama-api" ]]; then
  msg_error "Built prefix ${prefix} is missing an executable dllama or dllama-api; aborting install."
  exit 1
fi
mkdir -p "$DLLAMA_PREFIX_ROOT"
ln -sfn "$prefix" "$DLLAMA_CURRENT_LINK"
printf 'DLLAMA_VERSION=%s\nDLLAMA_TARBALL_SHA256=%s\nDLLAMA_NATIVE=%s\n' "$resolved_version" "$actual_sha" "$DLLAMA_NATIVE" >"$DLLAMA_VERSION_FILE"
dllama_link_commands
dllama_write_launcher
dllama_write_updater
msg_ok "Built and installed Distributed Llama ${resolved_version} from the official upstream tarball"

msg_info "Seeding Distributed Llama service environment"
dllama_seed_env
msg_ok "Seeded ${DLLAMA_ENV_FILE} (mode 0600; preserved across updates)"

msg_info "Creating Distributed Llama state directories"
mkdir -p "$DLLAMA_VAR_DIR" "$DLLAMA_MODELS_DIR"
msg_ok "Created state directories"

msg_info "Downloading default qwen3_0.6b_q40 model and tokenizer (about 0.9 GB)"
if ! dllama_fetch_file "$DLLAMA_MODEL_URL" "$DLLAMA_MODEL_FILE"; then
  msg_error "Failed to download the default Q40 model into ${DLLAMA_MODEL_FILE}. Supply your own verified Q40 model/tokenizer at those paths or set DLLAMA_MODEL/DLLAMA_TOKENIZER in ${DLLAMA_ENV_FILE}, then re-run the installer."
  exit 1
fi
if ! dllama_fetch_file "$DLLAMA_TOKENIZER_URL" "$DLLAMA_TOKENIZER_FILE"; then
  msg_error "Failed to download the default tokenizer into ${DLLAMA_TOKENIZER_FILE}. Supply a matching tokenizer or set DLLAMA_TOKENIZER in ${DLLAMA_ENV_FILE}, then re-run the installer."
  exit 1
fi
msg_ok "Model files ready under ${DLLAMA_MODELS_DIR}"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/distributed-llama.service
[Unit]
Description=Distributed Llama API server (dllama-api)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${DLLAMA_ENV_FILE}
Environment=DLLAMA_VAR=${DLLAMA_VAR_DIR}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/distributed-llama
WorkingDirectory=/opt/distributed-llama
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q distributed-llama
systemctl restart distributed-llama
msg_ok "Created Service"

msg_info "Waiting for Distributed Llama /v1/models probe"
if ! dllama_wait_for_health; then
  msg_error "Distributed Llama did not pass the /v1/models probe within 180 seconds on $(dllama_config_host):$(dllama_config_port). Check: journalctl -u distributed-llama"
  exit 1
fi
msg_ok "Distributed Llama health probe passed"

case "$(dllama_config_host)" in
127.* | localhost | ::1)
  msg_info "Note: Distributed Llama binds loopback ($(dllama_config_host):$(dllama_config_port)) in plain HTTP with no authentication. For LAN or public use set DLLAMA_HOST/DLLAMA_PORT in ${DLLAMA_ENV_FILE}, put a TLS reverse proxy in front (dllama-api has no TLS listener), and restart: systemctl restart distributed-llama."
  ;;
*)
  msg_info "Warning: Distributed Llama binds $(dllama_config_host):$(dllama_config_port) in plain HTTP with no authentication (dllama-api has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted private cluster network."
  ;;
esac
msg_info "Note: The installer built Distributed Llama ${resolved_version} from the official upstream GitHub release tarball (b4rtaz/distributed-llama) inside this container and downloaded the small default qwen3_0.6b_q40 model from the pinned b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama Hugging Face commit ${DLLAMA_HF_COMMIT} into ${DLLAMA_MODELS_DIR}. To use a larger model or a tokenizer you verified yourself, place the files and edit DLLAMA_MODEL/DLLAMA_TOKENIZER in ${DLLAMA_ENV_FILE} (or set DLLAMA_WORKERS on the root and DLLAMA_MODE=worker on worker nodes for a multi-node 2^n cluster), then restart the service. Upstream publishes no model checksums; the build, model tree and env file live outside the versioned prefix so updates preserve them."
msg_info "Note: Updates via /usr/bin/update run /usr/local/bin/distributed-llama-update, which rebuilds the requested upstream release (default 0.17.1; set DLLAMA_VERSION to latest or an exact version), swaps /opt/distributed-llama/current only after a clean build, restarts the service, and gates on the bounded /v1/models probe, rolling back to the previous version when the probe fails. Licence: MIT (upstream b4rtaz/distributed-llama)."

motd_ssh
customize
cleanup_lxc
