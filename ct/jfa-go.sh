#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
readonly CURL_HTTPS_PROTO="=https"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hrfee/jfa-go

APP="jfa-go"
var_tags="${var_tags:-jellyfin;media;authentication;users}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# Staging cleanup for the update path: chain in front of core's on_exit
# (installed by catch_errors) instead of replacing the EXIT trap.
# Preserve the original exit status across the rm, because on_exit
# reads $? and a plain rm would reset it to 0; on_exit must run last
# (it ends with exit).
_jfa_go_staging_exit() {
  local _rc=$?
  set +e
  rm -rf "${_jfa_go_staged_dir:-}"
  (exit "$_rc")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/jfa-go/jfa-go ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Resolve a pinned version before the release check: if the installed
  # version already equals upstream latest, check_for_gh_release would
  # skip the update branch and a different JFA_GO_VERSION never applied.
  # The pinned tag goes through the helper's optional pin argument; leave
  # it empty for ordinary latest-release updates.
  local jfa_go_version="${JFA_GO_VERSION:-}"
  local jfa_go_pin=
  if [[ -n "$jfa_go_version" ]]; then
    if ! [[ "$jfa_go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Invalid JFA_GO_VERSION '${jfa_go_version}': expected X.Y.Z (e.g. 0.6.0)"
      exit 1
    fi
    jfa_go_pin="v${jfa_go_version}"
  fi

  # Preserve the helper status: 0 = update available, 1 = no update
  # (installed version already equals the target), anything else is a
  # release-check error (250 = pinned version not found upstream, 22 =
  # GitHub API rejection, 6/7/73 = network/temp errors) and must fail
  # the update instead of falling through to the successful bare exit.
  # Capture inside the if condition: a bare call returning 1 would
  # trip core's errexit/ERR trap (catch_errors) and fail an
  # already-current update instead of skipping it.
  local jfa_go_check_rc
  if check_for_gh_release "jfa-go" "hrfee/jfa-go" "$jfa_go_pin"; then
    jfa_go_check_rc=0
  else
    jfa_go_check_rc=$?
  fi
  if [[ "$jfa_go_check_rc" -ne 0 && "$jfa_go_check_rc" -ne 1 ]]; then
    msg_error "Release check for ${APP} failed (status ${jfa_go_check_rc}); aborting update"
    exit 1
  fi
  if [[ "$jfa_go_check_rc" -eq 0 ]]; then
    local asset_suffix=
    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) asset_suffix="x86_64" ;;
    arm64 | aarch64) asset_suffix="arm64" ;;
    armhf | armv7l | armel) asset_suffix="arm" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac

    # Resolve the release to deploy (override with JFA_GO_VERSION, e.g. 0.6.0;
    # already validated above when pinned). This and every
    # download/verification step below happen BEFORE the service is
    # stopped, so any failure leaves the running jfa-go untouched.
    if [[ -z "$jfa_go_version" ]]; then
      # Prefer the tag core's check_for_gh_release already resolved; fall
      # back to jq on the fully captured API body (NOT a curl | grep -m1
      # pipeline: grep exits after the first match while curl is still
      # writing, so curl fails with exit 23 under pipefail; and a greedy
      # sed on a compact one-line JSON body captures the last quoted
      # string, e.g. "mentions_count", not tag_name), then to the
      # /releases/latest redirect Location header.
      jfa_go_version="${CHECK_UPDATE_RELEASE#v}"
      if ! [[ "$jfa_go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        local jfa_go_empty=""
        local jfa_go_release="$jfa_go_empty"
        if ! jfa_go_release="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://api.github.com/repos/hrfee/jfa-go/releases/latest 2>/dev/null)"; then
          jfa_go_release="$jfa_go_empty"
        fi
        jfa_go_version="$(printf '%s' "$jfa_go_release" | jq -r '.tag_name // empty' 2>/dev/null || true)"
        jfa_go_version="${jfa_go_version#v}"
      fi
      if ! [[ "$jfa_go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        jfa_go_version="$(curl -fsSI --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://github.com/hrfee/jfa-go/releases/latest 2>/dev/null | grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
        jfa_go_version="${jfa_go_version#v}"
      fi
    fi
    if ! [[ "$jfa_go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Could not resolve a valid jfa-go version (got: '${jfa_go_version}')"
      exit 1
    fi
    local release_base="https://github.com/hrfee/jfa-go/releases/download/v${jfa_go_version}"
    local asset_zip="jfa-go_${jfa_go_version}_Linux_${asset_suffix}.zip"

    local staged_dir=
    staged_dir="$(mktemp -d)" || {
      msg_error "Failed to create staging directory for ${APP} update"
      exit 1
    }
    _jfa_go_staged_dir="$staged_dir"
    # create_backup exits the script itself on failure, bypassing the
    # explicit abort paths below, so the staging dir is removed from EXIT
    # cleanup (see _jfa_go_staging_exit) until the update has deployed.
    trap _jfa_go_staging_exit EXIT
    abort_update() {
      local abort_reason="$1"
      rm -rf "${_jfa_go_staged_dir:-}"
      trap on_exit EXIT
      msg_error "${abort_reason}; service left running"
      exit 1
    }

    msg_info "Downloading ${APP} ${jfa_go_version} to staging (service keeps running)"
    curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${release_base}/${asset_zip}" \
      -o "${staged_dir}/${asset_zip}" || abort_update "Failed to download ${asset_zip}"
    curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${release_base}/checksums.txt" \
      -o "${staged_dir}/checksums.txt" || abort_update "Failed to download checksums.txt"
    grep -E "[[:space:]][*]?${asset_zip}\$" "${staged_dir}/checksums.txt" >"${staged_dir}/expected.sha256" ||
      abort_update "No checksum entry found for ${asset_zip} in upstream checksums.txt"
    [[ -s "${staged_dir}/expected.sha256" ]] ||
      abort_update "No checksum entry found for ${asset_zip} in upstream checksums.txt"
    (cd "${staged_dir}" && sha256sum -c "expected.sha256" >/dev/null) ||
      abort_update "SHA256 verification failed for ${asset_zip}; refusing to update"

    mkdir -p "${staged_dir}/extract"
    unzip -q -o "${staged_dir}/${asset_zip}" -d "${staged_dir}/extract" ||
      abort_update "Failed to extract ${asset_zip}"
    if [[ ! -x "${staged_dir}/extract/jfa-go" ]]; then
      abort_update "No staged ${APP} binary was extracted; aborting update"
    fi
    # jfa-go has no --version flag (it exits 2 and prints usage); -help exits 0.
    if ! "${staged_dir}/extract/jfa-go" -help >/dev/null 2>&1; then
      abort_update "Downloaded ${APP} binary does not run on this system; aborting update"
    fi

    # Stop before backing up so the Badger database is quiet during the
    # copy: copying a live db can capture a MANIFEST referencing a table
    # file the copy missed (a flush/compaction mid-copy creates the
    # table, then updates MANIFEST), leaving a backup Badger cannot
    # open. create_backup exits the script itself on failure, so run it
    # in a subshell, restart the service on failure, and only then abort
    # (which must not strand a stopped service).
    msg_info "Stopping Service"
    if ! systemctl stop jfa-go; then
      abort_update "Failed to stop ${APP} before backup"
    fi
    msg_ok "Stopped Service"
    local jfa_go_backup_store="${BACKUP_DIR:-/opt/${NSAPP:-app}.backup}"
    if ! (create_backup /opt/jfa-go/jfa-go /opt/jfa-go/config.ini /opt/jfa-go/db); then
      systemctl start jfa-go || true
      abort_update "Backup of ${APP} data failed; restarting existing service"
    fi

    msg_info "Updating ${APP} ${jfa_go_version}"
    if ! install -m 0755 "${staged_dir}/extract/jfa-go" "/opt/jfa-go/jfa-go.new" ||
      ! mv -f "/opt/jfa-go/jfa-go.new" "/opt/jfa-go/jfa-go"; then
      rm -f "/opt/jfa-go/jfa-go.new"
      rm -rf "${staged_dir}"
      trap on_exit EXIT
      msg_error "Failed to install staged ${APP} binary; restarting existing service"
      systemctl start jfa-go || true
      exit 1
    fi
    chown root:jfa-go /opt/jfa-go/jfa-go
    chmod 755 /opt/jfa-go/jfa-go
    rm -rf "${staged_dir}"
    trap on_exit EXIT
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start jfa-go
    if ! systemctl is-active --quiet jfa-go; then
      msg_error "${APP} failed to start after update; check: journalctl -u jfa-go"
      exit 1
    fi
    msg_ok "Started Service"

    # Record the deployed version only after the new binary is verified
    # running, so a failed update is retried on the next run.
    printf '%s\n' "${jfa_go_version}" >"$HOME/.jfa-go"
    # Fresh backup generation next update: create_backup skips paths
    # already recorded in its manifest, so without this the next update
    # would keep this update's (then stale) binary/config/db instead of
    # capturing the then-current ones. Failure paths above retain the
    # store so a retried update reuses the last-known-good copy.
    rm -rf "${jfa_go_backup_store}"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line. jfa-go serves plain HTTP on 8056 (see the note
# below), so the address is printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_wizard '%s%s Open the setup wizard (first run) in your browser:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_wizard}"
printf -v _cs_link '%s%s%s%s:8056%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_complete '%s%s Complete the wizard with your Jellyfin server URL and a (ideally limited) Jellyfin admin account, then set the External jfa-go URL. Keep the API key it shows you.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_complete}"
printf -v _cs_creds '%s%s jfa-go stores the Jellyfin credentials you enter in /opt/jfa-go/config.ini (0640, owned by the jfa-go user). jfa-go itself serves plain HTTP — put a TLS reverse proxy in front of port 8056 before exposing it beyond your LAN.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_creds}"
