#!/usr/bin/env bash
# Test-owned conforming installer fixture. This is never installed as production.
set -euo pipefail

version="${LIBOSMOS_VERSION:-v0.20.1}"
pack="${LIBOSMOS_PACK:-osmos1.7b}"
bind="${LIBOSMOS_BIND:-127.0.0.1}"
port="${LIBOSMOS_PORT:-8091}"
container="${LIBOSMOS_CONTAINER_ROOT:?}"
root="$container/opt/libosmos"
rocm_dir="${ROCM_DIR:?}"
staging="${MOCK_STAGED_SOURCE:-$root/staging}"
build_target="${MOCK_BUILD_TARGET:-$staging}"
release="$root/releases/$version"
rocm_archive="$root/downloads/rocm.tar.gz"
source_archive="$root/downloads/osmos-${version#v}.tar.gz"

[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ "$pack" =~ ^[a-z0-9][a-z0-9._-]*$ && "$pack" != *..* ]]
[[ "$bind" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
[[ "$port" =~ ^[0-9]+$ ]] && ((10#$port >= 1 && 10#$port <= 65535))

mkdir -p "$root/downloads" "$root/models" "$container/etc/systemd/system"
available_kib="$(df -k "$container" | awk 'NR == 2 {print $4}')"
if ((available_kib < 48 * 1024 * 1024)); then
  echo "capacity refusal: $pack needs fetch, derived, ROCm, source, build, and headroom" >&2
  exit 1
fi

apt-get update
apt-get install -y python3 python3-venv build-essential git cmake
pip install huggingface_hub

curl -fsSL -o "$rocm_archive" "${ROCM_TARBALL_URL:?}"
printf '%s  %s\n' "$ROCM_SHA256" "$rocm_archive" | sha256sum --check
mkdir -p "$rocm_dir"
tar -xzf "$rocm_archive" -C "$rocm_dir" --strip-components=1

curl -fsSL -o "$source_archive" "${LIBOSMOS_ARCHIVE_URL:?}"
printf '%s  %s\n' "$LIBOSMOS_SHA256" "$source_archive" | sha256sum --check
mkdir -p "$staging"
tar -xzf "$source_archive" -C "$staging" --strip-components=1
[[ "$(cat "$staging/third_party/libevt/.fixture-commit")" == "$LIBEVT_COMMIT" ]]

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
  python3 tools/install/osmos_install.py --no-build --models "$root/models" "$pack"
)

mkdir -p "$release/lib" "$release/bin" "$release/configs"
cp -a "$build_target/lib/." "$release/lib/"
cp -a "$build_target/bin/." "$release/bin/"
printf '{"model":"%s","max_tokens":4096}\n' "$pack" >"$release/configs/$pack.json"
cat >"$root/libosmos.env" <<EOF
LIBOSMOS_VERSION=$version
LIBOSMOS_PACK=$pack
LIBOSMOS_BIND=$bind
LIBOSMOS_PORT=$port
LIBOSMOS_RESOURCES=fixture
EOF
cat >"$container/etc/systemd/system/libosmos.service" <<EOF
[Unit]
Description=libosmos fixture
After=network-online.target
[Service]
EnvironmentFile=/opt/libosmos/libosmos.env
ExecStart=/opt/libosmos/current/bin/osmos-api --config /opt/libosmos/current/configs/$pack.json --host $bind --port $port
KillMode=mixed
TimeoutStopSec=300
LimitNOFILE=65535
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
ln -s "releases/$version" "$root/.current.new"
mv -Tf "$root/.current.new" "$root/current"
systemctl daemon-reload
systemctl enable libosmos.service
if ! systemctl start libosmos.service; then
  rm -f "$root/current"
  echo "activation failed; no release is active" >&2
  exit 1
fi
