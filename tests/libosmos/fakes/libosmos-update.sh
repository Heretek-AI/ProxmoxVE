#!/usr/bin/env bash
# Test-owned conforming updater fixture. This is never installed as production.
set -euo pipefail

version="${LIBOSMOS_VERSION:-v0.20.2}"
pack="${LIBOSMOS_PACK:-osmos1.7b}"
bind="${LIBOSMOS_BIND:-127.0.0.1}"
port="${LIBOSMOS_PORT:-8091}"
container="${LIBOSMOS_CONTAINER_ROOT:?}"
root="$container/opt/libosmos"
release="$root/releases/$version"
archive="$root/downloads/osmos-${version#v}.tar.gz"

[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ "$pack" =~ ^[a-z0-9][a-z0-9._-]*$ && "$pack" != *..* ]]
[[ "$bind" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
[[ "$port" =~ ^[0-9]+$ ]] && ((10#$port >= 1 && 10#$port <= 65535))

pin="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' \
  "${LIBOSMOS_TEST_VERSION_PINS:?}" "$version")"
installed="$(sed -n 's/^LIBOSMOS_VERSION=//p' "$root/libosmos.env")"
if [[ "$version" == "$installed" ]]; then
  echo "already running $version; nothing to do"
  exit 0
fi

exec 9>"$root/.update.lock"
if ! flock -n 9; then
  echo "another update is already running" >&2
  exit 1
fi

available_kib="$(df -k "$container" | awk 'NR == 2 {print $4}')"
if ((available_kib < 48 * 1024 * 1024)); then
  echo "capacity refusal for $version" >&2
  exit 1
fi

mkdir -p "$root/downloads" "$release"
curl -fsSL -o "$archive" "${LIBOSMOS_ARCHIVE_URL:?}"
printf '%s  %s\n' "$pin" "$archive" | sha256sum --check
tar -xzf "$archive" -C "$release" --strip-components=1
[[ "$(cat "$release/third_party/libevt/.fixture-commit")" == "$LIBEVT_COMMIT" ]]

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
cat >"$root/libosmos.env" <<EOF
LIBOSMOS_VERSION=$version
LIBOSMOS_PACK=$pack
LIBOSMOS_BIND=$bind
LIBOSMOS_PORT=$port
LIBOSMOS_RESOURCES=fixture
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
  echo "activation failed; restoring previous release and service" >&2
  rollback
  exit 1
fi
if ! systemctl is-active libosmos.service; then
  echo "health check failed; restoring previous release and service" >&2
  rollback
  exit 1
fi
