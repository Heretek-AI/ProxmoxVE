#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/spotDL/spotify-downloader

APP="spotDL"
var_tags="${var_tags:-media;music;downloader}"
var_cpu="${var_cpu:-1}"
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

  if [[ ! -x /opt/spotdl/spotdl ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Checking for Updates"
  # Never execute the installed binary as root to learn the version:
  # that ran before the new release was checksum-verified, and on a
  # legacy install the service account owned /opt/spotdl and could
  # have replaced the binary. No marker means "unknown" -> update.
  CURRENT=$(cat /opt/spotdl/VERSION 2>/dev/null || echo unknown)
  RELEASE_JSON=$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 \
    "https://api.github.com/repos/spotDL/spotify-downloader/releases/latest") ||
    {
      msg_error "Failed to query the latest spotDL release"; exit 1
    }
  LATEST_TAG=$(echo "$RELEASE_JSON" | jq -r '.tag_name')
  LATEST="${LATEST_TAG#v}"
  ASSET="spotdl-${LATEST}-linux"
  EXPECTED_SHA256=$(echo "$RELEASE_JSON" | jq -r --arg asset "$ASSET" \
    '.assets[] | select(.name == $asset) | .digest' | cut -d: -f2)
  if [[ -z "$LATEST" || "$LATEST" == "null" || -z "$EXPECTED_SHA256" || "$EXPECTED_SHA256" == "null" ]]; then
    msg_error "Could not resolve the latest spotDL release asset"
    exit 1
  fi
  msg_ok "Checked for updates"

  # Lock the install tree down to root. This must run on every path,
  # including the no-update exit below: on a legacy install the service
  # account owned /opt/spotdl, so it could replace /opt/spotdl/spotdl
  # (reachable as `spotdl` via /usr/local/bin) and have it executed as
  # root. Only the data subdirectories stay service-writable.
  #
  # On a legacy layout the service owned /opt/spotdl or
  # /opt/spotdl/.config, so it could have replaced a data entry (e.g.
  # downloads) with a symlink to /etc. Plain chown/mkdir would follow
  # that link and hand the target to the service account, hence every
  # path is checked without following symlinks first, and a symlink or
  # a non-root-owned parent aborts the update instead of being repaired.
  # The same applies to the binary and VERSION themselves: chowning a
  # symlinked binary would leave the link (and its target) in place for
  # a root shell to execute, and writing VERSION would follow the link.
  # Read-only layout checks (no mutation): every symlink / non-root-owner
  # rejection lives here so the update path can run it BEFORE stopping
  # the service. Returns non-zero instead of exiting so callers decide:
  # pre-stop, a rejection leaves the running service untouched.
  spotdl_check_install_tree_layout() {
    local data_path parent
    if [[ -L /opt/spotdl || -L /opt/spotdl/.config ]]; then
      msg_error "Refusing to repair spotDL ownership: /opt/spotdl or /opt/spotdl/.config is a symlink"
      return 1
    fi
    if [[ -L /opt/spotdl/spotdl ]]; then
      msg_error "Refusing to repair spotDL ownership: /opt/spotdl/spotdl is a symlink"
      return 1
    fi
    if [[ -L /opt/spotdl/VERSION ]]; then
      msg_error "Refusing to repair spotDL ownership: /opt/spotdl/VERSION is a symlink"
      return 1
    fi
    if [[ -e /opt/spotdl/.config &&
      "$(stat -c %u /opt/spotdl/.config)" != "0" ]]; then
      msg_error "Refusing to repair spotDL ownership: /opt/spotdl/.config is not root-owned"
      return 1
    fi
    for data_path in /opt/spotdl/downloads /opt/spotdl/.config/spotdl \
      /opt/spotdl/tls /opt/spotdl/.cache /opt/spotdl/.deno; do
      parent="${data_path%/*}"
      if [[ -L "$parent" ]]; then
        msg_error "Refusing to repair spotDL ownership: ${parent} is a symlink"
        return 1
      fi
      if [[ -e "$parent" && "$(stat -c %u "$parent")" != "0" ]]; then
        msg_error "Refusing to repair spotDL ownership: ${parent} is not root-owned"
        return 1
      fi
      if [[ -L "$data_path" ]]; then
        msg_error "Refusing to repair spotDL ownership: ${data_path} is a symlink"
        return 1
      fi
    done
  }

  spotdl_lock_install_tree() {
    # Mutation checks retained: re-run the read-only layout checks
    # under the lock step so nothing changed since the pre-stop check
    # (or a direct no-update call) slips past.
    spotdl_check_install_tree_layout || exit 1
    chown root:root /opt/spotdl || {
      msg_error "Failed to lock /opt/spotdl ownership to root"
      exit 1
    }
    chmod 0755 /opt/spotdl || {
      msg_error "Failed to lock /opt/spotdl permissions"
      exit 1
    }
    mkdir -p /opt/spotdl/downloads /opt/spotdl/.config/spotdl /opt/spotdl/tls /opt/spotdl/.cache /opt/spotdl/.deno || {
      msg_error "Failed to create spotDL data directories"
      exit 1
    }
    chown spotdl:spotdl /opt/spotdl/downloads /opt/spotdl/.config/spotdl /opt/spotdl/.cache /opt/spotdl/.deno || {
      msg_error "Failed to set spotDL data directory ownership"
      exit 1
    }
    # The binary and VERSION are executed/trusted as root, so they must
    # be root-owned too; merely fixing the parent directory is not
    # enough when the service already owns the file itself.
    if [[ -e /opt/spotdl/spotdl ]]; then
      chown root:root /opt/spotdl/spotdl || {
        msg_error "Failed to lock spotDL binary ownership to root"
        exit 1
      }
    fi
    if [[ -e /opt/spotdl/VERSION ]]; then
      chown root:root /opt/spotdl/VERSION || {
        msg_error "Failed to lock spotDL VERSION ownership to root"
        exit 1
      }
    fi
  }

  # Restart-on-failure safety net for the stopped phase. If the update
  # fails after the service was stopped but before the replacement was
  # committed (lock mutation, install, start, readiness), restart the
  # service instead of leaving it stopped: while the old binary is
  # still in place that restores the previous service, and after the
  # swap it retries the new binary the operator would otherwise have
  # to start by hand. The flag is cleared once readiness passes, so
  # the trap fires at most once and never on the success path.
  SPOTDL_UPDATE_STOPPED=0
  SPOTDL_TMP=''
  # shellcheck disable=SC2329 # invoked only via the EXIT trap below
  spotdl_update_exit_trap() {
    local rc=$?
    set +e
    trap - EXIT
    if [[ "$SPOTDL_UPDATE_STOPPED" == "1" && "$rc" != "0" ]]; then
      msg_error "Update failed (exit ${rc}); restarting spotDL Service"
      systemctl start spotdl || true
      SPOTDL_UPDATE_STOPPED=0
    fi
    if [[ -n "$SPOTDL_TMP" ]]; then
      rm -f "$SPOTDL_TMP"
    fi
    # Chain to the framework EXIT handler (on_exit from catch_errors,
    # if any): it exits with the preserved code itself.
    if declare -f on_exit >/dev/null 2>&1; then
      (exit "$rc")
      on_exit
    fi
    exit "$rc"
  }
  trap spotdl_update_exit_trap EXIT

  # Bounded readiness gate for the replacement: `systemctl start` on
  # this Type=simple unit returns as soon as the process forks, before
  # systemd sets the working directory or execs spotDL, so a start-job
  # success is not proof the web service is up (e.g. an existing
  # downloads directory without search permission makes the child die
  # after a "successful" start). Poll the HTTPS endpoint (self-signed
  # cert, hence -k; loopback only) until it answers AND the service is
  # active, bounded by SPOTDL_UPDATE_READY_TIMEOUT (default 60s). The
  # active check matters: if another process occupies 8800 while spotDL
  # fails to bind, its HTTP 200 must not satisfy readiness. A service
  # inactive three polls in a row (crash-looping under
  # Restart=on-failure) fails fast. VERSION is written only after this
  # passes.
  spotdl_wait_ready() {
    local timeout="${SPOTDL_UPDATE_READY_TIMEOUT:-60}"
    local deadline=$((SECONDS + timeout)) inactive=0 code active=1
    local curl_max="${SPOTDL_UPDATE_READY_CURL_TIMEOUT:-5}"
    local poll_sleep="${SPOTDL_UPDATE_READY_SLEEP:-2}"
    while ((SECONDS < deadline)); do
      if ! systemctl is-active --quiet spotdl; then
        inactive=$((inactive + 1))
        active=0
        if ((inactive >= 3)); then
          return 1
        fi
      else
        inactive=0
        active=1
      fi
      code=$(curl -ks -o /dev/null -w '%{http_code}' -m "$curl_max" "https://127.0.0.1:8800/" || true)
      if [[ "$active" == "1" ]]; then
        case "$code" in
        2* | 3* | 401 | 403) return 0 ;;
        esac
      fi
      sleep "$poll_sleep"
    done
    return 1
  }

  if [[ "$CURRENT" == "$LATEST" ]]; then
    spotdl_lock_install_tree
    msg_ok "No update required. Already at ${LATEST}."
    exit
  fi

  msg_info "Updating spotDL ${CURRENT} -> ${LATEST}"
  SPOTDL_TMP=$(mktemp)
  curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "https://github.com/spotDL/spotify-downloader/releases/download/v${LATEST}/${ASSET}" \
    -o "$SPOTDL_TMP" || {
      rm -f "$SPOTDL_TMP"
      msg_error "Failed to download spotDL ${LATEST}"; exit 1
    }
  echo "${EXPECTED_SHA256}  ${SPOTDL_TMP}" | sha256sum -c --quiet - || {
    rm -f "$SPOTDL_TMP"
    msg_error "The spotDL ${LATEST} binary does not match its SHA-256"
    exit 1
  }
  # Reject an unrepairable layout BEFORE stopping the service: the
  # read-only checks fail here while spotDL is still running, instead
  # of leaving the working service stopped. The EXIT trap covers any
  # failure after the stop (including the lock's mutation checks).
  if ! spotdl_check_install_tree_layout; then
    rm -f "$SPOTDL_TMP"
    exit 1
  fi
  SPOTDL_UPDATE_STOPPED=1
  systemctl stop spotdl
  spotdl_lock_install_tree
  install -m 0755 "$SPOTDL_TMP" /opt/spotdl/spotdl.new
  mv /opt/spotdl/spotdl.new /opt/spotdl/spotdl
  rm -f "$SPOTDL_TMP"

  msg_info "Refreshing Deno"
  # Upstream prompts via input() when Deno is already installed ("download
  # it anyway? (y/N)"); answer no so the update never blocks on stdin. A
  # missing Deno is downloaded without prompting.
  printf 'n\n' | runuser -u spotdl -- env HOME=/opt/spotdl /opt/spotdl/spotdl --download-deno ||
    msg_warn "Deno download failed; spotDL will run without it."
  msg_ok "Checked Deno"

  msg_info "Starting Service"
  systemctl start spotdl || {
    msg_error "Failed to start spotDL; VERSION not updated, re-run update to retry"
    exit 1
  }
  msg_ok "Started Service"

  # A Type=simple start can report success at fork while the service
  # then fails before exec (working-directory permission, crash on
  # startup). Require an answering HTTPS endpoint before committing
  # VERSION: leaving the old marker lets the next run retry instead of
  # exiting via the version-equality check with a dead service.
  if ! spotdl_wait_ready; then
    msg_error "spotDL did not become ready; VERSION not updated, re-run update to retry"
    exit 1
  fi
  SPOTDL_UPDATE_STOPPED=0

  # Record completion only now that the new binary is installed, Deno was
  # refreshed (best effort), the service restarted, and it is ready. Writing
  # VERSION earlier would make an interrupted update look complete: the next
  # run would exit via the version-equality check with the service stopped.
  echo "$LATEST" >/opt/spotdl/VERSION
  chown root:root /opt/spotdl/VERSION
  msg_ok "Updated spotDL to ${LATEST}"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access the web interface using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:8800${CL}"
echo -e "${INFO}${YW} Download from the CLI with:${CL}"
echo -e "${TAB}pct exec ${CTID} -- runuser -u spotdl -- spotdl download --output '/opt/spotdl/downloads/{artists} - {title}.{output-ext}' '<Spotify URL>'${CL}"
