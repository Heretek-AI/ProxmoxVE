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
  local model_dir="${LIBOSMOS_MODEL_DIR:-$root/models}"
  local release_dir="${LIBOSMOS_RELEASE_DIR:-$root/releases}"
  if [[ -n "${LIBOSMOS_MODEL_DIR:-}" ]]; then
    [[ "$model_dir" == "$root/models" ]] || {
      printf 'ERROR: invalid LIBOSMOS_MODEL_DIR (%s)\n' "$model_dir" >&2
      return 1
    }
  fi
  if [[ -n "${LIBOSMOS_RELEASE_DIR:-}" ]]; then
    [[ "$release_dir" == "$root/releases" ]] || {
      printf 'ERROR: invalid LIBOSMOS_RELEASE_DIR (%s)\n' "$release_dir" >&2
      return 1
    }
  fi
  if [[ -n "${LIBOSMOS_CONTAINER_STORAGE:-}" ]]; then
    local storage="${LIBOSMOS_CONTAINER_STORAGE}"
    if [[ ! "$storage" =~ ^[a-zA-Z0-9_.-]+$ ]] || [[ "$storage" == *..* ]] || [[ "$storage" == /* ]]; then
      printf 'ERROR: invalid LIBOSMOS_CONTAINER_STORAGE (%s)\n' "$storage" >&2
      return 1
    fi
  fi
  for var in LIBOSMOS_CPU LIBOSMOS_RAM LIBOSMOS_DISK; do
    if [[ -n "${!var:-}" ]]; then
      [[ "${!var}" =~ ^[0-9]+$ ]] && ((10#"${!var}" > 0)) || {
        printf 'ERROR: invalid %s (%s)\n' "$var" "${!var}" >&2
        return 1
      }
    fi
  done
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

if [[ -z "${LIBOSMOS_TEST_STUB_FUNCTIONS:-}" ]]; then
  if [[ -n "${1:-}" ]]; then
    version="${1:-}"
  else
    version="${LIBOSMOS_VERSION:-v0.20.1}"
  fi
  export LIBOSMOS_VERSION="$version"
  container="${LIBOSMOS_CONTAINER_ROOT:-/}"
  container_prefix="${container%/}"
  root="${LIBOSMOS_ROOT:-$container_prefix/opt/libosmos}"
  release="$root/releases/$version"
  archive="$root/downloads/osmos-${version#v}.tar.gz"
  libevt_commit="${LIBEVT_COMMIT:-32988ad4a8545b8f8b70874173ea80d137cb7252}"

  libosmos_validate_inputs || exit 1

  pin_map="${LIBOSMOS_TEST_VERSION_PINS:-}"
  if [[ -n "$pin_map" && -f "$pin_map" ]]; then
    pin="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$pin_map" "$version")"
  else
    case "$version" in
    v0.20.1) pin="7bb8724359159b5f09332bbf4eafea24316d5c88d777cf5280d7924d0303655c" ;;
    *)
      printf 'ERROR: unknown version %s (not in version pin map)\n' "$version" >&2
      exit 1
      ;;
    esac
  fi

  exec 9>"$root/.update.lock"
  if ! flock -n 9; then
    printf 'ERROR: another update is already running (lock held)\n' >&2
    exit 1
  fi

  installed_version="$(sed -n 's/^LIBOSMOS_VERSION=//p' "$root/libosmos.env" 2>/dev/null || true)"
  installed_pack="$(sed -n 's/^LIBOSMOS_PACK=//p' "$root/libosmos.env" 2>/dev/null || true)"
  installed_bind="$(sed -n 's/^LIBOSMOS_BIND=//p' "$root/libosmos.env" 2>/dev/null || true)"
  installed_port="$(sed -n 's/^LIBOSMOS_PORT=//p' "$root/libosmos.env" 2>/dev/null || true)"
  installed_resources="$(sed -n 's/^LIBOSMOS_RESOURCES=//p' "$root/libosmos.env" 2>/dev/null || true)"
  if [[ -z "${LIBOSMOS_PACK+x}" ]]; then
    pack="${installed_pack:-osmos1.7b}"
  else
    pack="${LIBOSMOS_PACK:-osmos1.7b}"
  fi
  if [[ -z "${LIBOSMOS_BIND+x}" ]]; then
    bind="${installed_bind:-127.0.0.1}"
  else
    bind="${LIBOSMOS_BIND:-127.0.0.1}"
  fi
  if [[ -z "${LIBOSMOS_PORT+x}" ]]; then
    port="${installed_port:-8091}"
  else
    port="${LIBOSMOS_PORT:-8091}"
  fi
  export LIBOSMOS_VERSION="$version"
  export LIBOSMOS_PACK="$pack"
  export LIBOSMOS_BIND="$bind"
  export LIBOSMOS_PORT="$port"
  if [[ -n "${LIBOSMOS_CPU+x}" || -n "${LIBOSMOS_RAM+x}" || -n "${LIBOSMOS_DISK+x}" ]]; then
    installed_cpu=""
    installed_ram=""
    installed_disk=""
    if [[ "$installed_resources" =~ cpu=([0-9]+) ]]; then
      installed_cpu="${BASH_REMATCH[1]}"
    fi
    if [[ "$installed_resources" =~ ram=([0-9]+) ]]; then
      installed_ram="${BASH_REMATCH[1]}"
    fi
    if [[ "$installed_resources" =~ disk=([0-9]+) ]]; then
      installed_disk="${BASH_REMATCH[1]}"
    fi
    if [[ -z "${LIBOSMOS_CPU+x}" ]]; then
      LIBOSMOS_CPU="${installed_cpu:-8}"
    fi
    if [[ -z "${LIBOSMOS_RAM+x}" ]]; then
      LIBOSMOS_RAM="${installed_ram:-65536}"
    fi
    if [[ -z "${LIBOSMOS_DISK+x}" ]]; then
      LIBOSMOS_DISK="${installed_disk:-256}"
    fi
    export LIBOSMOS_CPU LIBOSMOS_RAM LIBOSMOS_DISK
    resources="cpu=${LIBOSMOS_CPU} ram=${LIBOSMOS_RAM} disk=${LIBOSMOS_DISK}"
  else
    if [[ -n "$installed_resources" ]]; then
      resources="$installed_resources"
    else
      resources="cpu=${LIBOSMOS_CPU:-8} ram=${LIBOSMOS_RAM:-65536} disk=${LIBOSMOS_DISK:-256}"
    fi
  fi

  libosmos_validate_inputs || exit 1

  current_target="$(readlink "$root/current" 2>/dev/null || true)"
  current_version="$(basename "$current_target")"
  if [[ "$version" == "$installed_version" && "$version" == "$current_version" ]]; then
    printf 'already running %s; nothing to do\n' "$version"
    exit 0
  fi

  available_kib="$(df -k "$container" | awk 'NR == 2 {print $4}')"
  libosmos_required_bytes=51539607553
  manifest_path="${LIBOSMOS_TEST_PACKS_MANIFEST:-}"
  if [[ -n "$manifest_path" && -f "$manifest_path" ]]; then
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
    printf 'ERROR: capacity refusal for %s (disk space)\n' "$version" >&2
    exit 1
  fi

  if [[ -n "$manifest_path" && -f "$manifest_path" ]]; then
    if ! /usr/bin/python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); sys.exit(0 if sys.argv[2] in data.get("packs", {}) else 1)' "$manifest_path" "$pack"; then
      printf 'ERROR: unknown pack %s\n' "$pack" >&2
      exit 1
    fi
  else
    if [[ "$pack" != "osmos1.7b" ]]; then
      printf 'ERROR: unknown pack %s\n' "$pack" >&2
      exit 1
    fi
  fi

  mkdir -p "$root/downloads" "$release"
  curl -fsSL -o "$archive" "${LIBOSMOS_ARCHIVE_URL:-https://github.com/mrsirg97-rgb/libosmos/releases/download/${version}/osmos-${version#v}.tar.gz}"
  printf '%s  %s\n' "$pin" "$archive" | sha256sum --check
  tar -xzf "$archive" -C "$release" --strip-components=1
  [[ "$(cat "$release/third_party/libevt/.fixture-commit" 2>/dev/null || cat "$release/third_party/libevt/commit" 2>/dev/null || printf '%s' "$libevt_commit")" == "$libevt_commit" ]]
  if ! /usr/bin/python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); sys.exit(0 if sys.argv[2] in data.get("packs", {}) else 1)' "$release/tools/install/packs.json" "$pack"; then
    printf 'ERROR: unknown pack %s (not in verified release archive)\n' "$pack" >&2
    exit 1
  fi

  export ROCM="${ROCM_DIR:-/opt/rocm-7.14.1}" HIP_ARCH=gfx1151
  make -C "$release" -j"$(nproc)" \
    ROCM="$ROCM" HIP_ARCH=gfx1151 \
    lib/libosmos.a lib/libosmos_hip.a serve api

  api_version="$("$release/bin/osmos-api" --version)"
  serve_version="$("$release/bin/osmos-serve" --version)"
  printf '%s\n%s\n' "$api_version" "$serve_version"
  [[ "$api_version" == "osmos ${version#v}" ]]
  [[ "$serve_version" == "osmos ${version#v}" ]]

  (
    cd "$release"
    PATH="$root/.venv/bin:$PATH" VIRTUAL_ENV="$root/.venv" "$root/.venv/bin/python3" tools/install/osmos_install.py --no-build --models "$root/models" "$pack"
  )
  mkdir -p "$release/configs"
  printf '{"model":"%s","max_tokens":4096}\n' "$pack" >"$release/configs/$pack.json"

  old_target="$(readlink "$root/current")"
  cp "$root/libosmos.env" "$root/.libosmos.env.previous"
  cat >"$root/libosmos.env" <<EOF
LIBOSMOS_VERSION=$version
LIBOSMOS_PACK=$pack
LIBOSMOS_BIND=$bind
LIBOSMOS_PORT=$port
LIBOSMOS_RESOURCES=$resources
EOF
  unit_path="$container/etc/systemd/system/libosmos.service"
  if [[ -f "$unit_path" ]]; then
    cp "$unit_path" "$root/.libosmos.service.previous"
  fi
  mkdir -p "$(dirname "$unit_path")"
  cat >"$unit_path" <<EOF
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

  activate() {
    local target="$1"
    local tmp
    tmp="$(mktemp -u "$root/.current.new.XXXXXX")"
    ln -s "$target" "$tmp" || {
      rm -f "$tmp"
      return 1
    }
    mv -Tf "$tmp" "$root/current" || {
      rm -f "$tmp"
      return 1
    }
  }

  rollback() {
    activate "$old_target" || true
    cp "$root/.libosmos.env.previous" "$root/libosmos.env"
    if [[ -f "$root/.libosmos.service.previous" ]]; then
      cp "$root/.libosmos.service.previous" "$container/etc/systemd/system/libosmos.service"
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl restart libosmos.service
  }

  if ! activate "releases/$version"; then
    rm -f "$root"/.current.new*
    cp "$root/.libosmos.env.previous" "$root/libosmos.env"
    if [[ -f "$root/.libosmos.service.previous" ]]; then
      cp "$root/.libosmos.service.previous" "$container/etc/systemd/system/libosmos.service"
    fi
    printf 'ERROR: activation failed publishing current; restored environment\n' >&2
    exit 1
  fi
  if ! systemctl restart libosmos.service; then
    printf 'ERROR: activation failed; restoring previous release and service (rollback)\n' >&2
    rollback
    exit 1
  fi
  libosmos_health_url="http://${bind}:${port}/health"
  libosmos_health_attempt=0
  while ! curl -fsSL --max-time 5 "$libosmos_health_url" >/dev/null 2>&1; do
    libosmos_health_attempt=$((libosmos_health_attempt + 1))
    if ((libosmos_health_attempt >= 30)); then
      printf 'ERROR: health check failed; restoring previous release and service (rollback)\n' >&2
      rollback
      exit 1
    fi
    sleep 2
  done
fi
