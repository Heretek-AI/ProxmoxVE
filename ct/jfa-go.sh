#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/jfa-go/jfa-go ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "jfa-go" "hrfee/jfa-go"; then
    local asset_suffix=""
    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) asset_suffix="x86_64" ;;
    arm64 | aarch64) asset_suffix="arm64" ;;
    armhf | armv7l | armel) asset_suffix="arm" ;;
    *)
      msg_error "Unsupported architecture: $(uname -m)"
      exit 1
      ;;
    esac

    # Resolve the release to deploy (override with JFA_GO_VERSION, e.g. 0.6.0).
    # This and every download/verification step below happen BEFORE the
    # service is stopped, so any failure leaves the running jfa-go untouched.
    local jfa_go_version="${JFA_GO_VERSION:-}"
    if [[ -z "$jfa_go_version" ]]; then
      jfa_go_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/hrfee/jfa-go/releases/latest |
        grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/')"
    fi
    if ! [[ "$jfa_go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Could not resolve a valid jfa-go version (got: '${jfa_go_version}')"
      exit 1
    fi
    local release_base="https://github.com/hrfee/jfa-go/releases/download/v${jfa_go_version}"
    local asset_zip="jfa-go_${jfa_go_version}_Linux_${asset_suffix}.zip"

    local staged_dir=""
    staged_dir="$(mktemp -d)" || {
      msg_error "Failed to create staging directory for ${APP} update"
      exit 1
    }
    # create_backup exits the script itself on failure, bypassing the
    # explicit abort paths below, so the staging dir is removed from EXIT
    # cleanup until the update has fully deployed.
    trap 'rm -rf "${staged_dir:-}"' EXIT
    abort_update() {
      rm -rf "${staged_dir:-}"
      trap - EXIT
      msg_error "$1; service left running"
      exit 1
    }

    msg_info "Downloading ${APP} ${jfa_go_version} to staging (service keeps running)"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${release_base}/${asset_zip}" \
      -o "${staged_dir}/${asset_zip}" || abort_update "Failed to download ${asset_zip}"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${release_base}/checksums.txt" \
      -o "${staged_dir}/checksums.txt" || abort_update "Failed to download checksums.txt"
    grep " ${asset_zip}\$" "${staged_dir}/checksums.txt" >"${staged_dir}/expected.sha256" ||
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

    # Back up before stopping: create_backup exits the script itself on
    # failure, which must not strand a stopped service.
    create_backup /opt/jfa-go/jfa-go /opt/jfa-go/config.ini /opt/jfa-go/db

    msg_info "Stopping Service"
    systemctl stop jfa-go
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} ${jfa_go_version}"
    if ! install -m 0755 "${staged_dir}/extract/jfa-go" "/opt/jfa-go/jfa-go.new" ||
      ! mv -f "/opt/jfa-go/jfa-go.new" "/opt/jfa-go/jfa-go"; then
      rm -f "/opt/jfa-go/jfa-go.new"
      rm -rf "${staged_dir}"
      trap - EXIT
      msg_error "Failed to install staged ${APP} binary; restarting existing service"
      systemctl start jfa-go || true
      exit 1
    fi
    chown root:jfa-go /opt/jfa-go/jfa-go
    chmod 755 /opt/jfa-go/jfa-go
    rm -rf "${staged_dir}"
    trap - EXIT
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
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Open the setup wizard (first run) in your browser:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8056${CL}"
echo -e "${INFO}${YW} Complete the wizard with your Jellyfin server URL and a (ideally limited) Jellyfin admin account, then set the External jfa-go URL. Keep the API key it shows you.${CL}"
echo -e "${INFO}${YW} jfa-go stores the Jellyfin credentials you enter in /opt/jfa-go/config.ini (0640, owned by the jfa-go user). jfa-go itself serves plain HTTP — put a TLS reverse proxy in front of port 8056 before exposing it beyond your LAN.${CL}"
