#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DrewThomasson/ebook2audiobook

APP="ebook2audiobook"
var_tags="${var_tags:-ai;tts;audiobook;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both stay empty by default on purpose: the install script supplies the
# pinned image-tag default, and an empty var_ebook2audiobook_version inside
# the container means "latest" to update_script — a pinned default here
# would be re-exported every time /usr/bin/update re-sources this script
# and updates would never move past the pin.
export var_ebook2audiobook_version="${var_ebook2audiobook_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/ebook2audiobook/docker-compose.yml || ! -x /usr/local/bin/ebook2audiobook-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # ebook2audiobook-update resolves the newest v<version>-cpu Docker Hub
  # tag (or the explicitly requested one), re-pins /opt/ebook2audiobook/.env
  # to that tag+digest, pulls, restarts the service and health-checks the
  # Gradio UI; on failure it restores the previous pin. ebooks/, audiobooks/,
  # models/, voices/ and the e2a_venvs volume are never rewritten.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/ebook2audiobook-update "${var_ebook2audiobook_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u ebook2audiobook and docker compose -f /opt/ebook2audiobook/docker-compose.yml logs."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:7860${CL}"
echo -e "${INFO}${YW} CPU-only install: modern TTS engines are very slow on CPU. For near-real-time conversion use a GPU build (upstream CUDA/ROCm/XPU tags) in a VM with GPU passthrough — this LXC deliberately wires no GPU.${CL}"
echo -e "${INFO}${YW} TTS models are not bundled: they download on first conversion (several GB, internet needed) into /opt/ebook2audiobook/models.${CL}"
echo -e "${INFO}${YW} The Gradio UI listens on the LAN without authentication — keep port 7860 on a trusted network or behind an authenticated reverse proxy, and never enable upstream --share.${CL}"
