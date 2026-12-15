#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/trailarr/trailarr

APP="Trailarr"
var_tags="${var_tags:-media;radarr;sonarr;trailers}"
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

  local install_dir="/opt/trailarr"
  local binary="${install_dir}/trailarr"

  # Never install into the escape-target: stop if /opt/trailarr is a symlink.
  if [[ -L "${install_dir}" ]]; then
    msg_error "${install_dir} is a symlink - refusing to update"
    exit 1
  fi

  if [[ ! -x "${binary}" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if ! check_for_gh_release "trailarr" "trailarr/trailarr"; then
    exit 0
  fi
  local release="${CHECK_UPDATE_RELEASE}"
  case "$(uname -m)" in
  x86_64 | amd64) local asset="trailarr-${release}-linux-x64.tar.gz" ;;
  aarch64 | arm64) local asset="trailarr-${release}-linux-arm64.tar.gz" ;;
  *)
    msg_error "Unsupported architecture for Trailarr: $(uname -m) (upstream ships linux-x64, linux-arm64, linux-arm and linux-x86 only)"
    exit 1
    ;;
  esac
  local base_url="https://github.com/trailarr/trailarr/releases/download/${release}"
  local tmpdir stage prevbin expected actual digest
  tmpdir="$(mktemp -d)"
  stage="$(mktemp -d "${tmpdir}/stage.XXXXXX")"
  prevbin="${tmpdir}/trailarr.prev"

  # Fetch, verify and stage the new binary BEFORE stopping the service, so a
  # network/checksum failure leaves the running service untouched (and
  # downtime is just the binary swap). catch_errors enables set -E, so a
  # bare curl failure here aborts via the ERR trap without ever stopping.
  msg_info "Downloading ${APP} ${release}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${tmpdir}/${asset}" "${base_url}/${asset}"; then
    msg_error "Download of ${APP} ${release} failed - aborting update, existing installation untouched"
    rm -rf "${tmpdir}"
    exit 1
  fi
  msg_ok "Downloaded ${APP} ${release}"

  # Upstream publishes no checksum file; the GitHub API asset digest is the
  # only integrity signal, and it is fetched over the same TLS connection as
  # the download. Authenticated TLS is what authenticates the archive.
  msg_info "Verifying SHA256 digest"
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/trailarr/trailarr/releases/tags/${release}" |
    jq -r --arg asset "${asset}" '.assets[] | select(.name == $asset) | .digest // empty' | sed 's/^sha256://')"
  expected="${digest}"
  actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
  if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
    msg_error "SHA256 mismatch for ${asset} - aborting update, existing installation untouched"
    rm -rf "${tmpdir}"
    exit 1
  fi
  msg_ok "Verified SHA256 digest"

  msg_info "Unpacking ${APP} ${release}"
  if ! tar -xzf "${tmpdir}/${asset}" -C "${stage}"; then
    msg_error "Failed to unpack ${asset} - aborting update, existing installation untouched"
    rm -rf "${tmpdir}"
    exit 1
  fi
  local staged_bin
  staged_bin="$(find "${stage}" -maxdepth 2 -type f -name trailarr | head -n 1)"
  if [[ -z "${staged_bin}" || ! -x "${staged_bin}" ]]; then
    msg_error "Staged binary missing or not executable - aborting update, existing installation untouched"
    rm -rf "${tmpdir}"
    exit 1
  fi
  msg_ok "Unpacked ${APP}"

  # From here the service is stopped: every non-success exit must start it
  # again. Each mutation below is guarded (no bare commands under the
  # set -E from catch_errors, which would abort via the ERR trap without
  # restarting), and no trap is replaced -- the core ERR/EXIT handlers
  # installed by catch_errors stay untouched on every path.
  msg_info "Stopping Service"
  if ! systemctl stop trailarr; then
    msg_error "Failed to stop ${APP} service - aborting update, existing installation untouched"
    rm -rf "${tmpdir}"
    exit 1
  fi
  msg_ok "Stopped Service"

  # Swap only the binary. /var/lib/trailarr (config.yml with the Radarr/Sonarr
  # API keys, BoltDB trailarr.db, logs, MediaCover, cookies.txt and the
  # runtime-downloaded bin/ffmpeg + bin/yt-dlp) is never touched here, so
  # updates cannot lose operator data.
  if ! cp -a "${binary}" "${prevbin}"; then
    msg_error "Failed to stage previous ${APP} binary - aborting update, existing installation untouched"
    rm -rf "${tmpdir}"
    systemctl start trailarr
    exit 1
  fi
  if ! install -m 0755 "${staged_bin}" "${binary}.new" || ! mv "${binary}.new" "${binary}"; then
    rm -f "${binary}.new"
    msg_error "Failed to install updated ${APP} binary - previous installation restored"
    cp -a "${prevbin}" "${binary}"
    rm -rf "${tmpdir}"
    systemctl start trailarr
    exit 1
  fi
  if ! chown root:root "${binary}"; then
    msg_error "Failed to fix ownership of updated ${APP} binary - previous installation restored"
    cp -a "${prevbin}" "${binary}"
    rm -rf "${tmpdir}"
    systemctl start trailarr
    exit 1
  fi
  if ! printf '%s\n' "${release#v}" >"$HOME/.trailarr"; then
    msg_error "Failed to record updated ${APP} version - previous installation restored"
    cp -a "${prevbin}" "${binary}"
    rm -rf "${tmpdir}"
    systemctl start trailarr
    exit 1
  fi
  rm -rf "${tmpdir}"

  msg_info "Starting Service"
  systemctl start trailarr
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Configure Radarr/Sonarr and your TMDB key in the web UI. Settings are stored in /var/lib/trailarr/config/config.yml (API keys included - keep it private).${CL}"
echo -e "${INFO}${YW} Trailarr downloads extras into the media folders of your Radarr/Sonarr libraries; those folders must be writable by the trailarr service user (or run the service as a user that can write there).${CL}"
