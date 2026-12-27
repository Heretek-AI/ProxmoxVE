#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${FUNCTIONS_FILE_PATH:-}" ]]; then
  source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
  color
  verb_ip6
  catch_errors
  setting_up_container
  network_check
  update_os
fi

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
  local version="${LIBOSMOS_VERSION:-v0.38.2}"
  local pack="${LIBOSMOS_PACK:-osmos1.7b-q4}"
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
  version="${LIBOSMOS_VERSION:-v0.38.2}"
  pack="${LIBOSMOS_PACK:-osmos1.7b-q4}"
  bind="${LIBOSMOS_BIND:-127.0.0.1}"
  port="${LIBOSMOS_PORT:-8091}"
  container="${LIBOSMOS_CONTAINER_ROOT:-/}"
  container_prefix="${container%/}"
  root="${LIBOSMOS_ROOT:-$container_prefix/opt/libosmos}"
  rocm_dir="${ROCM_DIR:-/opt/rocm}"
  rocm_sha="${ROCM_SHA256:-}"
  libosmos_sha="${LIBOSMOS_SHA256:-d3ed282f6bcb9d6c20243a60be221db806975dae9d6ae4754bd7ddaad9ac0ff8}"
  staging="${MOCK_STAGED_SOURCE:-$root/staging}"
  build_target="${MOCK_BUILD_TARGET:-$staging}"
  release="$root/releases/$version"
  rocm_archive="$root/downloads/rocm.tar.gz"
  source_archive="$root/downloads/osmos-${version#v}.tar.gz"

  libosmos_validate_inputs || exit 1

  # Selected release manifest schema: tools/install/packs.json lists valid packs.
  manifest_path="${LIBOSMOS_TEST_PACKS_MANIFEST:-}"
  if [[ -n "$manifest_path" && -f "$manifest_path" ]] && ! /usr/bin/python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); sys.exit(0 if sys.argv[2] in data.get("packs", {}) else 1)' "$manifest_path" "$pack"; then
    printf 'ERROR: unknown pack %s (not in %s)\n' "$pack" "$manifest_path" >&2
    exit 1
  fi

  mkdir -p "$root/downloads" "$root/models" "$container/etc/systemd/system"
  /usr/bin/python3 -c 'import os,sys,tempfile; d=sys.argv[1]; fd,name=tempfile.mkstemp(prefix=".libosmos-odirect-",dir=d); os.close(fd)
try:
    p=os.open(name,os.O_RDONLY|os.O_DIRECT); os.close(p)
except OSError as e:
    print(f"ERROR: {d} does not support O_DIRECT ({e})",file=sys.stderr); raise SystemExit(1)
finally:
    os.unlink(name)' "$root/models"

  available_kib="$(df -k "$container" | awk 'NR == 2 {print $4}')"
  libosmos_required_bytes=$((20 * 1024 * 1024 * 1024))
  libosmos_required_kib=$(((libosmos_required_bytes + 1023) / 1024))
  if ((available_kib < libosmos_required_kib)); then
    printf 'ERROR: capacity refusal: %s needs at least 20 GiB free for ROCm, build, and starter pack (disk space)\n' "$pack" >&2
    exit 1
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates curl python3 python3-venv build-essential git cmake
  python3 -m venv "$root/.venv"
  export VIRTUAL_ENV="$root/.venv"
  export PATH="$root/.venv/bin:$PATH"
  "$root/.venv/bin/pip" install --upgrade pip "huggingface_hub>=0.30.0"

  if [[ -z "${ROCM_TARBALL_URL:-}" ]]; then
    rocm_index="${ROCM_TARBALL_INDEX_URL:-https://nightly.repo.amd.com/rocm/core/tarball/}"
    rocm_filename="$(curl -fsSL --proto '=https' --tlsv1.2 "$rocm_index" | grep -oE 'therock-dist-linux-gfx1151-[0-9][^"<]+\.tar\.gz' | sort -u | tail -n 1)"
    [[ -n "$rocm_filename" ]] || {
      printf 'ERROR: could not resolve latest gfx1151 ROCm tarball from %s\n' "$rocm_index" >&2
      exit 1
    }
    rocm_tarball_url="${rocm_index%/}/${rocm_filename}"
  else
    rocm_tarball_url="$ROCM_TARBALL_URL"
  fi
  curl -fsSL --proto '=https' --tlsv1.2 -o "$rocm_archive" "$rocm_tarball_url"
  if [[ -n "$rocm_sha" ]]; then
    printf '%s  %s\n' "$rocm_sha" "$rocm_archive" | sha256sum --check
  fi
  mkdir -p "$rocm_dir"
  tar -xzf "$rocm_archive" -C "$rocm_dir" --strip-components=1
  rm -f "$rocm_archive"

  curl -fsSL --proto '=https' --tlsv1.2 -o "$source_archive" "${LIBOSMOS_ARCHIVE_URL:-https://github.com/mrsirg97-rgb/libosmos/releases/download/${version}/osmos-${version#v}.tar.gz}"
  if [[ "$version" != "v0.38.2" && -z "${LIBOSMOS_SHA256:-}" ]]; then
    libosmos_sha="$(curl -fsSL --proto '=https' --tlsv1.2 "https://github.com/mrsirg97-rgb/libosmos/releases/download/${version}/checksums.txt" | awk -v f="osmos-${version#v}.tar.gz" '$2 == f {print $1; exit}')"
  fi
  printf '%s  %s\n' "$libosmos_sha" "$source_archive" | sha256sum --check
  mkdir -p "$staging"
  tar -xzf "$source_archive" -C "$staging" --strip-components=1
  rm -f "$source_archive"
  if ! /usr/bin/python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); sys.exit(0 if sys.argv[2] in data.get("packs", {}) else 1)' "$staging/tools/install/packs.json" "$pack"; then
    printf 'ERROR: unknown pack %s (not in verified release archive)\n' "$pack" >&2
    exit 1
  fi

  export ROCM="$rocm_dir" HIP_ARCH=gfx1151
  make -C "$staging" -j"$(nproc)" \
    ROCM="$rocm_dir" HIP_ARCH=gfx1151 \
    KERNEL_DEFS="-Wno-hip-deprecated-builtins" \
    lib/libosmos.a lib/libosmos_hip.a serve api

  api_version="$("$build_target/bin/osmos-api" --version)"
  serve_version="$("$build_target/bin/osmos-serve" --version)"
  printf '%s\n%s\n' "$api_version" "$serve_version"
  [[ "$api_version" == "osmos ${version#v}" ]]
  [[ "$serve_version" == "osmos ${version#v}" ]]

  (
    cd "$staging"
    PATH="$root/.venv/bin:$PATH" VIRTUAL_ENV="$root/.venv" ROCM="$rocm_dir" "$root/.venv/bin/python3" tools/install/osmos_install.py --no-build --models "$root/models" "$pack"
  )

  mkdir -p "$release/lib" "$release/bin"
  cp -a "$build_target/lib/." "$release/lib/"
  cp -a "$build_target/bin/." "$release/bin/"
  resources="cpu=${LIBOSMOS_CPU:-8} ram=${LIBOSMOS_RAM:-65536} disk=${LIBOSMOS_DISK:-64}"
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
Environment=ROCM=$rocm_dir
Environment=LD_LIBRARY_PATH=$rocm_dir/lib
EnvironmentFile=/opt/libosmos/libosmos.env
ExecStart=/opt/libosmos/current/bin/osmos-api --config /opt/libosmos/models/\${LIBOSMOS_PACK} --host \${LIBOSMOS_BIND} --port \${LIBOSMOS_PORT}
KillMode=mixed
TimeoutStopSec=300
LimitNOFILE=65535
LimitMEMLOCK=infinity
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
  mkdir -p "$container/usr/local/bin"
  libosmos_update_url="${LIBOSMOS_UPDATE_URL:-${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/install/libosmos-update.sh}"
  libosmos_update_sha="${LIBOSMOS_UPDATE_SHA256:-e04a5b4c027d4ca858b63c336eefef4b1e4f09e807b862949b12ad2600b04e5b}"
  if [[ -n "${LIBOSMOS_UPDATE_URL+x}" && -z "${LIBOSMOS_UPDATE_SHA256+x}" ]]; then
    printf 'ERROR: LIBOSMOS_UPDATE_URL override requires LIBOSMOS_UPDATE_SHA256\n' >&2
    exit 1
  fi
  if curl -fsSL --proto '=https' --tlsv1.2 -o "$container/usr/local/bin/libosmos-update" "$libosmos_update_url"; then
    printf '%s  %s\n' "$libosmos_update_sha" "$container/usr/local/bin/libosmos-update" | sha256sum --check
    chmod 0755 "$container/usr/local/bin/libosmos-update"
  fi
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

  if [[ -n "${FUNCTIONS_FILE_PATH:-}" ]]; then
    motd_ssh
    customize
    cleanup_lxc
  fi
fi
