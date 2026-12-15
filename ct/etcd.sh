#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://etcd.io/

APP="etcd"
var_tags="${var_tags:-database;etcd;distributed-configuration}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/systemd/system/etcd.service ]]; then
    msg_error "[etcd] No Installation Found!"
    exit
  fi

  # Download, checksum-verify, and stage-extract the pinned release
  # (same versions and SHA256 sums as install/etcd-install.sh) BEFORE
  # stopping the service, so a failed transfer or verification leaves the
  # running etcd untouched. The data directory is never touched.
  local ETCD_VERSION="3.7.4"
  local ETCD_SHA256_AMD64="a0d47d07d081c12611fe69dc81a16ae8dd758401c0fe3a83d508823a1dac558e"
  local ETCD_SHA256_ARM64="3f5d12a3b4119141bd5bc80a0a895100d049d6c85a2c76b1bb767204a899024a"
  local ETCD_ARCH ETCD_SHA256 binary
  case "$(uname -m)" in
  x86_64)
    ETCD_ARCH="amd64"
    ETCD_SHA256="$ETCD_SHA256_AMD64"
    ;;
  aarch64)
    ETCD_ARCH="arm64"
    ETCD_SHA256="$ETCD_SHA256_ARM64"
    ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"; exit 1
    ;;
  esac

  local ETCD_TARBALL="etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}.tar.gz"
  local ETCD_TMP
  ETCD_TMP="$(mktemp -d)"
  msg_info "Downloading etcd ${ETCD_VERSION}"
  curl -fsSL -o "${ETCD_TMP}/${ETCD_TARBALL}" \
    "https://github.com/etcd-io/etcd/releases/download/v${ETCD_VERSION}/${ETCD_TARBALL}"
  if ! echo "${ETCD_SHA256}  ${ETCD_TMP}/${ETCD_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${ETCD_TARBALL}."
    rm -rf "$ETCD_TMP"
    exit 1
  fi

  # Extract into a staging directory and validate all three binaries
  # before replacing anything installed, so a failed extraction cannot
  # truncate the current executables in /opt/etcd.
  local ETCD_STAGED="${ETCD_TMP}/staged"
  mkdir -p "${ETCD_STAGED}"
  tar -xzf "${ETCD_TMP}/${ETCD_TARBALL}" -C "${ETCD_STAGED}" --strip-components=1 \
    "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcd" \
    "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcdctl" \
    "etcd-v${ETCD_VERSION}-linux-${ETCD_ARCH}/etcdutl"
  for binary in etcd etcdctl etcdutl; do
    if [[ ! -x "${ETCD_STAGED}/${binary}" ]]; then
      msg_error "Staged etcd binary missing or not executable: ${binary}"
      rm -rf "$ETCD_TMP"
      exit 1
    fi
  done

  # Keep the previous binaries until the new ones activate, and stage
  # the replacements next to the installed ones BEFORE stopping the
  # service: a copy/write failure during preparation then leaves the
  # running etcd untouched instead of stopped with a mixed set of
  # binaries. Once stopped, every swap step is guarded and rolls back
  # on failure - catch_errors would otherwise exit before any restart,
  # leaving etcd stopped.
  local ETCD_PREVIOUS="${ETCD_TMP}/previous"
  mkdir -p "${ETCD_PREVIOUS}"
  for binary in etcd etcdctl etcdutl; do
    if [[ -f "/opt/etcd/${binary}" ]]; then
      if ! cp -a "/opt/etcd/${binary}" "${ETCD_PREVIOUS}/${binary}"; then
        msg_error "Failed to back up the previous ${binary} binary; aborting update, service left running."
        rm -rf "$ETCD_TMP"
        exit 1
      fi
    fi
  done
  for binary in etcd etcdctl etcdutl; do
    rm -f "/opt/etcd/.${binary}.new"
    if ! install -m 0755 "${ETCD_STAGED}/${binary}" "/opt/etcd/.${binary}.new"; then
      msg_error "Failed to stage the new ${binary} binary; aborting update, service left running."
      rm -f /opt/etcd/.etcd.new /opt/etcd/.etcdctl.new /opt/etcd/.etcdutl.new
      rm -rf "$ETCD_TMP"
      exit 1
    fi
  done

  # Rollback for the stopped phase: restore whichever previous binaries
  # were saved, drop any staged leftovers, restart the previous version,
  # and exit non-zero. A failed restore write is tracked for all three
  # binaries: the saved copies are then retained in ETCD_TMP (the
  # recovery location is reported) instead of being deleted by cleanup,
  # and the service is left stopped rather than restarted on an
  # unrestored replacement while claiming it was restored.
  rollback_etcd_update() {
    local rb_binary
    local restore_failed=0
    # Stop the replacement first: it may be running (started, then failed
    # the readiness probe). Overwriting its binaries underneath it does
    # not apply, and Restart=on-failure could relaunch it - restoring the
    # previous binaries only takes effect (and stops the retry loop)
    # once the replacement is stopped.
    systemctl stop etcd 2>/dev/null || true
    for rb_binary in etcd etcdctl etcdutl; do
      if [[ -f "${ETCD_PREVIOUS}/${rb_binary}" ]]; then
        if ! install -m 0755 "${ETCD_PREVIOUS}/${rb_binary}" "/opt/etcd/.${rb_binary}.new" ||
          ! mv -f "/opt/etcd/.${rb_binary}.new" "/opt/etcd/${rb_binary}"; then
          restore_failed=1
        fi
      fi
    done
    rm -f /opt/etcd/.etcd.new /opt/etcd/.etcdctl.new /opt/etcd/.etcdutl.new
    if [[ $restore_failed -ne 0 ]]; then
      msg_error "etcd update failed and restoring the previous binaries FAILED; the saved previous binaries are retained at ${ETCD_PREVIOUS} (in ${ETCD_TMP}) for manual recovery - fix the cause (for example free disk space), restore them into /opt/etcd, then start etcd. The service was left stopped."
      exit 1
    fi
    rm -rf "$ETCD_TMP"
    systemctl start etcd || msg_warn "Failed to restart the previous etcd version; check: journalctl -u etcd"
    msg_error "etcd update failed; previous binaries restored where saved and service restart attempted (check: journalctl -u etcd)"
    exit 1
  }

  msg_info "Stopping etcd Service"
  systemctl stop etcd
  msg_ok "Stopped etcd Service"

  for binary in etcd etcdctl etcdutl; do
    if ! mv -f "/opt/etcd/.${binary}.new" "/opt/etcd/${binary}"; then
      msg_error "Failed to install the new ${binary} binary."
      rollback_etcd_update
    fi
  done
  msg_ok "Updated etcd to ${ETCD_VERSION}"

  msg_info "Starting etcd Service"
  if ! systemctl start etcd; then
    msg_error "Failed to start etcd ${ETCD_VERSION}; restoring previous binaries."
    rollback_etcd_update
  fi

  # Type=simple: `systemctl start` can succeed before etcd runs or
  # finishes initializing, so verify readiness with a bounded health
  # probe before deleting the previous binaries. If the replacement
  # exits during initialization, roll back instead of reporting
  # success with no way back (Restart=on-failure does not restore the
  # previous binaries).
  local ETCD_UPDATE_HEALTHY=""
  local ETCD_UPDATE_CODE=""
  local ETCD_UPDATE_DEADLINE=$((SECONDS + 30))
  local ETCD_UPDATE_LEFT ETCD_UPDATE_MAX_TIME
  while ((SECONDS < ETCD_UPDATE_DEADLINE)); do
    ETCD_UPDATE_LEFT=$((ETCD_UPDATE_DEADLINE - SECONDS))
    if ((ETCD_UPDATE_LEFT <= 0)); then
      break
    fi
    ETCD_UPDATE_MAX_TIME="${ETCD_UPDATE_LEFT}"
    if ((ETCD_UPDATE_MAX_TIME > 5)); then
      ETCD_UPDATE_MAX_TIME=5
    fi
    # The client listener may be TLS-only (the catalog tells operators to
    # enable TLS before wider exposure): a plain-HTTP probe could never
    # pass there and would roll back a healthy replacement on every
    # retry. Accept the HTTPS health endpoint too (verification skipped:
    # the operator's CA is unknown to the container), and failing that,
    # an authentication rejection (401/403 when client certificates are
    # required) as proof the replacement initialized its listener. An
    # explicit 503 is etcd reporting UNHEALTHY (no leader / failed range
    # read), so it must never count as readiness; 000 means no response
    # was received at all.
    if curl -fsS --connect-timeout 2 --max-time "${ETCD_UPDATE_MAX_TIME}" "http://127.0.0.1:2379/health" >/dev/null 2>&1 ||
      curl -fsS --insecure --connect-timeout 2 --max-time "${ETCD_UPDATE_MAX_TIME}" "https://127.0.0.1:2379/health" >/dev/null 2>&1; then
      ETCD_UPDATE_HEALTHY="yes"
      break
    fi
    ETCD_UPDATE_CODE=$(curl -s --insecure --connect-timeout 2 --max-time "${ETCD_UPDATE_MAX_TIME}" -o /dev/null -w '%{http_code}' "https://127.0.0.1:2379/health" 2>/dev/null) || true
    if [[ "${ETCD_UPDATE_CODE}" == "401" || "${ETCD_UPDATE_CODE}" == "403" ]]; then
      ETCD_UPDATE_HEALTHY="yes"
      break
    fi
    ETCD_UPDATE_LEFT=$((ETCD_UPDATE_DEADLINE - SECONDS))
    if ((ETCD_UPDATE_LEFT > 1)); then
      ETCD_UPDATE_LEFT=1
    fi
    if ((ETCD_UPDATE_LEFT > 0)); then
      sleep "${ETCD_UPDATE_LEFT}"
    fi
  done
  if [[ -z "$ETCD_UPDATE_HEALTHY" ]]; then
    msg_error "etcd ${ETCD_VERSION} did not become healthy within 30 seconds; restoring previous binaries."
    rollback_etcd_update
  fi

  rm -rf "$ETCD_TMP"
  msg_ok "Started etcd Service"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}etcd client endpoint (no authentication or TLS by default):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:2379${CL}"
echo -e "${INFO}${YW}Keep ports 2379/2380 on a trusted network only. Enable auth and TLS before exposing etcd beyond your LAN.${CL}"
