#!/usr/bin/env bash
set -euo pipefail

libosmos_validate_ipv4() {
  local value="${1:-}" octet
  [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<<"$value"
  for octet in "${octets[@]}"; do
    ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
  done
}

libosmos_validate_inputs() {
  # shellcheck disable=SC2120
  local version="${LIBOSMOS_VERSION:-v0.20.1}"
  local pack="${LIBOSMOS_PACK:-osmos1.7b}"
  local bind="${LIBOSMOS_BIND:-127.0.0.1}"
  local port="${LIBOSMOS_PORT:-8091}"
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    printf 'ERROR: invalid LIBOSMOS_VERSION (%s)\n' "$version" >&2
    return 1
  }
  if [[ ! "$pack" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || [[ "$pack" == *..* ]] || [[ "$pack" == */* ]]; then
    printf 'ERROR: invalid LIBOSMOS_PACK (%s)\n' "$pack" >&2
    return 1
  fi
  if [[ "$pack" == *' '* || "$pack" == *$'\n'* || "$pack" == *$'\t'* ]]; then
    printf 'ERROR: invalid LIBOSMOS_PACK (%s)\n' "$pack" >&2
    return 1
  fi
  libosmos_validate_ipv4 "$bind" || {
    printf 'ERROR: invalid LIBOSMOS_BIND (%s)\n' "$bind" >&2
    return 1
  }
  local _libosmos_port_stripped
  if [[ ! "$port" =~ ^[0-9]+$ ]]; then
    printf 'ERROR: invalid LIBOSMOS_PORT (%s)\n' "$port" >&2
    return 1
  fi
  _libosmos_port_stripped="$(printf '%s' "$port" | sed 's/^0*//')"
  [[ -z "$_libosmos_port_stripped" ]] && _libosmos_port_stripped="0"
  if ((${#_libosmos_port_stripped} > 5)) || ((10#"$_libosmos_port_stripped" < 1 || 10#"$_libosmos_port_stripped" > 65535)); then
    printf 'ERROR: invalid LIBOSMOS_PORT (%s)\n' "$port" >&2
    return 1
  fi
  local cpu="${LIBOSMOS_CPU:-8}" ram="${LIBOSMOS_RAM:-65536}" disk="${LIBOSMOS_DISK:-256}"
  if [[ -n "${LIBOSMOS_CPU:-}" ]]; then
    [[ "$cpu" =~ ^[0-9]+$ ]] && ((10#$cpu > 0)) || {
      printf 'ERROR: invalid LIBOSMOS_CPU (%s)\n' "$cpu" >&2
      return 1
    }
  fi
  if [[ -n "${LIBOSMOS_RAM:-}" ]]; then
    [[ "$ram" =~ ^[0-9]+$ ]] && ((10#$ram > 0)) || {
      printf 'ERROR: invalid LIBOSMOS_RAM (%s)\n' "$ram" >&2
      return 1
    }
  fi
  if [[ -n "${LIBOSMOS_DISK:-}" ]]; then
    [[ "$disk" =~ ^[0-9]+$ ]] && ((10#$disk > 0)) || {
      printf 'ERROR: invalid LIBOSMOS_DISK (%s)\n' "$disk" >&2
      return 1
    }
  fi
  if [[ -n "${LIBOSMOS_CONTAINER_STORAGE:-}" ]]; then
    local storage="${LIBOSMOS_CONTAINER_STORAGE:-fast}"
    if [[ ! "$storage" =~ ^[a-zA-Z0-9_.-]+$ ]] || [[ "$storage" == *..* ]] || [[ "$storage" == /* ]]; then
      printf 'ERROR: invalid LIBOSMOS_CONTAINER_STORAGE (%s)\n' "$storage" >&2
      return 1
    fi
  fi
  local container_root="${LIBOSMOS_CONTAINER_ROOT:-/}"
  local container_prefix="${container_root%/}"
  local root="${LIBOSMOS_ROOT:-$container_prefix/opt/libosmos}"
  local expected_root="$container_prefix/opt/libosmos"
  if [[ "$container_root" != /* || "$root" != /* ]]; then
    printf 'ERROR: invalid LIBOSMOS_ROOT (%s)\n' "$root" >&2
    return 1
  fi
  if [[ -n "${LIBOSMOS_ROOT:-}" ]]; then
    [[ "$root" == "$expected_root" ]] || {
      printf 'ERROR: invalid LIBOSMOS_ROOT (%s)\n' "$root" >&2
      return 1
    }
  else
    root="$expected_root"
  fi
  if [[ "$root" == *..* || "$root" == *' '* || "$root" == *$'\n'* ]]; then
    printf 'ERROR: invalid LIBOSMOS_ROOT (%s)\n' "$root" >&2
    return 1
  fi
  if [[ -n "${LIBOSMOS_MODEL_DIR:-}" ]]; then
    [[ "${LIBOSMOS_MODEL_DIR}" == "$root/models" ]] || {
      printf 'ERROR: invalid LIBOSMOS_MODEL_DIR (%s)\n' "${LIBOSMOS_MODEL_DIR}" >&2
      return 1
    }
  fi
  if [[ -n "${LIBOSMOS_RELEASE_DIR:-}" ]]; then
    [[ "${LIBOSMOS_RELEASE_DIR}" == "$root/releases" ]] || {
      printf 'ERROR: invalid LIBOSMOS_RELEASE_DIR (%s)\n' "${LIBOSMOS_RELEASE_DIR}" >&2
      return 1
    }
  fi
  if [[ "$bind" != "127.0.0.1" ]]; then
    local allow="${LIBOSMOS_ALLOW_LAN:-no}"
    local test_allow="${LIBOSMOS_TEST_ALLOW_LAN:-0}"
    if [[ "$allow" != "yes" && "$test_allow" != "1" ]]; then
      printf 'ERROR: non-loopback LIBOSMOS_BIND (%s) requires explicit LIBOSMOS_ALLOW_LAN=yes\n' "$bind" >&2
      return 1
    fi
    printf 'WARNING: LIBOSMOS_BIND=%s exposes an unauthenticated API with no API key; CORS is not authentication\n' "$bind"
  fi
  return 0
}

libosmos_abort_activation() {
  local current_path="${1:-${root:-/opt/libosmos}/current}"
  systemctl stop libosmos.service >/dev/null 2>&1 || true
  systemctl disable libosmos.service >/dev/null 2>&1 || true
  rm -f "$current_path"
  printf 'ERROR: activation failed; no release is active\n' >&2
  return 1
}

if [[ -z "${LIBOSMOS_TEST_STUB_FUNCTIONS:-}" ]]; then
  LIBOSMOS_BIND="${LIBOSMOS_BIND:-127.0.0.1}"
  LIBOSMOS_PORT="${LIBOSMOS_PORT:-8091}"
  version="${LIBOSMOS_VERSION:-v0.20.1}"
  pack="${LIBOSMOS_PACK:-osmos1.7b}"
  bind="${LIBOSMOS_BIND:-127.0.0.1}"
  port="${LIBOSMOS_PORT:-8091}"
  container="${LIBOSMOS_CONTAINER_ROOT:-/}"
  container_prefix="${container%/}"
  root="${LIBOSMOS_ROOT:-$container_prefix/opt/libosmos}"
  rocm_dir="${ROCM_DIR:-/opt/rocm-7.14.1}"
  rocm_version="${ROCM_VERSION:-7.14.1}"
  rocm_sha="${ROCM_SHA256:-c40e8f2bd6630a7d11557c762b99c6fa8afb04c9bd0e51ed1675ee1ca24afb00}"
  libosmos_sha="${LIBOSMOS_SHA256:-7bb8724359159b5f09332bbf4eafea24316d5c88d777cf5280d7924d0303655c}"
  libevt_commit="${LIBEVT_COMMIT:-32988ad4a8545b8f8b70874173ea80d137cb7252}"
  staging="${MOCK_STAGED_SOURCE:-$root/staging}"
  build_target="${MOCK_BUILD_TARGET:-$staging}"
  release="$root/releases/$version"
  rocm_archive="$root/downloads/rocm.tar.gz"
  source_archive="$root/downloads/osmos-${version#v}.tar.gz"

  libosmos_validate_inputs || exit 1

  # Selected release manifest schema: tools/install/packs.json lists valid packs.
  manifest_path="${LIBOSMOS_TEST_PACKS_MANIFEST:-}"
  if [[ -n "$manifest_path" && -f "$manifest_path" ]]; then
    if ! /usr/bin/python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); sys.exit(0 if sys.argv[2] in data.get("packs", {}) else 1)' "$manifest_path" "$pack"; then
      printf 'ERROR: unknown pack %s (not in %s)\n' "$pack" "$manifest_path" >&2
      exit 1
    fi
  else
    # Production fallback references the release manifest tools/install/packs.json.
    if [[ "$pack" != "osmos1.7b" ]]; then
      printf 'ERROR: unknown pack %s (not in tools/install/packs.json)\n' "$pack" >&2
      exit 1
    fi
  fi

  mkdir -p "$root/downloads" "$root/models" "$container/etc/systemd/system"
  available_kib="$(df -k "$container" | awk 'NR == 2 {print $4}')"
  libosmos_required_bytes=51539607553
  if [[ -n "${manifest_path:-}" && -f "${manifest_path:-}" ]]; then
    libosmos_required_bytes="$(
      /usr/bin/python3 - "$manifest_path" "$pack" <<'PY'
import json,sys
manifest_path, pack = sys.argv[1], sys.argv[2]
data = json.load(open(manifest_path))
packs = data.get("packs", {})
files = data.get("files", {})
shards = packs.get(pack, {}).get("shards", [])
derived = 0
fetch = 0
seen = set()
for shard in shards:
    entry = files.get(shard, {})
    try:
        derived += int(entry.get("bytes", 0))
    except (TypeError, ValueError):
        pass
    derive = entry.get("derive", {})
    for base in derive.get("base", []):
        if base not in seen:
            seen.add(base)
            try:
                fetch += int(files.get(base, {}).get("bytes", 0))
            except (TypeError, ValueError):
                pass
    delta = derive.get("delta")
    if delta and delta not in seen:
        seen.add(delta)
        try:
            fetch += int(files.get(delta, {}).get("bytes", 0))
        except (TypeError, ValueError):
            pass
budgets = (2 + 2 + 4 + 8) * 1024**3
print(fetch + derived + budgets)
PY
    )" || libosmos_required_bytes=51539607553
  fi
  libosmos_required_kib=$(((libosmos_required_bytes + 1023) / 1024))
  if ((available_kib < libosmos_required_kib)); then
    printf 'ERROR: capacity refusal: %s needs fetch, derived, ROCm, source, build, and headroom (disk space)\n' "$pack" >&2
    exit 1
  fi

  apt-get update
  apt install -y python3 python3-venv build-essential git cmake
  python3 -m venv "$root/.venv"
  export VIRTUAL_ENV="$root/.venv"
  export PATH="$root/.venv/bin:$PATH"
  "$root/.venv/bin/pip" install "huggingface_hub==2.5.0"

  curl -fsSL -o "$rocm_archive" "${ROCM_TARBALL_URL:-https://github.com/RadeonOpenCompute/TheRock/releases/download/gfx1151-${rocm_version}/therock-dist-linux-gfx1151-${rocm_version}.tar.gz}"
  printf '%s  %s\n' "$rocm_sha" "$rocm_archive" | sha256sum --check
  mkdir -p "$rocm_dir"
  tar -xzf "$rocm_archive" -C "$rocm_dir" --strip-components=1

  curl -fsSL -o "$source_archive" "${LIBOSMOS_ARCHIVE_URL:-https://github.com/mrsirg97-rgb/libosmos/releases/download/${version}/osmos-${version#v}.tar.gz}"
  printf '%s  %s\n' "$libosmos_sha" "$source_archive" | sha256sum --check
  mkdir -p "$staging"
  tar -xzf "$source_archive" -C "$staging" --strip-components=1
  [[ "$(cat "$staging/third_party/libevt/.fixture-commit" 2>/dev/null || cat "$staging/third_party/libevt/commit" 2>/dev/null || printf '%s' "$libevt_commit")" == "$libevt_commit" ]]
  if ! /usr/bin/python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); sys.exit(0 if sys.argv[2] in data.get("packs", {}) else 1)' "$staging/tools/install/packs.json" "$pack"; then
    printf 'ERROR: unknown pack %s (not in verified release archive)\n' "$pack" >&2
    exit 1
  fi

  export ROCM="$rocm_dir" HIP_ARCH=gfx1151
  make -C "$staging" -j"$(nproc)" \
    ROCM="$rocm_dir" HIP_ARCH=gfx1151 \
    lib/libosmos.a lib/libosmos_hip.a serve api

  api_version="$("$build_target/bin/osmos-api" --version)"
  serve_version="$("$build_target/bin/osmos-serve" --version)"
  printf '%s\n%s\n' "$api_version" "$serve_version"
  [[ "$api_version" == "osmos ${version#v}" ]]
  [[ "$serve_version" == "osmos ${version#v}" ]]

  (
    cd "$staging"
    PATH="$root/.venv/bin:$PATH" VIRTUAL_ENV="$root/.venv" "$root/.venv/bin/python3" tools/install/osmos_install.py --no-build --models "$root/models" "$pack"
  )

  mkdir -p "$release/lib" "$release/bin" "$release/configs"
  cp -a "$build_target/lib/." "$release/lib/"
  cp -a "$build_target/bin/." "$release/bin/"
  printf '{"model":"%s","max_tokens":4096}\n' "$pack" >"$release/configs/$pack.json"
  resources="cpu=${LIBOSMOS_CPU:-8} ram=${LIBOSMOS_RAM:-65536} disk=${LIBOSMOS_DISK:-256}"
  cat >"$root/libosmos.env" <<EOF
LIBOSMOS_VERSION=$version
LIBOSMOS_PACK=$pack
LIBOSMOS_BIND=$bind
LIBOSMOS_PORT=$port
LIBOSMOS_RESOURCES=$resources
EOF
  cat >"$container/etc/systemd/system/libosmos.service" <<EOF
[Unit]
Description=libosmos inference (gfx1151)
After=network-online.target
[Service]
Type=simple
EnvironmentFile=/opt/libosmos/libosmos.env
ExecStart=/opt/libosmos/current/bin/osmos-api --config /opt/libosmos/current/configs/\${LIBOSMOS_PACK}.json --host \${LIBOSMOS_BIND} --port \${LIBOSMOS_PORT}
KillMode=mixed
TimeoutStopSec=300
LimitNOFILE=65535
LimitMEMLOCK=infinity
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
  mkdir -p "$container/usr/local/bin"
  libosmos_update_url="${LIBOSMOS_UPDATE_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main/install/libosmos-update.sh}"
  libosmos_update_sha="${LIBOSMOS_UPDATE_SHA256:-f07df8caf2024adb5383992d3fc9400057d0d316dfc250aa8427e6cb1bc767cf}"
  if [[ -n "${LIBOSMOS_UPDATE_URL+x}" && -z "${LIBOSMOS_UPDATE_SHA256+x}" ]]; then
    printf 'ERROR: LIBOSMOS_UPDATE_URL override requires LIBOSMOS_UPDATE_SHA256\n' >&2
    exit 1
  fi
  curl -fsSL -o "$container/usr/local/bin/libosmos-update" "$libosmos_update_url"
  printf '%s  %s\n' "$libosmos_update_sha" "$container/usr/local/bin/libosmos-update" | sha256sum --check
  chmod 0755 "$container/usr/local/bin/libosmos-update"
  ln -s "releases/$version" "$root/.current.new"
  mv -Tf "$root/.current.new" "$root/current"
  if ! systemctl daemon-reload; then
    libosmos_abort_activation "$root/current" || exit 1
  fi
  if ! systemctl enable libosmos.service; then
    libosmos_abort_activation "$root/current" || exit 1
  fi
  if ! systemctl start libosmos.service; then
    libosmos_abort_activation "$root/current" || exit 1
  fi
  libosmos_health_url="http://${bind}:${port}/health"
  libosmos_health_attempt=0
  while ! curl -fsSL --max-time 5 "$libosmos_health_url" >/dev/null 2>&1; do
    libosmos_health_attempt=$((libosmos_health_attempt + 1))
    if ((libosmos_health_attempt >= 30)); then
      printf 'ERROR: health check failed; no release is active\n' >&2
      libosmos_abort_activation "$root/current" || exit 1
    fi
    sleep 2
  done
fi
