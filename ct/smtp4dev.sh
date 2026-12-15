#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rnwood/smtp4dev

APP="smtp4dev"
var_tags="${var_tags:-development;email;testing}"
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local install_dir="/opt/smtp4dev"

  if [[ ! -x "${install_dir}/Rnwood.Smtp4dev" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "smtp4dev" "rnwood/smtp4dev"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local asset_arch=
    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) asset_arch="x64" ;;
    arm64 | aarch64) asset_arch="arm64" ;;
    armhf | armv7l) asset_arch="arm" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac
    local asset="Rnwood.Smtp4dev-linux-${asset_arch}-${release#v}.zip"
    local base_url="https://github.com/rnwood/smtp4dev/releases/download/${release}/${asset}"
    local tmpdir stage prevdir
    tmpdir="$(mktemp -d)"
    stage="$(mktemp -d /opt/.smtp4dev-new.XXXXXX)"
    prevdir="$(mktemp -d /opt/.smtp4dev-prev.XXXXXX)"

    # Fetch, verify and stage the new tree BEFORE stopping the service, so a
    # network failure leaves the running service untouched (and downtime is
    # just the tree swap). catch_errors enables set -E, so a bare curl
    # failure here aborts via the ERR trap without ever stopping. Upstream
    # publishes no checksum assets for these releases, so after the
    # HTTPS-only download the staged binary is ELF-checked and smoke-tested
    # with --help before it is trusted.
    msg_info "Downloading ${APP} ${release}"
    if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${tmpdir}/${asset}" "${base_url}"; then
      msg_error "Download of ${APP} ${release} failed - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Downloaded ${APP} ${release}"

    msg_info "Updating ${APP}"
    if ! unzip -q "${tmpdir}/${asset}" -d "${stage}" ||
      [[ ! -f "${stage}/Rnwood.Smtp4dev" ]] ||
      ! file "${stage}/Rnwood.Smtp4dev" | grep -q "ELF"; then
      msg_error "Downloaded ${APP} archive is not a valid smtp4dev release - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    chmod 755 "${stage}/Rnwood.Smtp4dev"
    if ! "${stage}/Rnwood.Smtp4dev" --help >/dev/null 2>&1; then
      msg_error "Downloaded ${APP} binary does not run on this system - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Updated ${APP}"

    # Read the old version marker BEFORE stopping the service: a read
    # failure here can no longer strand the service stopped, and the
    # guarded read keeps set -E (catch_errors) from exiting via the ERR
    # trap on this bookkeeping command.
    local had_version_file=0
    local old_version=
    if [[ -f "$HOME/.smtp4dev" ]]; then
      had_version_file=1
      if ! old_version="$(cat "$HOME/.smtp4dev")"; then
        old_version=
      fi
    fi

    # Atomic marker write: temp file in the same directory + rename, so a
    # failed printf/rename never truncates the previous marker (a plain
    # printf redirection to the marker truncates before printf even runs).
    smtp4dev_write_marker() {
      local marker_value="$1"
      local marker_tmp
      marker_tmp="$(mktemp "$HOME/.smtp4dev.XXXXXX")" || return 1
      if ! printf '%s\n' "$marker_value" >"$marker_tmp"; then
        rm -f "$marker_tmp"
        return 1
      fi
      if ! mv -T "$marker_tmp" "$HOME/.smtp4dev"; then
        rm -f "$marker_tmp"
        return 1
      fi
    }

    # Bounded application-readiness check: Type=simple reports active
    # before smtp4dev finishes initialization, so is-active alone is not
    # proof. Polls the same Web UI endpoint the installer probes;
    # --max-time is always >= 1 (0 would disable curl's timeout).
    smtp4dev_wait_ready() {
      local ready_deadline=$((SECONDS + 30))
      local ready_remaining poll_timeout
      while ((SECONDS < ready_deadline)); do
        ready_remaining=$((ready_deadline - SECONDS))
        if ((ready_remaining <= 0)); then
          break
        fi
        poll_timeout=3
        if ((ready_remaining < poll_timeout)); then
          poll_timeout=$ready_remaining
        fi
        if systemctl is-active --quiet smtp4dev &&
          curl -fs --connect-timeout 2 --max-time "$poll_timeout" http://127.0.0.1:5000/ >/dev/null 2>&1; then
          return 0
        fi
        ready_remaining=$((ready_deadline - SECONDS))
        if ((ready_remaining <= 0)); then
          break
        fi
        if ((ready_remaining < 2)); then
          sleep "$ready_remaining"
        else
          sleep 2
        fi
      done
      return 1
    }

    # From here the service is stopped: every non-success exit must start it
    # again. Each mutation below is guarded (no bare commands under the
    # set -E from catch_errors, which would abort via the ERR trap without
    # restarting), and no trap is replaced -- the core ERR/EXIT handlers
    # installed by catch_errors stay untouched on every path. All mutable
    # state (database, user settings, keys) lives in /var/lib/smtp4dev,
    # outside the swapped tree, so an update never touches captured mail or
    # settings; only the install-tree appsettings.json is replaced, exactly
    # as upstream warns.
    msg_info "Stopping Service"
    if ! systemctl stop smtp4dev; then
      msg_error "Failed to stop ${APP} service - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      exit 1
    fi
    msg_ok "Stopped Service"

    if ! mv "${install_dir}" "${prevdir}/tree"; then
      msg_error "Failed to stage previous ${APP} tree - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}" "${prevdir}" || true
      systemctl start smtp4dev || true
      exit 1
    fi
    if ! mv "${stage}" "${install_dir}"; then
      if ! mv "${prevdir}/tree" "${install_dir}"; then
        msg_error "Failed to install updated ${APP} and failed to restore previous tree; previous tree kept at ${prevdir}/tree - restore it manually, then: systemctl start smtp4dev"
        rm -rf "${tmpdir}" || true
        exit 1
      fi
      msg_error "Failed to install updated ${APP} - previous installation restored"
      rm -rf "${tmpdir}" "${prevdir}" || true
      systemctl start smtp4dev || true
      exit 1
    fi
    if ! chown -R root:smtp4dev "${install_dir}" || ! chmod 750 "${install_dir}" ||
      ! install -d -m 0750 -o smtp4dev -g smtp4dev /var/lib/smtp4dev; then
      msg_error "Failed to fix ownership of updated ${APP} - previous installation restored"
      rm -rf "${install_dir}" || true
      if ! mv -T "${prevdir}/tree" "${install_dir}"; then
        msg_error "Failed to restore previous ${APP} tree; it is kept at ${prevdir}/tree - restore it manually, then: systemctl start smtp4dev"
        rm -rf "${tmpdir}" || true
        exit 1
      fi
      rm -rf "${tmpdir}" "${prevdir}" || true
      systemctl start smtp4dev || true
      exit 1
    fi
    if ! smtp4dev_write_marker "${release#v}"; then
      msg_error "Failed to record updated ${APP} version - previous installation restored"
      rm -rf "${install_dir}" || true
      if ! mv -T "${prevdir}/tree" "${install_dir}"; then
        msg_error "Failed to restore previous ${APP} tree; it is kept at ${prevdir}/tree - restore it manually, then: systemctl start smtp4dev"
        rm -rf "${tmpdir}" || true
        exit 1
      fi
      rm -rf "${tmpdir}" "${prevdir}" || true
      systemctl start smtp4dev || true
      exit 1
    fi
    rm -rf "${tmpdir}" || true

    msg_info "Starting Service"
    if ! systemctl start smtp4dev || ! smtp4dev_wait_ready; then
      # The previous tree and marker are kept until the new service is
      # verified ready, so a binary that cannot initialize rolls the whole
      # installation back (marker restored atomically via the same helper).
      msg_error "${APP} failed to start after update - restoring previous installation"
      systemctl stop smtp4dev || true
      # Marker restoration is checked separately from service recovery: a
      # silent failure here (e.g. mktemp failing on a full filesystem)
      # would leave the marker naming the failed release while the old
      # service runs. Retried below after the failed release is removed
      # (which frees space); if it still cannot be written, the stale
      # marker is invalidated instead of being trusted.
      local marker_ok=1
      if [[ "$had_version_file" == "1" ]]; then
        if ! smtp4dev_write_marker "$old_version"; then
          marker_ok=0
          msg_error "Failed to restore previous ${APP} version marker; will retry after removing the failed release"
        fi
      else
        if ! rm -f "$HOME/.smtp4dev"; then
          marker_ok=0
          msg_error "Failed to remove stale ${APP} version marker at $HOME/.smtp4dev - remove it manually so the next update check does not trust it"
        fi
      fi
      rm -rf "${install_dir}" || true
      if [[ "$marker_ok" != "1" && "$had_version_file" == "1" ]]; then
        if smtp4dev_write_marker "$old_version"; then
          marker_ok=1
        else
          msg_error "Failed to restore previous ${APP} version marker; removing the stale marker so the next update check does not trust it"
          if ! rm -f "$HOME/.smtp4dev"; then
            msg_error "Failed to remove stale ${APP} version marker at $HOME/.smtp4dev - remove it manually"
            marker_ok=0
          else
            marker_ok=1
          fi
        fi
      elif [[ "$marker_ok" != "1" ]]; then
        # No previous marker: retry removing the stale new-release marker
        # now that the failed tree is gone; a still-failing removal leaves
        # marker_ok=0 so the restored report below does not claim success.
        if rm -f "$HOME/.smtp4dev"; then
          marker_ok=1
        else
          msg_error "Failed to remove stale ${APP} version marker at $HOME/.smtp4dev - remove it manually so the next update check does not trust it"
        fi
      fi
      if mv -T "${prevdir}/tree" "${install_dir}"; then
        rm -rf "${prevdir}" || true
        if systemctl start smtp4dev && smtp4dev_wait_ready; then
          if [[ "$marker_ok" == "1" ]]; then
            msg_error "Previous ${APP} version restored and restarted (database migrations already applied by the new version are not rolled back); check: journalctl -u smtp4dev"
          else
            msg_error "Previous ${APP} version restored and restarted, but its version marker could not be restored; check the marker at $HOME/.smtp4dev (database migrations already applied by the new version are not rolled back); check: journalctl -u smtp4dev"
          fi
        else
          msg_error "Previous ${APP} version restored but failed to start; check: journalctl -u smtp4dev"
        fi
      else
        msg_error "Failed to restore previous ${APP} tree; it is kept at ${prevdir}/tree"
      fi
      exit 1
    fi
    rm -rf "${prevdir}" || true
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line. smtp4dev serves plain HTTP on 5000 (see the trusted-
# network note below), so the address is printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_web '%s%s Web interface:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_web}"
printf -v _cs_link '%s%s%s%s:5000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_ports '%s%s SMTP: %s:25   IMAP: %s:143   POP3: %s:110%s' "${INFO}" "${YW}" "${IP}" "${IP}" "${IP}" "${CL_RESET}"
echo -e "${_cs_ports}"
printf -v _cs_note '%s%s smtp4dev is a development/testing server: it catches all mail, with no authentication or TLS by default. Keep it on a trusted network only and never expose it to the internet.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_note}"
