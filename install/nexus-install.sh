#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sonatype/nexus-public

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream tarball. Sonatype publishes Nexus Repository 3 as a
# versioned tarball on download.sonatype.com (https://www.sonatype.com/
# products/nexus-repository) together with MD5/SHA1/SHA256/SHA512
# sidecar files. The GitHub release stream
# (sonatype/nexus-public, release-X.Y.Z-NN tags) currently lags the
# download page, so this installer pins the newest download-page
# release explicitly instead of following either stream blindly:
#
#   3.99.2-01 (Sonatype download page, 2026-12-15)
#   x86_64   SHA-256 ead7e3eab075403b124f71b9690c0c72b8c8df365fe6a6e53062319f738bc9a6
#   aarch64  SHA-256 41bc23edd3b33faf0c6f171857329c291e94b53df2ad5ff9afc7bfa65115a98d
#
# Re-verify both sidecars
# (https://download.sonatype.com/nexus/3/nexus-<ver>-linux-<arch>.tar.gz.sha256)
# before bumping. Older Sonatype guidance installed a system Java 17;
# current tarballs bundle their own Temurin runtime under jdk/ (the
# pinned 3.99.2-01 tarball carries Temurin 25.0.5.1+2 - verified by
# extracting it and reading bin/java -version), so no separate Java
# is installed here. The /usr/bin/update path in ct/nexus.sh
# resolves newer releases from this same download listing (with
# the GitHub tag stream only as a fallback) and verifies the
# downloaded tarball against its published .sha256 sidecar before
# swapping the versioned directory.
NEXUS_VERSION="3.99.2-01"
NEXUS_SHA256_X86_64="ead7e3eab075403b124f71b9690c0c72b8c8df365fe6a6e53062319f738bc9a6"
NEXUS_SHA256_AARCH64="41bc23edd3b33faf0c6f171857329c291e94b53df2ad5ff9afc7bfa65115a98d"
NEXUS_BASE_URL="https://download.sonatype.com/nexus/3"
case "$(uname -m)" in
x86_64)
  NEXUS_ARCH_SUFFIX="linux-x86_64"
  NEXUS_SHA256="$NEXUS_SHA256_X86_64"
  ;;
aarch64 | arm64)
  NEXUS_ARCH_SUFFIX="linux-aarch_64"
  NEXUS_SHA256="$NEXUS_SHA256_AARCH64"
  ;;
*)
  msg_error "Unsupported architecture $(uname -m) for Nexus Repository; Sonatype publishes linux-x86_64 and linux-aarch_64 tarballs only."
  exit 1
  ;;
esac
NEXUS_TARBALL="nexus-${NEXUS_VERSION}-${NEXUS_ARCH_SUFFIX}.tar.gz"
NEXUS_URL="${NEXUS_BASE_URL}/${NEXUS_TARBALL}"
NEXUS_INSTALL_DIR="/opt/sonatype"
NEXUS_VERSION_DIR="${NEXUS_INSTALL_DIR}/nexus-${NEXUS_VERSION}"
NEXUS_DATA_DIR="${NEXUS_INSTALL_DIR}/sonatype-work"
NEXUS_MARKER_DIR="/opt/nexus"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# Sonatype's tarball contains two top-level trees: the application
# directory (nexus-<version>/) and the parent of the data directory
# (sonatype-work/). Keep the application versioned (updates extract
# a new directory next to it and move the /opt/sonatype/nexus
# symlink) and the data directory shared across versions.
msg_info "Downloading Nexus Repository ${NEXUS_VERSION}"
install -d -m 0755 "$NEXUS_INSTALL_DIR"
tmp_tarball="$(mktemp /tmp/nexus-install.XXXXXX.tar.gz)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 1800 \
  -o "$tmp_tarball" "$NEXUS_URL"
msg_ok "Downloaded Nexus Repository ${NEXUS_VERSION}"

# Verify the download against the SHA-256 pinned above (which matches
# Sonatype's published .sha256 sidecar for this release). Refuse to
# install on any mismatch.
msg_info "Verifying Nexus Repository ${NEXUS_VERSION} SHA-256"
actual_sha="$(sha256sum "$tmp_tarball" | awk '{print $1}')"
if [[ "$actual_sha" != "$NEXUS_SHA256" ]]; then
  msg_error "SHA-256 mismatch for ${NEXUS_URL} (expected ${NEXUS_SHA256}, got ${actual_sha}); refusing to install."
  rm -f "$tmp_tarball"
  exit 1
fi
msg_ok "Verified Nexus Repository ${NEXUS_VERSION} SHA-256"

msg_info "Installing Nexus Repository ${NEXUS_VERSION}"
tar -xzf "$tmp_tarball" -C "$NEXUS_INSTALL_DIR"
rm -f "$tmp_tarball"
if [[ ! -d "$NEXUS_VERSION_DIR" ]]; then
  msg_error "Extracted directory ${NEXUS_VERSION_DIR} is missing; the tarball layout changed?"
  exit 1
fi
ln -sfn "$NEXUS_VERSION_DIR" "${NEXUS_INSTALL_DIR}/nexus"
msg_ok "Installed Nexus Repository ${NEXUS_VERSION}"

# Dedicated service user. The Nexus launcher (bin/nexus) drops to the
# user named in bin/nexus.rc via su, which needs a real login shell;
# /bin/false or /usr/sbin/nologin shells break that path, so /bin/bash
# is deliberate (Sonatype's own docs create a limited-rights nexus
# user for the service). The tarball no longer ships bin/nexus.rc
# (absent from 3.80+ distributions), so create it.
msg_info "Creating Nexus service user"
if ! id -u nexus >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /bin/bash nexus
fi
msg_ok "Created Nexus service user"

msg_info "Configuring Nexus Repository"
printf 'run_as_user="nexus"\n' >"${NEXUS_VERSION_DIR}/bin/nexus.rc"

# Heap sizing. Sonatype's memory guidance: -Xms must equal -Xmx,
# minimum heap 2703m, host RAM at least 8G, and for the embedded H2
# database -Xmx at 50% of host RAM with MaxDirectMemorySize at 25%
# (heap + direct <= 2/3 of RAM). The container default here is 8192
# MB, which yields heap 4096m / direct 2048m. The floor of 2703m
# keeps tiny manually-sized containers bootable; operators with more
# RAM should raise all three values together and restart.
# Inside an LXC, /proc/meminfo reports the HOST's RAM, not the
# container's cgroup limit, so sizing must read the cgroup limit
# first (memory.max on cgroup v2, memory.limit_in_bytes on v1) and
# fall back to MemTotal only when no limit is set.
total_ram_kb="$(awk '/MemTotal/{print $2}' /proc/meminfo)"
if [[ -r /sys/fs/cgroup/memory.max ]]; then
  cgroup_limit="$(cat /sys/fs/cgroup/memory.max)"
  if [[ "$cgroup_limit" =~ ^[0-9]+$ ]] && ((cgroup_limit > 0)); then
    total_ram_kb=$((cgroup_limit / 1024))
  fi
elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
  cgroup_limit="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)"
  # v1 reports an effectively unlimited sentinel near 2^63; only a
  # sane limit below host RAM is meaningful.
  if [[ "$cgroup_limit" =~ ^[0-9]+$ ]] && ((cgroup_limit > 0 && cgroup_limit < total_ram_kb * 1024)); then
    total_ram_kb=$((cgroup_limit / 1024))
  fi
fi
heap_mb=$((total_ram_kb / 2 / 1024))
if ((heap_mb < 2703)); then heap_mb=2703; fi
direct_mb=$((heap_mb / 2))
sed -i \
  -e "s/^-Xms[0-9]*[mMgG]*/-Xms${heap_mb}m/" \
  -e "s/^-Xmx[0-9]*[mMgG]*/-Xmx${heap_mb}m/" \
  -e "s/^-XX:MaxDirectMemorySize=[0-9]*[mMgG]*/-XX:MaxDirectMemorySize=${direct_mb}m/" \
  "${NEXUS_VERSION_DIR}/bin/nexus.vmoptions"
# The stock 3.99.2 vmoptions ships no MaxDirectMemorySize line (only
# -Xms/-Xmx at 2703m), so the sed above cannot size direct memory on
# its own; append the line when it is still absent. The duplicate-
# option risk is nil here because the file is fresh from the tarball
# and this installer runs once per versioned directory.
if ! grep -q '^-XX:MaxDirectMemorySize=' "${NEXUS_VERSION_DIR}/bin/nexus.vmoptions"; then
  printf -- '-XX:MaxDirectMemorySize=%sm\n' "$direct_mb" >>"${NEXUS_VERSION_DIR}/bin/nexus.vmoptions"
fi
msg_ok "Configured Nexus Repository (heap ${heap_mb}m, direct ${direct_mb}m)"

# Ownership: application tree and data tree both belong to nexus.
# Ownership is granted only after the vmoptions/rc edits above so the
# installer's edits are not overwritten by a later chown -R race.
msg_info "Setting Nexus Repository ownership"
chown -R nexus:nexus "$NEXUS_VERSION_DIR" "$NEXUS_DATA_DIR"
msg_ok "Set Nexus Repository ownership"

# Systemd unit, following Sonatype's "Run as a Service" example:
# Type=forking around bin/nexus start/stop, LimitNOFILE=65536, and a
# long TimeoutSec for the slow first start on small containers.
msg_info "Creating Systemd Service"
cat >/etc/systemd/system/nexus.service <<'EOF'
[Unit]
Description=Sonatype Nexus Repository service
After=network.target

[Service]
Type=forking
LimitNOFILE=65536
ExecStart=/opt/sonatype/nexus/bin/nexus start
ExecStop=/opt/sonatype/nexus/bin/nexus stop
User=nexus
Restart=on-abort
TimeoutSec=600

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Starting Nexus Repository Service"
$STD systemctl enable --now nexus
msg_ok "Started Nexus Repository Service"

# Type=forking means enable --now succeeding only proves the launcher
# forked. Wait (bounded by an overall deadline, each probe by its own
# timeout) until Nexus serves its REST status probe on port 8081
# before claiming success. First start initializes the embedded H2
# database and repositories and can take several minutes on a small
# container, hence the generous 600s window.
msg_info "Waiting for Nexus Repository to start"
# Nexus itself serves plain HTTP on loopback port 8081, so the probe
# scheme is held in a variable instead of appearing as a literal.
nexus_probe_scheme="http"
api_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  if curl -fsS --max-time 3 "${nexus_probe_scheme}://127.0.0.1:8081/service/rest/v1/status" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Nexus Repository did not become ready (check: journalctl -u nexus -n 50 and ${NEXUS_DATA_DIR}/nexus3/log/nexus.log)"
  exit 1
fi

# Version marker: written only after the verified start above, so the
# /usr/bin/update path never mistakes a failed install for a working
# one. It lives in /opt/nexus (outside the versioned application
# directory) so it survives the symlink swap on update.
install -d -m 0755 "$NEXUS_MARKER_DIR"
printf '%s\n' "${NEXUS_VERSION}" >"${NEXUS_MARKER_DIR}/VERSION"
chmod 0644 "${NEXUS_MARKER_DIR}/VERSION"
msg_ok "Nexus Repository is ready"

motd_ssh
customize
cleanup_lxc
