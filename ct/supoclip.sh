#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/FujiwaraChoki/supoclip

APP="SupoClip"
var_tags="${var_tags:-video;ai;media;docker}"
# Upstream's Docker stack runs five services (Next.js frontend, FastAPI
# backend, ARQ render worker, PostgreSQL, Redis) and the backend/worker
# images build CPU-only Torch wheels for face detection and rendering;
# 4 vCPU / 8 GB / 20 GB leaves room for the image build, the uploads and
# clips volumes, and per-job temp files on the default CPU-only path.
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional provider credentials for the first render: transcription
# needs ASSEMBLY_AI_API_KEY (upstream default) and clip selection needs
# one LLM provider. All three are optional at install time - the stack
# starts without them and they can be added later in /opt/supoclip/.env
# followed by: systemctl restart supoclip (see install/supoclip-install.sh
# for the LLM value -> provider key mapping).
export var_supoclip_assemblyai_api_key="${var_supoclip_assemblyai_api_key:-}"
export var_supoclip_llm="${var_supoclip_llm:-}"
export var_supoclip_llm_api_key="${var_supoclip_llm_api_key:-}"

header_info "$APP"
variables
# Pin the slug after variables(): variables() derives NSAPP/var_install
# from APP, and the explicit value guarantees var_install resolves to
# install/supoclip-install.sh regardless of derivation details.
NSAPP="supoclip"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/supoclip/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/supoclip/supoclip-update; then
    msg_error "Update failed for ${APP}; check: docker compose -f /opt/supoclip/docker-compose.yml logs --tail 100"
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
echo -e "${INFO}${YW} Upstream binds the web UI to this container's loopback only (127.0.0.1:3107, backend API on 127.0.0.1:8000). Reach it through an SSH tunnel or your reverse proxy:${CL}"
echo -e "${TAB}ssh -L 3107:127.0.0.1:3107 -L 8000:127.0.0.1:8000 root@${IP}${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://localhost:3107${CL}"
echo -e "${INFO}${YW} The first visitor creates the account. Video processing needs ASSEMBLY_AI_API_KEY plus an LLM provider key in /opt/supoclip/.env (or set var_supoclip_* before creating the container); after editing, restart with: systemctl restart supoclip${CL}"
echo -e "${INFO}${YW} SupoClip is licensed under the SupoClip Noncommercial Source License - self-hosting is free for noncommercial/individual use; companies and team use need the author's written permission. See the JSON notes.${CL}"
