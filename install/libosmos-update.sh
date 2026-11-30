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
  local version="${LIBOSMOS_VERSION:-v0.20.2}"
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
  [[ "$port" =~ ^[0-9]+$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || {
    printf 'ERROR: invalid LIBOSMOS_PORT (%s)\n' "$port" >&2
    return 1
  }
  local container_root="${LIBOSMOS_CONTAINER_ROOT:-/}"
  local root="${LIBOSMOS_ROOT:-$container_root/opt/libosmos}"
  local expected_root="$container_root/opt/libosmos"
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
  LIBOSMOS_BIND="${LIBOSMOS_BIND:-127.0.0.1}"
  LIBOSMOS_PORT="${LIBOSMOS_PORT:-8091}"
  version="${LIBOSMOS_VERSION:-v0.20.2}"
  pack="${LIBOSMOS_PACK:-osmos1.7b}"
  bind="${LIBOSMOS_BIND:-127.0.0.1}"
  port="${LIBOSMOS_PORT:-8091}"
  container="${LIBOSMOS_CONTAINER_ROOT:?}"
  root="${LIBOSMOS_ROOT:-$container/opt/libosmos}"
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

  installed="$(sed -n 's/^LIBOSMOS_VERSION=//p' "$root/libosmos.env" 2>/dev/null || true)"
  if [[ "$version" == "$installed" ]]; then
    printf 'already running %s; nothing to do\n' "$version"
    exit 0
  fi

  exec 9>"$root/.update.lock"
  if ! flock -n 9; then
    printf 'ERROR: another update is already running (lock held)\n' >&2
    exit 1
  fi

  available_kib="$(df -k "$container" | awk 'NR == 2 {print $4}')"
  if ((available_kib < 48 * 1024 * 1024)); then
    printf 'ERROR: capacity refusal for %s (disk space)\n' "$version" >&2
    exit 1
  fi

  manifest_path="${LIBOSMOS_TEST_PACKS_MANIFEST:-}"
  if [[ -n "$manifest_path" && -f "$manifest_path" ]]; then
    if ! grep -q "\"$pack\"" "$manifest_path"; then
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

  export ROCM="${ROCM_DIR:-/opt/rocm-7.14.1}" HIP_ARCH=gfx1151
  make -C "$release" -j"$(nproc)" \
    ROCM="${ROCM_DIR:?}" HIP_ARCH=gfx1151 \
    lib/libosmos.a lib/libosmos_hip.a serve api

  api_version="$("$release/bin/osmos-api" --version)"
  serve_version="$("$release/bin/osmos-serve" --version)"
  printf '%s\n%s\n' "$api_version" "$serve_version"
  [[ "$api_version" == "osmos ${version#v}" ]]
  [[ "$serve_version" == "osmos ${version#v}" ]]

  (
    cd "$release"
    python3 tools/install/osmos_install.py --no-build --models "$root/models" "$pack"
  )
  mkdir -p "$release/configs"
  printf '{"model":"%s","max_tokens":4096}\n' "$pack" >"$release/configs/$pack.json"

  old_target="$(readlink "$root/current")"
  cp "$root/libosmos.env" "$root/.libosmos.env.previous"
  resources="cpu=${LIBOSMOS_CPU:-8} ram=${LIBOSMOS_RAM:-65536} disk=${LIBOSMOS_DISK:-256}"
  cat >"$root/libosmos.env" <<EOF
LIBOSMOS_VERSION=$version
LIBOSMOS_PACK=$pack
LIBOSMOS_BIND=$bind
LIBOSMOS_PORT=$port
LIBOSMOS_RESOURCES=$resources
EOF

  activate() {
    local target="$1"
    ln -s "$target" "$root/.current.new"
    mv -Tf "$root/.current.new" "$root/current"
  }

  rollback() {
    activate "$old_target"
    cp "$root/.libosmos.env.previous" "$root/libosmos.env"
    systemctl start libosmos.service
  }

  activate "releases/$version"
  if ! systemctl restart libosmos.service; then
    printf 'ERROR: activation failed; restoring previous release and service (rollback)\n' >&2
    rollback
    exit 1
  fi
  if ! systemctl is-active libosmos.service; then
    printf 'ERROR: health check failed; restoring previous release and service (rollback)\n' >&2
    rollback
    exit 1
  fi
fi
