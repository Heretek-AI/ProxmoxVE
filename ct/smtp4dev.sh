#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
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
    local asset_arch=""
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
      rm -rf "${tmpdir}" "${stage}" "${prevdir}"
      systemctl start smtp4dev
      exit 1
    fi
    if ! mv "${stage}" "${install_dir}"; then
      mv "${prevdir}/tree" "${install_dir}"
      msg_error "Failed to install updated ${APP} - previous installation restored"
      rm -rf "${tmpdir}" "${prevdir}"
      systemctl start smtp4dev
      exit 1
    fi
    if ! chown -R root:smtp4dev "${install_dir}" || ! chmod 750 "${install_dir}" ||
      ! install -d -m 0750 -o smtp4dev -g smtp4dev /var/lib/smtp4dev; then
      msg_error "Failed to fix ownership of updated ${APP} - previous installation restored"
      rm -rf "${install_dir}"
      mv "${prevdir}/tree" "${install_dir}"
      rm -rf "${tmpdir}" "${prevdir}"
      systemctl start smtp4dev
      exit 1
    fi
    local had_version_file=0
    local old_version=""
    if [[ -f "$HOME/.smtp4dev" ]]; then
      had_version_file=1
      old_version="$(cat "$HOME/.smtp4dev")"
    fi
    if ! printf '%s\n' "${release#v}" >"$HOME/.smtp4dev"; then
      msg_error "Failed to record updated ${APP} version - previous installation restored"
      rm -rf "${install_dir}"
      mv "${prevdir}/tree" "${install_dir}"
      rm -rf "${tmpdir}" "${prevdir}"
      systemctl start smtp4dev
      exit 1
    fi
    rm -rf "${tmpdir}"

    msg_info "Starting Service"
    if ! systemctl start smtp4dev || ! systemctl is-active --quiet smtp4dev; then
      # The previous tree is kept until the new service is verified, so a
      # binary that cannot start rolls the whole installation back.
      msg_error "${APP} failed to start after update - restoring previous installation"
      systemctl stop smtp4dev || true
      if [[ "$had_version_file" == "1" ]]; then
        printf '%s\n' "$old_version" >"$HOME/.smtp4dev"
      else
        rm -f "$HOME/.smtp4dev"
      fi
      rm -rf "${install_dir}"
      if mv "${prevdir}/tree" "${install_dir}"; then
        rm -rf "${prevdir}"
        if systemctl start smtp4dev; then
          msg_error "Previous ${APP} version restored and restarted (database migrations already applied by the new version are not rolled back); check: journalctl -u smtp4dev"
        else
          msg_error "Previous ${APP} version restored but failed to start; check: journalctl -u smtp4dev"
        fi
      else
        msg_error "Failed to restore previous ${APP} tree; it is kept at ${prevdir}/tree"
      fi
      exit 1
    fi
    rm -rf "${prevdir}"
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web interface:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5000${CL}"
echo -e "${INFO}${YW} SMTP: ${IP}:25   IMAP: ${IP}:143   POP3: ${IP}:110${CL}"
echo -e "${INFO}${YW} smtp4dev is a development/testing server: it catches all mail, with no authentication or TLS by default. Keep it on a trusted network only and never expose it to the internet.${CL}"
