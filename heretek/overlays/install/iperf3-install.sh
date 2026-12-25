#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/esnet/iperf

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. ESnet publishes iperf3 as a source tarball only
# (iperf-<version>.tar.gz plus a .sha256 asset on the GitHub release);
# Debian 13's iperf3 package is 3.18-2+deb13u2, several releases behind
# the current upstream 3.22.1, so this installer builds the pinned
# release from source instead of taking the distro package. The SHA-256
# below is the digest published with the 3.22.1 release asset (verified
# live: the downloaded tarball matches both the .sha256 asset and this
# pinned digest); the download is checked against it before anything is
# compiled or installed. Later releases are verified against the
# .sha256 asset published for that release (see iperf3-build-install).
IPERF3_PINNED_VERSION="3.22.1"
IPERF3_PINNED_SHA256="de018b5252e2a7068c89fac8b35a295d83334f2b7814aa9532a2a8107b04a4a9"
IPERF3_VERSION="${var_iperf3_version:-${IPERF3_PINNED_VERSION}}"
IPERF3_VERSION="${IPERF3_VERSION#v}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  libsctp-dev \
  libssl-dev
msg_ok "Installed Dependencies"

msg_info "Creating iperf3 Build Helper"
cat <<'EOF' >/usr/local/bin/iperf3-build-install
#!/usr/bin/env bash
# Downloads the official ESnet iperf3 source tarball for a release,
# verifies its SHA-256, stages the build (./configure && make &&
# make install DESTDIR=<stage>), validates the staged artifacts, and
# only then activates them live -- preserving the previously installed
# executable and libiperf for rollback if activation or a later check
# fails, so a failed update never strands a half-installed service.
# Usage: iperf3-build-install [X.Y[.Z] | vX.Y[.Z]]   (default: pinned 3.22.1)
set -euo pipefail

pinned_version="3.22.1"
pinned_sha256="de018b5252e2a7068c89fac8b35a295d83334f2b7814aa9532a2a8107b04a4a9"

version="${1:-${pinned_version}}"
version="${version#v}"
[[ "${version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
  echo "ERROR: invalid iperf3 version: ${version}" >&2
  exit 1
}

asset="iperf-${version}.tar.gz"
base_url="https://github.com/esnet/iperf/releases/download/${version}"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"

# For the pinned release the digest shipped with this installer is
# authoritative. For any other release, require the .sha256 asset ESnet
# publishes alongside the tarball and refuse to proceed without a
# well-formed digest.
expected=""
if [[ "${version}" == "${pinned_version}" ]]; then
  expected="${pinned_sha256}"
else
  sha_file="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "${base_url}/${asset}.sha256" 2>/dev/null | awk 'NR == 1 {print $1}' || true)"
  if [[ "${sha_file}" =~ ^[0-9a-f]{64}$ ]]; then
    expected="${sha_file}"
  fi
fi
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest available for ${asset} (${version}); refusing to build unverified" >&2
  exit 1
}
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

tar -xzf "${tmpdir}/${asset}" -C "${tmpdir}" || {
  echo "ERROR: failed to extract ${asset}" >&2
  exit 1
}
src_dir="${tmpdir}/iperf-${version}"
[[ -d "${src_dir}" && ! -L "${src_dir}" ]] || {
  echo "ERROR: unexpected top-level directory in ${asset}" >&2
  exit 1
}
[[ -f "${src_dir}/configure" && -f "${src_dir}/Makefile.in" ]] || {
  echo "ERROR: unexpected contents in ${asset}; configure script missing" >&2
  exit 1
}

(cd "${src_dir}" && ./configure && make -j"$(nproc)" && make install DESTDIR="${tmpdir}/stage")

# Validate the staged tree before touching the live installation, so a
# broken build never replaces a working one.
stage_bin="${tmpdir}/stage/usr/local/bin/iperf3"
# Prefer the real library file over its soname symlink (install/cp -a of
# the symlink name alone would not install the library body).
stage_lib=""
stage_lib_dir=""
for candidate in "${tmpdir}"/stage/usr/local/lib/libiperf.so.* "${tmpdir}"/stage/usr/local/lib64/libiperf.so.* "${tmpdir}"/stage/usr/local/lib/libiperf.so "${tmpdir}"/stage/usr/local/lib64/libiperf.so; do
  if [[ -e "${candidate}" && ! -L "${candidate}" ]]; then
    stage_lib="${candidate}"
    stage_lib_dir="$(dirname "${candidate}")"
    break
  fi
done
if [[ -z "${stage_lib}" ]]; then
  for candidate in "${tmpdir}"/stage/usr/local/lib/libiperf.so* "${tmpdir}"/stage/usr/local/lib64/libiperf.so*; do
    if [[ -e "${candidate}" || -L "${candidate}" ]]; then
      stage_lib="${candidate}"
      stage_lib_dir="$(dirname "${candidate}")"
      break
    fi
  done
fi
[[ -x "${stage_bin}" ]] || {
  echo "ERROR: iperf3 binary missing from staged install" >&2
  exit 1
}
[[ -n "${stage_lib}" ]] || {
  echo "ERROR: libiperf missing from staged install" >&2
  exit 1
}
"${stage_bin}" --version 2>/dev/null | grep -q "iperf ${version}" || {
  echo "ERROR: staged iperf3 does not report version ${version}" >&2
  exit 1
}

# Activate: preserve the currently installed executable and libiperf so
# they can be restored if activation or the linker-cache refresh fails.
# Only after the new artifacts are live and verified are the version
# records updated.
live_bin="/usr/local/bin/iperf3"
backup_dir="${tmpdir}/backup"
had_live=0
mkdir -p "${backup_dir}"
if [[ -e "${live_bin}" || -L "${live_bin}" ]]; then
  had_live=1
  cp -a "${live_bin}" "${backup_dir}/iperf3" || {
    echo "ERROR: failed to preserve installed iperf3 binary for rollback" >&2
    exit 1
  }
  for candidate in /usr/local/lib/libiperf.so* /usr/local/lib64/libiperf.so*; do
    if [[ -e "${candidate}" || -L "${candidate}" ]]; then
      cp -a "${candidate}" "${backup_dir}/" || {
        echo "ERROR: failed to preserve installed libiperf for rollback" >&2
        exit 1
      }
    fi
  done
fi

live_lib_dir="${stage_lib_dir#"${tmpdir}/stage"}"

restore_previous() {
  echo "ERROR: activation failed; restoring previous iperf3 installation" >&2
  if [[ "${had_live}" == "1" ]]; then
    cp -a "${backup_dir}/iperf3" "${live_bin}" 2>/dev/null || true
    for f in "${backup_dir}"/libiperf.so*; do
      [[ -e "${f}" || -L "${f}" ]] || continue
      cp -a "${f}" "${live_lib_dir}/" 2>/dev/null || true
    done
    ldconfig 2>/dev/null || true
  fi
}

activate_fail() {
  echo "ERROR: $1" >&2
  restore_previous
  exit 1
}

install -m 0755 "${stage_bin}" "${live_bin}" || activate_fail "failed to install staged iperf3 binary"
# Install the full staged libiperf set (real file + soname symlinks);
# cp -a of a symlink whose target was staged under DESTDIR would break,
# so resolve to the live directory matching the staged layout.
mkdir -p "${live_lib_dir}" || activate_fail "failed to create live libiperf directory ${live_lib_dir}"
for candidate in "${stage_lib_dir}"/libiperf.so*; do
  [[ -e "${candidate}" || -L "${candidate}" ]] || continue
  if [[ -L "${candidate}" ]]; then
    ln -sf "$(basename "$(readlink "${candidate}")")" "${live_lib_dir}/$(basename "${candidate}")" || activate_fail "failed to install staged libiperf symlink $(basename "${candidate}")"
  else
    install -m 0755 "${candidate}" "${live_lib_dir}/$(basename "${candidate}")" || activate_fail "failed to install staged libiperf $(basename "${candidate}")"
  fi
done
# Refresh the linker cache so the installed binary finds libiperf at
# service start; a failure here must roll back, not strand the new build.
ldconfig || activate_fail "ldconfig failed after installing iperf3 ${version}"

[[ -x "${live_bin}" ]] || activate_fail "iperf3 binary missing after activation"
"${live_bin}" --version 2>/dev/null | grep -q "iperf ${version}" || activate_fail "activated iperf3 does not report version ${version}"

mkdir -p /opt/iperf3
printf '%s\n' "${version}" >/opt/iperf3/VERSION
printf '%s\n' "${version}" >"${HOME:-/root}/.iperf3"
echo "Installed iperf3 ${version}"
EOF
chmod +x /usr/local/bin/iperf3-build-install
msg_ok "Created iperf3 Build Helper"

msg_info "Installing iperf3 v${IPERF3_VERSION}"
$STD /usr/local/bin/iperf3-build-install "${IPERF3_VERSION}"
msg_ok "Installed iperf3 v${IPERF3_VERSION}"

msg_info "Creating iperf3 User"
if ! id iperf3 >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /nonexistent --shell /usr/sbin/nologin iperf3
fi
msg_ok "Created iperf3 User"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/iperf3.service
[Unit]
Description=iperf3 server
Documentation=https://github.com/esnet/iperf
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=iperf3
Group=iperf3
ExecStart=/usr/local/bin/iperf3 -s -p 5201 --interval 0
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
LockPersonality=true
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now iperf3
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
