#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# One constant for the hardened fetch flags (Sonar shell:S1192): every
# fetch below goes to an HTTPS endpoint with redirects pinned to HTTPS,
# so a downgrade or redirect to plaintext fails closed.
readonly -a _cs_curl_https=(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2)
source "$_cs_boot" 2>/dev/null || source <("${_cs_curl_https[@]}" "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.mailpiler.org

APP="Piler"
var_tags="${var_tags:-mail;archive;compliance}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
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

  if [[ ! -f /etc/piler/piler.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  arch=$(uname -m)
  case "$arch" in
  x86_64) deb_arch="amd64" ;;
  aarch64) deb_arch="arm64" ;;
  *)
    msg_error "Unsupported architecture: ${arch}"
    exit
    ;;
  esac

  release_json=$("${_cs_curl_https[@]}" "https://api.github.com/repos/jsuto/piler/releases/latest")
  latest_version=$(printf '%s' "$release_json" | jq -r '.tag_name | sub("^piler-"; "")')
  current_version=$(piler -v 2>/dev/null | cut -d- -f1)

  if [[ -z "$latest_version" || -z "$current_version" ]]; then
    msg_error "Could not determine current/latest ${APP} version"
    exit
  fi

  if [[ "$current_version" == "$latest_version" ]]; then
    # Also the forward-recovery retry path: a previous update that left
    # packages needing configuration was repaired manually, but the
    # package scripts do not start the archive services. Restart only
    # the services recorded as awaiting recovery (see the record-file
    # write below) - never every service, so an operator's deliberate
    # stop is not overridden by an ordinary no-update check. Only start
    # them when no packages need configuration, so automatic startup
    # stays disabled while the package state is still incomplete. The
    # audit captures stderr (2>&1): a fatal audit failure reports on
    # stderr with empty stdout and must fail closed, not look clean.
    msg_ok "${APP} is already up to date (${current_version})"
    local -a piler_pending_services=()
    local piler_pending_file="/var/lib/piler/pending-recovery"
    local piler_pending_svc
    if [[ -f "$piler_pending_file" ]]; then
      while IFS= read -r piler_pending_svc; do
        [[ -n "$piler_pending_svc" ]] && piler_pending_services+=("$piler_pending_svc")
      done <"$piler_pending_file"
    fi
    if [[ -z "$(dpkg --audit 2>&1)" ]]; then
      if [[ ${#piler_pending_services[@]} -gt 0 ]]; then
        msg_info "Starting ${APP} Services"
        systemctl start "${piler_pending_services[@]}"
        msg_ok "Started ${APP} Services"
        rm -f "$piler_pending_file"
      fi
    else
      msg_error "dpkg left packages needing configuration; run 'dpkg --configure -a' (fixing dependencies with 'apt-get install -f' first if needed), then start the services: systemctl start pilersearch piler piler-smtp"
      exit 1
    fi
    exit
  fi

  deb_url=$(printf '%s' "$release_json" | jq -r --arg a "${deb_arch}" '.assets[] | select(.name | test($a + "\\.deb$")) | .browser_download_url')
  deb_sha256=$(printf '%s' "$release_json" | jq -r --arg a "${deb_arch}" '.assets[] | select(.name | test($a + "\\.deb$")) | .digest | sub("^sha256:"; "")')
  deb_file="/tmp/$(basename "${deb_url}")"

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"
  "${_cs_curl_https[@]}" -o "${deb_file}" "${deb_url}"
  echo "${deb_sha256}  ${deb_file}" | sha256sum -c -

  # Record which services are running before stopping them, so a failed
  # package install can restore the prior state instead of leaving the
  # archive services stopped.
  local -a piler_services_to_restore=()
  if systemctl is-active --quiet piler; then
    piler_services_to_restore+=("piler")
  fi
  if systemctl is-active --quiet piler-smtp; then
    piler_services_to_restore+=("piler-smtp")
  fi

  # Record the services awaiting recovery BEFORE they are stopped (they
  # get stopped below; an operator's deliberate stop after this point is
  # indistinguishable, so the record captures the pre-stop active set).
  # The already-up-to-date path above consumes this record - and only
  # this record - to start services after a manual repair, leaving
  # ordinary no-update runs (no record) and deliberately stopped
  # services unchanged. Merged with any pre-existing pending record.
  # The merged record is written to a separate temp file and moved into
  # place: writing it straight onto the record file while reading the
  # prior record from that same file truncates the prior record before
  # it is read. Any failure here aborts BEFORE the services are stopped
  # (the in-memory piler_services_to_restore snapshot is kept either
  # way), so a failed record write can never leave the archive stopped
  # with an empty recovery record.
  local piler_pending_file="/var/lib/piler/pending-recovery"
  piler_write_pending_recovery() {
    local pending_tmp pending_svc merged_svc
    local -a merged_services=()
    pending_tmp="$(mktemp "$(dirname "$piler_pending_file")/.pending-recovery.XXXXXX")" || return 1
    if [[ -f "$piler_pending_file" ]]; then
      while IFS= read -r merged_svc || [[ -n "${merged_svc:-}" ]]; do
        [[ -n "${merged_svc:-}" ]] || continue
        if [[ " ${merged_services[*]:-} " != *" ${merged_svc} "* ]]; then
          merged_services+=("$merged_svc")
        fi
      done <"$piler_pending_file" || {
        rm -f "$pending_tmp"
        return 1
      }
    fi
    for pending_svc in "${piler_services_to_restore[@]}"; do
      if [[ " ${merged_services[*]:-} " != *" ${pending_svc} "* ]]; then
        merged_services+=("$pending_svc")
      fi
    done
    {
      if ((${#merged_services[@]} > 0)); then
        printf '%s\n' "${merged_services[@]}"
      fi
    } >"$pending_tmp" || {
      rm -f "$pending_tmp"
      return 1
    }
    mv "$pending_tmp" "$piler_pending_file" || {
      rm -f "$pending_tmp"
      return 1
    }
  }
  if ! mkdir -p "$(dirname "$piler_pending_file")" || ! piler_write_pending_recovery; then
    msg_error "Failed to record ${APP} services awaiting recovery to ${piler_pending_file}; aborting update with ${APP} services still running."
    exit 1
  fi
  local -a piler_pending_services=()
  local piler_pending_svc
  if [[ -f "$piler_pending_file" ]]; then
    while IFS= read -r piler_pending_svc; do
      [[ -n "$piler_pending_svc" ]] && piler_pending_services+=("$piler_pending_svc")
    done <"$piler_pending_file"
  fi

  # Allocate the dpkg log BEFORE stopping anything: a mktemp failure
  # (missing TMPDIR) must leave the running archive untouched instead
  # of aborting with the services already stopped.
  local dpkg_log
  if ! dpkg_log="$(mktemp)"; then
    msg_error "Failed to allocate a temporary log file; aborting update with ${APP} services still running."
    exit 1
  fi

  msg_info "Stopping ${APP} Services"
  systemctl stop piler piler-smtp
  msg_ok "Stopped ${APP} Services"

  # Preserve the dpkg output/exit status: handling the failure in an
  # if/else keeps the error_handler trap from aborting before recovery.
  local dpkg_rc=0
  if dpkg -i "${deb_file}" >"${dpkg_log}" 2>&1; then
    dpkg_rc=0
  else
    dpkg_rc=$?
  fi
  if [[ "${dpkg_rc}" -ne 0 ]]; then
    msg_error "${APP} package install failed (dpkg exit ${dpkg_rc}); full dpkg output preserved in ${dpkg_log}:"
    cat "${dpkg_log}" >&2
    # Restarting is unsafe if dpkg left packages half-configured or
    # otherwise needing configuration: the binaries may be mid-upgrade.
    # The audit captures stderr (2>&1) so a fatal audit failure fails
    # closed into the manual-recovery path instead of looking clean.
    if [[ -n "$(dpkg --audit 2>&1)" ]]; then
      msg_error "dpkg left packages needing configuration (${deb_file} kept for retry); services were NOT restarted automatically. Recovery:"
      echo "  1. Fix the cause shown in ${dpkg_log}, then run: dpkg --configure -a" >&2
      echo "  2. If dependencies are missing, run: apt-get install -f" >&2
      echo "  3. Retry the install: dpkg -i ${deb_file}, then start the services that were running (the package scripts do not start them): systemctl start ${piler_pending_services[*]:-piler piler-smtp pilersearch}   (or re-run: /usr/bin/update, which now starts them once no packages need configuration)" >&2
      echo "  4. To return to the previous version instead, reinstall the previous upstream piler .deb, then start the services that were running: systemctl start ${piler_pending_services[*]:-piler piler-smtp pilersearch}" >&2
      echo "  5. Check service state/logs: systemctl status piler piler-smtp pilersearch; journalctl -u piler -u piler-smtp -u pilersearch -n 100" >&2
    else
      # dpkg left no packages needing configuration, so restoring the
      # services that were running before the update is safe.
      local restore_rc=0
      if [[ ${#piler_pending_services[@]} -gt 0 ]]; then
        systemctl start "${piler_pending_services[@]}" || restore_rc=$?
      fi
      if [[ "${restore_rc}" -ne 0 ]]; then
        msg_error "Restoring ${APP} services failed (systemctl exit ${restore_rc}); they may still be stopped. Recovery: fix the cause in ${dpkg_log}, then run: dpkg --configure -a; apt-get install -f; dpkg -i ${deb_file}; systemctl start ${piler_pending_services[*]:-piler piler-smtp pilersearch}"
      else
        msg_ok "Restored ${APP} services that were running before the failed update"
        rm -f "$piler_pending_file"
      fi
    fi
    exit "${dpkg_rc}"
  fi
  rm -f "${deb_file}" "${dpkg_log}"

  msg_info "Starting ${APP} Services"
  systemctl start pilersearch
  systemctl start piler
  systemctl start piler-smtp
  msg_ok "Started ${APP} Services"
  rm -f "$piler_pending_file"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}/${CL}"
echo -e "${INFO}${YW} Point your mail server at ${IP}:25 (submission) to archive a copy of every message.${CL}"
echo -e "${INFO}${YW} Database credentials and default admin info inside the container: cat ~/piler.creds${CL}"
