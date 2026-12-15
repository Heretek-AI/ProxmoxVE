#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://imgproxy.net

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  bash \
  ca-certificates \
  curl \
  fontconfig-config \
  fonts-dejavu-core \
  libstdc++6 \
  media-types \
  patchelf
msg_ok "Installed Dependencies"

# imgproxy-deploy downloads the three pinned GHCR image layers that make
# up the upstream installation (the imgproxy binary, its bundled libvips
# libraries, and the NOTICE file), verifies every layer blob against its
# pinned SHA-256 and the whole image manifest against its pinned digest,
# then builds the same /opt/imgproxy layout upstream's own
# imgproxy-build-package script produces from that image (taken from the
# imgproxy source tree, docker/imgproxy-build-package): the binary moves
# to libexec/, bundled libraries get an $ORIGIN rpath, and a small launch
# script in bin/ sources the operator configuration. The bundle is staged
# next to the live one and swapped in with renames, so an interrupted
# deploy never leaves a half-written installation behind; the previous
# bundle is kept at /opt/imgproxy.previous for the caller to roll back
# to. Operator configuration lives in /etc/imgproxy.rc, which is the
# stable source of configuration across bundle swaps: the default
# symlink into the bundle is migrated to a regular file (attributes
# preserved) by the first deploy that sees it, and an operator-managed
# regular file is never replaced.
cat <<'DEPLOY_EOF' >/usr/local/bin/imgproxy-deploy
#!/usr/bin/env bash
# Usage: imgproxy-deploy <version> <amd64-manifest-sha256> <arm64-manifest-sha256> \
#          <amd64-binary-layer> <amd64-lib-layer> <arm64-binary-layer> <arm64-lib-layer> \
#          <amd64-notice-layer> <arm64-notice-layer>
set -euo pipefail

IMGPROXY_VERSION="${1:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_MANIFEST_AMD64="${2:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_MANIFEST_ARM64="${3:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_BINARY_LAYER_AMD64="${4:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_LIB_LAYER_AMD64="${5:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_BINARY_LAYER_ARM64="${6:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_LIB_LAYER_ARM64="${7:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_NOTICE_LAYER_AMD64="${8:?usage: imgproxy-deploy <version> <digests...>}"
IMGPROXY_NOTICE_LAYER_ARM64="${9:?usage: imgproxy-deploy <version> <digests...>}"

# The version is interpolated into the registry paths below; refuse
# anything that is not a plain upstream release tag before it is used.
if [[ ! "$IMGPROXY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Refusing to deploy imgproxy version with unexpected shape: $IMGPROXY_VERSION" >&2
  exit 1
fi
for digest in "$IMGPROXY_MANIFEST_AMD64" "$IMGPROXY_MANIFEST_ARM64" \
  "$IMGPROXY_BINARY_LAYER_AMD64" "$IMGPROXY_LIB_LAYER_AMD64" \
  "$IMGPROXY_BINARY_LAYER_ARM64" "$IMGPROXY_LIB_LAYER_ARM64" \
  "$IMGPROXY_NOTICE_LAYER_AMD64" "$IMGPROXY_NOTICE_LAYER_ARM64"; do
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "Refusing to deploy with malformed image digest: $digest" >&2
    exit 1
  fi
done

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64)
  IMGPROXY_MANIFEST="$IMGPROXY_MANIFEST_AMD64"
  IMGPROXY_BINARY_LAYER="$IMGPROXY_BINARY_LAYER_AMD64"
  IMGPROXY_LIB_LAYER="$IMGPROXY_LIB_LAYER_AMD64"
  IMGPROXY_NOTICE_LAYER="$IMGPROXY_NOTICE_LAYER_AMD64"
  ;;
arm64 | aarch64)
  IMGPROXY_MANIFEST="$IMGPROXY_MANIFEST_ARM64"
  IMGPROXY_BINARY_LAYER="$IMGPROXY_BINARY_LAYER_ARM64"
  IMGPROXY_LIB_LAYER="$IMGPROXY_LIB_LAYER_ARM64"
  IMGPROXY_NOTICE_LAYER="$IMGPROXY_NOTICE_LAYER_ARM64"
  ;;
*)
  echo "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)" >&2
  exit 1
  ;;
esac

# Serialize deploys when invoked standalone. The update caller
# (ct/imgproxy.sh) holds this lock on FD 9 across deploy, health check,
# rollback, and backup removal and exports IMGPROXY_UPDATE_LOCKED=1;
# a lock taken only here would be released before the caller finishes
# health checking, letting a concurrent update replace the rollback
# bundle mid-check.
if [[ -z "${IMGPROXY_UPDATE_LOCKED:-}" ]]; then
  if ! command -v flock >/dev/null 2>&1; then
    echo "flock (util-linux) is required to serialize imgproxy deploys" >&2
    exit 1
  fi
  if ! mkdir -p /run/lock; then
    echo "Could not create /run/lock for the imgproxy update lock" >&2
    exit 1
  fi
  exec 9>/run/lock/imgproxy-update.lock
  if ! flock -n 9; then
    echo "Another imgproxy update is already running; refusing to deploy concurrently" >&2
    exit 1
  fi
fi

IMGPROXY_ROOT="/opt/imgproxy"
IMGPROXY_PREVIOUS="/opt/imgproxy.previous"
IMGPROXY_STAGING="$(mktemp -d /opt/.imgproxy-deploy.XXXXXX)"
IMGPROXY_TMP="$(mktemp -d)"

# Rollback on failure: anything failing before the swap leaves the live
# installation untouched (cleanup only). Once the swap has started, the
# previous bundle is restored into place and the service restarted, so a
# failed deploy can never leave the container with no imgproxy at all.
# The EXIT trap also removes this invocation's temporary directories,
# which hold the downloaded blobs.
IMGPROXY_SWAPPED=0
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 && "${IMGPROXY_SWAPPED}" -eq 1 ]]; then
    if [[ -d "${IMGPROXY_PREVIOUS}" ]]; then
      rm -rf "${IMGPROXY_ROOT}.failed.$$"
      IMGPROXY_RESTORED=0
      if [[ -e "${IMGPROXY_ROOT}" || -L "${IMGPROXY_ROOT}" ]]; then
        # A candidate is present: move it aside first, then restore the
        # previous bundle into the live path.
        if mv "${IMGPROXY_ROOT}" "${IMGPROXY_ROOT}.failed.$$" 2>/dev/null && \
          mv "${IMGPROXY_PREVIOUS}" "${IMGPROXY_ROOT}" 2>/dev/null; then
          IMGPROXY_RESTORED=1
          rm -rf "${IMGPROXY_ROOT}.failed.$$"
        fi
      else
        # No live path (the stage rename itself failed): restore the
        # previous bundle directly instead of trying to move an absent
        # candidate.
        if mv "${IMGPROXY_PREVIOUS}" "${IMGPROXY_ROOT}" 2>/dev/null; then
          IMGPROXY_RESTORED=1
        fi
      fi
      if [[ "${IMGPROXY_RESTORED}" -ne 1 ]]; then
        echo "Failed to restore the previous imgproxy installation; ${IMGPROXY_PREVIOUS} was kept." >&2
      fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start imgproxy 2>/dev/null || true
    fi
  fi
  rm -rf "${IMGPROXY_STAGING}" "${IMGPROXY_TMP}" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

# Fetch one pinned blob from GHCR and verify it against its digest.
# The registry is reached over HTTPS only; a redirect to a non-HTTPS
# location is refused.
deploy_fetch_blob() {
  local digest="$1" destination="$2"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    -H "Authorization: Bearer ${IMGPROXY_TOKEN}" \
    "https://ghcr.io/v2/imgproxy/imgproxy/blobs/${digest}" -o "${destination}"
  echo "${digest#sha256:}  ${destination}" | sha256sum -c --quiet -
}

echo "Resolving imgproxy v${IMGPROXY_VERSION} image manifest"
IMGPROXY_TOKEN="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --connect-timeout 10 --max-time 30 \
  "https://ghcr.io/token?service=ghcr.io&scope=repository:imgproxy/imgproxy:pull" |
  sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
if [[ -z "${IMGPROXY_TOKEN}" ]]; then
  echo "Failed to obtain a GHCR pull token; refusing to deploy" >&2
  exit 1
fi

# The manifest digest pins the whole image: whichever arch manifest the
# registry returns, its bytes must hash to the pinned digest for that
# architecture before any layer is trusted.
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --connect-timeout 10 --max-time 60 \
  -H "Authorization: Bearer ${IMGPROXY_TOKEN}" \
  -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/imgproxy/imgproxy/manifests/${IMGPROXY_MANIFEST}" \
  -o "${IMGPROXY_TMP}/manifest.json"
echo "${IMGPROXY_MANIFEST#sha256:}  ${IMGPROXY_TMP}/manifest.json" | sha256sum -c --quiet - || {
  echo "SHA-256 mismatch for the imgproxy image manifest; refusing to deploy" >&2
  exit 1
}

echo "Downloading imgproxy v${IMGPROXY_VERSION} layers"
deploy_fetch_blob "${IMGPROXY_BINARY_LAYER}" "${IMGPROXY_TMP}/binary.tar.gz"
deploy_fetch_blob "${IMGPROXY_LIB_LAYER}" "${IMGPROXY_TMP}/lib.tar.gz"
deploy_fetch_blob "${IMGPROXY_NOTICE_LAYER}" "${IMGPROXY_TMP}/notice.tar.gz"

# Extract only the pinned paths, into the staging tree. tar refuses
# absolute paths and parent-directory escapes by default.
IMGPROXY_STAGE="${IMGPROXY_STAGING}/opt-imgproxy"
mkdir -p "${IMGPROXY_STAGE}/bin" "${IMGPROXY_STAGE}/libexec" \
  "${IMGPROXY_STAGE}/lib" "${IMGPROXY_STAGE}/etc" "${IMGPROXY_STAGE}/share/doc"
tar -xzf "${IMGPROXY_TMP}/binary.tar.gz" -C "${IMGPROXY_STAGING}" opt/imgproxy/bin/imgproxy
tar -xzf "${IMGPROXY_TMP}/lib.tar.gz" -C "${IMGPROXY_STAGING}" opt/imgproxy/lib
if tar -tzf "${IMGPROXY_TMP}/notice.tar.gz" opt/imgproxy/share/doc/NOTICE >/dev/null 2>&1; then
  tar -xzf "${IMGPROXY_TMP}/notice.tar.gz" -C "${IMGPROXY_STAGING}" opt/imgproxy/share/doc/NOTICE
fi
[[ -x "${IMGPROXY_STAGING}/opt/imgproxy/bin/imgproxy" ]] || {
  echo "imgproxy binary missing in the binary layer" >&2
  exit 1
}
[[ -e "${IMGPROXY_STAGING}/opt/imgproxy/lib/libvips.so.42" ]] || {
  echo "bundled libvips libraries missing in the lib layer" >&2
  exit 1
}

# Assemble the upstream package layout inside the staging tree: binary in
# libexec/, libraries beside it, launch script in bin/ (the layout
# imgproxy-build-package produces). RPATHs are made relative ($ORIGIN)
# exactly as upstream's build script patches them, so the bundle works
# wherever it is extracted.
mv "${IMGPROXY_STAGING}/opt/imgproxy/bin/imgproxy" "${IMGPROXY_STAGE}/libexec/imgproxy"
if [[ -e "${IMGPROXY_STAGING}/opt/imgproxy/share/doc/NOTICE" ]]; then
  mv "${IMGPROXY_STAGING}/opt/imgproxy/share/doc/NOTICE" "${IMGPROXY_STAGE}/share/doc/NOTICE"
fi
rm -rf "${IMGPROXY_STAGING}/opt/imgproxy/bin" "${IMGPROXY_STAGING}/opt/imgproxy/share"
cp -a "${IMGPROXY_STAGING}/opt/imgproxy/lib/." "${IMGPROXY_STAGE}/lib/"
patchelf --set-rpath '$ORIGIN/../lib' "${IMGPROXY_STAGE}/libexec/imgproxy"
# Checked loop (not find -exec ... \;): GNU find does not propagate a
# failed child's exit status, which would let a failed patchelf pass
# set -e. pipefail propagates the loop's failure instead.
find "${IMGPROXY_STAGE}/lib" -type f -regex '.*/[^/]*\.so\(\.[^/]*\)?' -print0 |
while IFS= read -r -d '' IMGPROXY_LIB; do
  patchelf --set-rpath '$ORIGIN' "$IMGPROXY_LIB"
done

# Launch script, modelled on the one imgproxy-build-package generates:
# it sources the bundled default configuration and then the operator
# configuration it symlinks to, and execs the real binary. The bundled
# copy is a template only; it is (re)created outside the live bundle
# below so operator edits survive updates.
cat <<'LAUNCH_EOF' >"${IMGPROXY_STAGE}/bin/imgproxy"
#!/usr/bin/env bash
set -e

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")

IMGPROXY_RC=$(readlink -f "$SCRIPT_DIR/../etc/imgproxy.rc")
if [ -f "$IMGPROXY_RC" ]; then
  source "$IMGPROXY_RC"
fi

if [ -f "/etc/imgproxy.rc" ] && [ "$(readlink -f "/etc/imgproxy.rc")" != "$IMGPROXY_RC" ]; then
  source "/etc/imgproxy.rc"
fi

IMGPROXY_BIN=$(readlink -f "$SCRIPT_DIR/../libexec/imgproxy")
exec "$IMGPROXY_BIN" "$@"
LAUNCH_EOF
chmod +x "${IMGPROXY_STAGE}/bin/imgproxy"

# Operator configuration source: /etc/imgproxy.rc when it is a regular
# file (the stable, migrated source), else the live bundle copy. Copied
# with -aL: dereferenced (a preserved symlink would point the staged
# file back at the live path after the swap) while preserving the
# source's ownership and permissions, so a root:imgproxy mode-0640
# config stays readable by the service user in the new bundle.
IMGPROXY_RC_SOURCE=""
if [[ -f /etc/imgproxy.rc && ! -L /etc/imgproxy.rc ]]; then
  IMGPROXY_RC_SOURCE="/etc/imgproxy.rc"
elif [[ -f "${IMGPROXY_ROOT}/etc/imgproxy.rc" ]]; then
  IMGPROXY_RC_SOURCE="${IMGPROXY_ROOT}/etc/imgproxy.rc"
elif [[ -f /etc/imgproxy.rc ]]; then
  IMGPROXY_RC_SOURCE="/etc/imgproxy.rc"
fi
if [[ -n "${IMGPROXY_RC_SOURCE}" ]]; then
  cp -aL "${IMGPROXY_RC_SOURCE}" "${IMGPROXY_STAGE}/etc/imgproxy.rc"
else
  cat <<'RC_EOF' >"${IMGPROXY_STAGE}/etc/imgproxy.rc"
#!/usr/bin/env bash

set -e

# IMGPROXY CONFIGURATION FILE
# ===========================
#
# This file is sourced by the imgproxy launch script.
# You can use it to set environment variables for imgproxy using `export`:
#
#   export IMGPROXY_MAX_SRC_RESOLUTION=99
#
# See https://docs.imgproxy.net/configuration/options for more information
#

RC_EOF
fi

# The staged binary must actually run before anything is swapped.
"${IMGPROXY_STAGE}/bin/imgproxy" version >/dev/null || {
  echo "Staged imgproxy binary failed its version check; refusing to deploy" >&2
  exit 1
}

# Swap the staged bundle into place. The live bundle (if any) becomes
# /opt/imgproxy.previous first; renames are atomic on the same
# filesystem, and the EXIT trap restores the previous bundle if any of
# this fails.
IMGPROXY_SWAPPED=1
rm -rf "${IMGPROXY_PREVIOUS}"
if [[ -e "${IMGPROXY_ROOT}" ]]; then
  mv "${IMGPROXY_ROOT}" "${IMGPROXY_PREVIOUS}"
fi
mv "${IMGPROXY_STAGE}" "${IMGPROXY_ROOT}"
ln -sfn "${IMGPROXY_ROOT}/bin/imgproxy" /usr/local/bin/imgproxy

# Operator configuration entry point. /etc/imgproxy.rc is the stable
# source of configuration: migrate the default symlink into the bundle
# to a regular file (attributes preserved, so an edit made through the
# symlink survives the swap), but never replace an operator-managed
# regular file or a custom symlink. Migration failure is non-fatal:
# the symlink keeps working against the new bundle meanwhile.
if [[ -L /etc/imgproxy.rc ]]; then
  IMGPROXY_RC_TARGET="$(readlink -f /etc/imgproxy.rc 2>/dev/null || true)"
  case "${IMGPROXY_RC_TARGET}" in
  "${IMGPROXY_ROOT}/"*)
    if [[ -f "${IMGPROXY_ROOT}/etc/imgproxy.rc" ]]; then
      if cp -aL "${IMGPROXY_ROOT}/etc/imgproxy.rc" "/etc/.imgproxy.rc.migrated.$$" 2>/dev/null &&
        mv "/etc/.imgproxy.rc.migrated.$$" /etc/imgproxy.rc 2>/dev/null; then
        :
      else
        rm -f "/etc/.imgproxy.rc.migrated.$$"
      fi
    fi
    ;;
  esac
elif [[ ! -e /etc/imgproxy.rc ]]; then
  ln -s "${IMGPROXY_ROOT}/etc/imgproxy.rc" /etc/imgproxy.rc
fi

# Success path: the previous bundle is a rollback copy for the caller,
# not debris, so it stays until the caller decides. The final status
# message is best-effort after commit: a failure to write it must not
# turn a successful deploy into a reported failure.
IMGPROXY_SWAPPED=0
echo "${IMGPROXY_VERSION} deployed to ${IMGPROXY_ROOT}" || true
DEPLOY_EOF
chmod +x /usr/local/bin/imgproxy-deploy

# imgproxy does not publish downloadable release archives or packages;
# its only official distribution is the GHCR container image (latest
# release v4.0.27, published 2026-12-09). The installer therefore
# deploys that image's pinned amd64/arm64 manifests and layers, whose
# SHA-256 digests are pinned here. Image digests for v4.0.27:
#   amd64 manifest sha256:8d71f0d4938bd8746361cedf0651376d5421686082336a167f4107da359be401
#   arm64 manifest sha256:24049d7b9b9726f2a8db9f17ac06c1acceb51a77676811b8ff4826c97347c117
#   binary layer:    amd64 e8b46956…  arm64 23d2ce8f…
#   lib layer:       amd64 3e3a0a5c…  arm64 88c78b29…
#   NOTICE layer:    amd64 c5e6fc89…  arm64 dcd2d52b…
IMGPROXY_VERSION="4.0.27"
IMGPROXY_MANIFEST_AMD64="sha256:8d71f0d4938bd8746361cedf0651376d5421686082336a167f4107da359be401"
IMGPROXY_MANIFEST_ARM64="sha256:24049d7b9b9726f2a8db9f17ac06c1acceb51a77676811b8ff4826c97347c117"
IMGPROXY_BINARY_LAYER_AMD64="sha256:e8b46956cfbc959a6af58822129b5ed794ea306bad5a9635efdf922cf1b087bc"
IMGPROXY_LIB_LAYER_AMD64="sha256:3e3a0a5c840a91df31b51541945e123d82a2a76fd84a1ed57a3bdc537777d473"
IMGPROXY_BINARY_LAYER_ARM64="sha256:23d2ce8ff12b84086a080009a59c32e298dd747ed525e1f78ea7e575be75650d"
IMGPROXY_LIB_LAYER_ARM64="sha256:88c78b296de7f6380e9d256f6ef40132abec1f1013191775bfafbda866ab2795"
IMGPROXY_NOTICE_LAYER_AMD64="sha256:c5e6fc89dfde8ddb291891529baaf71cf67bf00df3c52575fb079d2fbe212f4a"
IMGPROXY_NOTICE_LAYER_ARM64="sha256:dcd2d52bf784ece5ad5fc5cb23dd3d7a055b418c43060b0a11ae66981d072438"

msg_info "Installing imgproxy ${IMGPROXY_VERSION}"
$STD /usr/local/bin/imgproxy-deploy "$IMGPROXY_VERSION" \
  "$IMGPROXY_MANIFEST_AMD64" "$IMGPROXY_MANIFEST_ARM64" \
  "$IMGPROXY_BINARY_LAYER_AMD64" "$IMGPROXY_LIB_LAYER_AMD64" \
  "$IMGPROXY_BINARY_LAYER_ARM64" "$IMGPROXY_LIB_LAYER_ARM64" \
  "$IMGPROXY_NOTICE_LAYER_AMD64" "$IMGPROXY_NOTICE_LAYER_ARM64"
msg_ok "Installed imgproxy ${IMGPROXY_VERSION}"

msg_info "Creating imgproxy User"
if ! id imgproxy >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin imgproxy
fi
msg_ok "Created imgproxy User"

msg_info "Creating imgproxy Service"
cat <<'EOF' >/etc/systemd/system/imgproxy.service
[Unit]
Description=imgproxy image processing server
Documentation=https://docs.imgproxy.net/configuration/options
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=imgproxy
Group=imgproxy
Environment=IMGPROXY_BIND=:8080
Environment=VIPS_WARNING=0
Environment=FONTCONFIG_PATH=/etc/fonts
Environment=HOME=/var/cache/imgproxy
Environment=XDG_CACHE_HOME=/var/cache/imgproxy
ExecStart=/opt/imgproxy/bin/imgproxy
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/cache/imgproxy /var/cache/fontconfig

[Install]
WantedBy=multi-user.target
EOF
mkdir -p /var/cache/imgproxy /var/cache/fontconfig
chown imgproxy:imgproxy /var/cache/imgproxy /var/cache/fontconfig
chmod 750 /var/cache/imgproxy
$STD systemctl daemon-reload
$STD systemctl enable -q --now imgproxy
msg_ok "Created imgproxy Service"

# True when the configured bind port is listened on by
# imgproxy.service's own main process, so a foreign listener answering
# /health cannot satisfy the readiness probe.
imgproxy_service_owns_bind() {
  local bind="$1" port="" port_hex="" main_pid="" inode="" fd="" target="" proto=""
  port="${bind##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  printf -v port_hex '%04X' "$port"
  main_pid="$(systemctl show -p MainPID --value imgproxy 2>/dev/null || true)"
  [[ "$main_pid" =~ ^[0-9]+$ && "$main_pid" != "0" ]] || return 1
  [[ -d "/proc/$main_pid/fd" ]] || return 1
  for proto in tcp tcp6; do
    [[ -r "/proc/net/$proto" ]] || continue
    while IFS= read -r inode; do
      [[ -n "$inode" ]] || continue
      for fd in "/proc/$main_pid/fd"/*; do
        target="$(readlink "$fd" 2>/dev/null || true)"
        if [[ "$target" == "socket:[$inode]" ]]; then
          return 0
        fi
      done
    done < <(awk -v p=":$port_hex" '$4 == "0A" && $2 ~ p "$" {print $10}' "/proc/net/$proto")
  done
  return 1
}

msg_info "Waiting for imgproxy to become healthy"
IMGPROXY_HEALTHY=""
IMGPROXY_HEALTH_DEADLINE=$((SECONDS + 30))
while ((SECONDS < IMGPROXY_HEALTH_DEADLINE)); do
  IMGPROXY_TIME_LEFT=$((IMGPROXY_HEALTH_DEADLINE - SECONDS))
  if ((IMGPROXY_TIME_LEFT <= 0)); then
    break
  fi
  IMGPROXY_CURL_MAX_TIME="${IMGPROXY_TIME_LEFT}"
  if ((IMGPROXY_CURL_MAX_TIME > 5)); then
    IMGPROXY_CURL_MAX_TIME=5
  fi
  if IMGPROXY_BIND=:8080 timeout --signal=TERM "${IMGPROXY_CURL_MAX_TIME}s" /opt/imgproxy/bin/imgproxy health >/dev/null 2>&1 &&
    imgproxy_service_owns_bind ":8080"; then
    IMGPROXY_HEALTHY="yes"
    break
  fi
  IMGPROXY_TIME_LEFT=$((IMGPROXY_HEALTH_DEADLINE - SECONDS))
  if ((IMGPROXY_TIME_LEFT > 1)); then
    IMGPROXY_TIME_LEFT=1
  fi
  if ((IMGPROXY_TIME_LEFT > 0)); then
    sleep "${IMGPROXY_TIME_LEFT}"
  fi
done
if [[ -n "$IMGPROXY_HEALTHY" ]]; then
  msg_ok "imgproxy is healthy (http://127.0.0.1:8080/health)"
else
  msg_error "imgproxy did not become healthy within 30 seconds. Check: journalctl -u imgproxy"
  exit 1
fi

motd_ssh
customize
cleanup_lxc
