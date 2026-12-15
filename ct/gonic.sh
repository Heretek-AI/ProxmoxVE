#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sentriz/gonic

APP="Gonic"
var_tags="${var_tags:-music;subsonic}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/gonic ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Resolve the architecture before touching the service: an unsupported
  # arch must fail with the running Gonic left alone.
  case "$(uname -m)" in
  x86_64 | amd64) GONIC_ARCH="amd64" ;;
  aarch64 | arm64) GONIC_ARCH="arm64" ;;
  i386 | i486 | i586 | i686) GONIC_ARCH="386" ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    exit 1
    ;;
  esac

  if check_for_gh_release "gonic" "sentriz/gonic"; then
    local version_file="${HOME:-/root}/.gonic"
    local previous_version="" had_previous_version=0 new_version=""
    if [[ -f "$version_file" ]]; then
      had_previous_version=1
      previous_version=$(<"$version_file")
    fi

    # Stage and validate the replacement binary while the current service
    # keeps running. The singlefile helper downloads straight into its
    # target directory, so deploying it directly over /usr/local/bin/gonic
    # would leave Gonic stopped (and the old binary truncated) when the
    # download fails.
    local stage_dir
    stage_dir=$(mktemp -d /usr/local/bin/.gonic-update.XXXXXX)

    local deploy_rc=0
    fetch_and_deploy_gh_release "gonic" "sentriz/gonic" "singlefile" "latest" "$stage_dir" "gonic-linux-${GONIC_ARCH}-v*" || deploy_rc=$?

    # The staged deploy recorded the new version; capture it and roll
    # the marker back to the previous version immediately, before any
    # validation below can exit the script. Otherwise a failed staged
    # check would leave the marker at the new release with the old
    # binary installed, and the next run would skip the update forever
    # instead of retrying it. The marker only advances again once the
    # swap, service start and readiness check have all succeeded.
    if [[ -f "$version_file" ]]; then
      new_version=$(<"$version_file")
    fi
    if [[ $had_previous_version -eq 1 ]]; then
      printf '%s\n' "$previous_version" >"$version_file"
    else
      rm -f "$version_file"
    fi

    if [[ $deploy_rc -ne 0 || ! -x "${stage_dir}/gonic" ]]; then
      msg_error "Download or deployment failed - check network connectivity and GitHub API availability; the running ${APP} was not stopped or changed"
      rm -rf "$stage_dir"
      exit 250
    fi
    if ! "${stage_dir}/gonic" --help >/dev/null 2>&1; then
      msg_error "Downloaded ${APP} binary failed validation; the existing installation was left untouched"
      rm -rf "$stage_dir"
      exit 250
    fi

    # Stage the backup copy and the replacement binary BEFORE stopping
    # the service: a failed copy (e.g. ENOSPC) must exit while Gonic is
    # still running, not leave it stopped. Only the atomic mv runs after
    # the stop.
    cp -a /usr/local/bin/gonic "${stage_dir}/gonic.previous"
    cp "${stage_dir}/gonic" /usr/local/bin/.gonic.new
    chmod 0755 /usr/local/bin/.gonic.new

    msg_info "Stopping Service"
    if ! systemctl stop gonic; then
      msg_error "Failed to stop the ${APP} service; the existing installation was left untouched"
      rm -rf "$stage_dir"
      rm -f /usr/local/bin/.gonic.new
      exit 250
    fi
    msg_ok "Stopped Service"

    mv -f /usr/local/bin/.gonic.new /usr/local/bin/gonic

    msg_info "Starting Service"
    # The unit is Type=simple, so `systemctl start` can succeed before
    # Gonic finishes initializing. A replacement that passes --help but
    # fails configuration or database initialization would otherwise be
    # committed here (marker advanced, previous binary deleted) while
    # Restart=on-failure merely retries the failing replacement. Poll
    # the loopback login page for a bounded time first; only a ready
    # server commits the update below.
    local ready=0 start_ok=0
    if systemctl start gonic; then
      start_ok=1
      # Bound each probe (--max-time) and the whole loop (deadline): a
      # replacement that accepts the connection but stalls its response
      # must not block reaching the rollback below.
      local ready_deadline=$((SECONDS + 90))
      for _try in $(seq 1 30); do
        if [[ $SECONDS -ge $ready_deadline ]]; then
          break
        fi
        if curl --connect-timeout 2 --max-time 5 -fsS -o /dev/null http://127.0.0.1:4747/admin/login 2>/dev/null; then
          ready=1
          break
        fi
        sleep 1
      done
    fi
    if [[ $start_ok -ne 1 || $ready -ne 1 ]]; then
      if [[ $start_ok -eq 1 ]]; then
        msg_error "Updated ${APP} service did not become ready - restoring the previous binary"
      else
        msg_error "Updated ${APP} failed to start - restoring the previous binary"
      fi
      systemctl stop gonic 2>/dev/null || true
      mv -f "${stage_dir}/gonic.previous" /usr/local/bin/gonic
      if systemctl start gonic; then
        msg_ok "Restarted the previously installed ${APP}"
      else
        msg_error "${APP} could not be restarted - reinstall it or restore the container from a backup"
      fi
      rm -rf "$stage_dir"
      exit 250
    fi
    msg_ok "Started Service"
    if [[ -n "$new_version" ]]; then
      printf '%s\n' "$new_version" >"$version_file"
    fi
    rm -rf "$stage_dir"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following address:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4747${CL}"
echo -e "${INFO}${YW} Fresh installs generate a unique admin password in /root/gonic-bootstrap-password inside the container; sign in with it, change the password, then delete that file.${CL}"
