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

  if [[ "$CURRENT" == "$LATEST" ]]; then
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
  systemctl stop spotdl
  # Lock the install tree down to root before swapping the binary in;
  # this also repairs legacy installs where the service owned
  # /opt/spotdl. Only the data subdirectories stay service-writable.
  chown root:root /opt/spotdl
  chmod 0755 /opt/spotdl
  mkdir -p /opt/spotdl/downloads /opt/spotdl/.config/spotdl /opt/spotdl/tls /opt/spotdl/.cache /opt/spotdl/.deno
  chown spotdl:spotdl /opt/spotdl/downloads /opt/spotdl/.config/spotdl /opt/spotdl/.cache /opt/spotdl/.deno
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

  # Record completion only now that the new binary is installed, Deno was
  # refreshed (best effort), and the service restarted successfully. Writing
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
