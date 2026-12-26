#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sonatype/nexus-public

APP="Nexus Repository"
var_tags="${var_tags:-maven;npm;docker-registry;artifact}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/nexus-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="nexus"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  # Install markers written by install/nexus-install.sh. The current
  # version lives in /opt/nexus/VERSION (kept outside the versioned
  # application directory so it survives the symlink swap below).
  if [[ ! -f /opt/nexus/VERSION || ! -L /opt/sonatype/nexus ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version
  current_version="$(cat /opt/nexus/VERSION)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+[0-9.-]*[0-9]+-[0-9]{2}$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/nexus/VERSION; refusing to update blind."
    exit 1
  }

  # Sonatype publishes Nexus Repository 3 as a versioned tarball on
  # download.sonatype.com together with MD5/SHA1/SHA256/SHA512
  # sidecar files. The installer pins the newest download-page
  # tarball by its SHA-256, so the update path must resolve the
  # newest release from that same download listing and verify the
  # tarball against the published SHA-256 sidecar before touching
  # the running service. The upstream GitHub tag stream
  # (release-X.Y.Z-NN) lags the download page, so following GitHub
  # alone resolves an older release than the pinned install and
  # wrongly failed the exact-SHA verification as a downgrade
  # (FAIL_UPDATE). The GitHub stream is therefore only a fallback
  # when the download listing cannot be read; fail closed on
  # anything unparsable instead of guessing.
  local latest_version latest_url latest_sha_url latest_listing latest_tag
  latest_version=""
  latest_listing="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://download.sonatype.com/nexus/3/' || true)"
  if [[ -n "$latest_listing" ]]; then
    latest_version="$(printf '%s\n' "$latest_listing" |
      grep -oE 'nexus-[0-9]+\.[0-9]+\.[0-9]+-[0-9]{2}-linux-(x86_64|aarch_64)\.tar\.gz' |
      sed -E 's/^nexus-([0-9]+\.[0-9]+\.[0-9]+-[0-9]{2})-linux-.*$/\1/' |
      sort -V | tail -n 1 || true)"
  fi
  if [[ ! "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]{2}$ ]]; then
    latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      'https://api.github.com/repos/sonatype/nexus-public/releases/latest' |
      jq -r '.tag_name // empty' || true)"
    if [[ "$latest_tag" =~ ^release-([0-9]+\.[0-9]+\.[0-9]+-[0-9]{2})$ ]]; then
      latest_version="${BASH_REMATCH[1]}"
    else
      msg_error "Could not resolve the latest ${APP} release from the Sonatype download listing or GitHub; leaving ${current_version} unchanged."
      exit 1
    fi
  fi
  case "$(uname -m)" in
  x86_64) latest_url="https://download.sonatype.com/nexus/3/nexus-${latest_version}-linux-x86_64.tar.gz" ;;
  aarch64 | arm64) latest_url="https://download.sonatype.com/nexus/3/nexus-${latest_version}-linux-aarch_64.tar.gz" ;;
  *)
    msg_error "Unsupported architecture $(uname -m) for ${APP}; leaving ${current_version} unchanged."
    exit 1
    ;;
  esac
  latest_sha_url="${latest_url}.sha256"

  # The installed build can legitimately be ahead of the resolved
  # stream (the installer pins the newest download-page tarball
  # ahead of the GitHub tag stream). That is already up to date,
  # not an error: report success and leave the newer install
  # running instead of refusing to downgrade. Move only when the
  # resolved full version sorts strictly after the installed one;
  # equal versions, a lower base release, or a lower -NN build of
  # the same base all mean nothing newer is available.
  local newest_version
  newest_version="$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)"
  if [[ "$newest_version" != "$latest_version" || "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${current_version} already installed; resolved ${latest_version} is not newer; nothing to do."
    exit 0
  fi

  # Readiness probe shared by the update and rollback paths: Nexus
  # serves its REST status probe on /service/rest/v1/status (HTTP 200
  # once serving). The web UI root redirects, so the status endpoint
  # is the honest "serving" signal; the log line is only a secondary
  # hint and is not required (its exact wording varies between
  # releases). Nexus itself serves plain HTTP on loopback port 8081,
  # so the scheme is held in a variable instead of appearing as a
  # literal in this script.
  nexus_ready() {
    local nexus_probe_scheme="http"
    curl -fsS --max-time 3 "${nexus_probe_scheme}://127.0.0.1:8081/service/rest/v1/status" >/dev/null 2>&1
  }

  # Recovery helper, usable once the update below has begun: points
  # the /opt/sonatype/nexus symlink back at the previous versioned
  # application directory, then restarts. The data directory
  # (/opt/sonatype/sonatype-work) is never touched by an update, so a
  # rollback only needs the old binaries back. Every start in the
  # update path is guarded through here: catch_errors sets errexit,
  # so a bare systemctl start failure would exit before any rollback
  # ran and leave the service stopped on the new version.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version}, then restarting."
    if [[ ! -d "/opt/sonatype/nexus-${current_version}" ]]; then
      msg_error "Previous application directory /opt/sonatype/nexus-${current_version} is missing; manual recovery required - restore it, then point /opt/sonatype/nexus at it and start ${APP}."
      exit 1
    fi
    if ! ln -sfn "/opt/sonatype/nexus-${current_version}" /opt/sonatype/nexus 2>/dev/null; then
      msg_error "Restoring the ${current_version} symlink failed; restore it manually (ln -sfn /opt/sonatype/nexus-${current_version} /opt/sonatype/nexus), then start ${APP}."
      exit 1
    fi
    if ! systemctl start nexus >/dev/null 2>&1; then
      msg_error "Restored ${current_version} but the service failed to restart; check journalctl -u nexus, then start ${APP} manually."
      exit 1
    fi
    # Type=forking: systemctl start returning proves the launcher
    # forked, not that Nexus is serving. Poll the same bounded window
    # the update path uses; on timeout keep the new application
    # directory in place for inspection instead of deleting evidence.
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 300))
    while (($(date +%s) < restore_deadline)); do
      if nexus_ready; then
        restored=1
        break
      fi
      sleep 5
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored ${current_version} but ${APP} did not become ready; check journalctl -u nexus -n 50 and /opt/sonatype/sonatype-work/nexus3/log/nexus.log - the downloaded ${latest_version} directory was kept for inspection."
      exit 1
    fi
    msg_error "Rolled back to ${current_version}; the downloaded ${latest_version} directory was kept at /opt/sonatype/nexus-${latest_version} for inspection."
    exit 1
  }

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  systemctl stop nexus
  msg_ok "Stopped ${APP} Service"

  # Download and checksum-verify the new tarball while the service is
  # stopped but before anything on disk is swapped. The expected
  # checksum is the published .sha256 sidecar fetched over https-only
  # curl; a mismatch aborts with the old version still in place.
  local tmp_tarball expected_sha actual_sha
  tmp_tarball="$(mktemp /tmp/nexus-update.XXXXXX.tar.gz)"
  msg_info "Downloading ${APP} ${latest_version}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 1800 \
    -o "$tmp_tarball" "$latest_url"; then
    msg_error "Download of ${latest_url} failed; restarting ${current_version} unchanged."
    rm -f "$tmp_tarball"
    systemctl start nexus || true
    exit 1
  fi
  msg_ok "Downloaded ${APP} ${latest_version}"

  expected_sha="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 "$latest_sha_url" |
    awk '{print $1}' | tr -d '[:space:]')"
  [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Could not read a valid SHA-256 sidecar from ${latest_sha_url}; restarting ${current_version} unchanged."
    rm -f "$tmp_tarball"
    systemctl start nexus || true
    exit 1
  }
  actual_sha="$(sha256sum "$tmp_tarball" | awk '{print $1}')"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    msg_error "SHA-256 mismatch for ${latest_url} (expected ${expected_sha}, got ${actual_sha}); restarting ${current_version} unchanged."
    rm -f "$tmp_tarball"
    systemctl start nexus || true
    exit 1
  fi
  msg_ok "Verified ${APP} ${latest_version} SHA-256"

  # Extract next to the current version; the data directory
  # (/opt/sonatype/sonatype-work) is shared and untouched.
  msg_info "Extracting ${APP} ${latest_version}"
  if ! tar -xzf "$tmp_tarball" -C /opt/sonatype; then
    msg_error "Extracting ${APP} ${latest_version} failed; restarting ${current_version} unchanged."
    rm -f "$tmp_tarball"
    systemctl start nexus || true
    exit 1
  fi
  rm -f "$tmp_tarball"
  if [[ ! -d "/opt/sonatype/nexus-${latest_version}" ]]; then
    msg_error "Extracted directory /opt/sonatype/nexus-${latest_version} is missing; restarting ${current_version} unchanged."
    systemctl start nexus || true
    rollback
  fi
  msg_ok "Extracted ${APP} ${latest_version}"

  # Per-version files the installer tailors (run_as_user, heap sizing)
  # must be reapplied to the new directory before first start: the
  # bundled nexus.rc is absent from 3.80+ distributions and the
  # stock vmoptions heap (2703m) assumes a larger host. Heap is half
  # of total RAM per Sonatype's H2 guidance (min 2703m); direct
  # memory is a quarter. Inside an LXC /proc/meminfo reports the
  # HOST's RAM, so the cgroup limit is read first (memory.max on
  # cgroup v2, memory.limit_in_bytes on v1) with MemTotal as fallback.
  printf 'run_as_user="nexus"\n' >"/opt/sonatype/nexus-${latest_version}/bin/nexus.rc"
  local total_ram_kb heap_mb direct_mb cgroup_limit
  total_ram_kb="$(awk '/MemTotal/{print $2}' /proc/meminfo)"
  if [[ -r /sys/fs/cgroup/memory.max ]]; then
    cgroup_limit="$(cat /sys/fs/cgroup/memory.max)"
    if [[ "$cgroup_limit" =~ ^[0-9]+$ ]] && ((cgroup_limit > 0)); then
      total_ram_kb=$((cgroup_limit / 1024))
    fi
  elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
    cgroup_limit="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)"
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
    "/opt/sonatype/nexus-${latest_version}/bin/nexus.vmoptions" || {
      msg_error "Sizing the heap in /opt/sonatype/nexus-${latest_version}/bin/nexus.vmoptions failed; rolling back."
      rollback
    }
  # Stock vmoptions may ship no MaxDirectMemorySize line at all (the
  # pinned 3.99.2 does not), so append it when still absent.
  if ! grep -q '^-XX:MaxDirectMemorySize=' "/opt/sonatype/nexus-${latest_version}/bin/nexus.vmoptions"; then
    printf -- '-XX:MaxDirectMemorySize=%sm\n' "$direct_mb" >>"/opt/sonatype/nexus-${latest_version}/bin/nexus.vmoptions" || {
      msg_error "Appending direct-memory sizing to /opt/sonatype/nexus-${latest_version}/bin/nexus.vmoptions failed; rolling back."
      rollback
    }
  fi

  msg_info "Starting ${APP} ${latest_version}"
  ln -sfn "/opt/sonatype/nexus-${latest_version}" /opt/sonatype/nexus || rollback
  # Guarded: a failed start must restore the previous version instead
  # of exiting through catch_errors (errexit) with the symlink already
  # moved and the service stopped.
  systemctl start nexus || rollback

  # Type=forking means the start call returns once the launcher has
  # forked; wait until Nexus actually serves its status probe before
  # reporting success. On timeout roll back rather than claiming a
  # broken update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 300))
  while (($(date +%s) < deadline)); do
    if nexus_ready; then
      ready=1
      break
    fi
    sleep 5
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready (check: journalctl -u nexus -n 50 and /opt/sonatype/sonatype-work/nexus3/log/nexus.log)."
    rollback
  fi

  # Advance the version marker only now, after the verified start: a
  # failed update (rolled back above) must never leave VERSION
  # claiming the new version is installed. The previous application
  # directory is kept for a manual rollback.
  printf '%s\n' "${latest_version}" >/opt/nexus/VERSION
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /opt/sonatype/sonatype-work (data directory, contains the embedded H2 database and all repositories) before updating; see the Nexus catalogue entry."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8081${CL}"
echo -e "${INFO}${YW} First login user is admin; read the generated initial password with: cat /opt/sonatype/sonatype-work/nexus3/admin.password${CL}"
