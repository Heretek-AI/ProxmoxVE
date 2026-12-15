#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/blinkospace/blinko

APP="Blinko"
var_tags="${var_tags:-notes;ai;productivity}"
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

  if [[ ! -d /opt/blinko ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "blinko" "blinkospace/blinko"; then
    msg_info "Stopping Service"
    systemctl stop blinko
    msg_ok "Stopped Service"

    create_backup /opt/blinko/.env /opt/blinko/.blinko

    NODE_VERSION="20" setup_nodejs

    msg_info "Installing Bun"
    if [[ ! -x /root/.bun/bin/bun ]]; then
      export BUN_INSTALL="/root/.bun"
      curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash
    fi
    ln -sf /root/.bun/bin/bun /usr/local/bin/bun
    ln -sf /root/.bun/bin/bunx /usr/local/bin/bunx
    msg_ok "Installed Bun"

    CLEAN_INSTALL=1 CLEAN_INSTALL_KEEP=".env .blinko" fetch_and_deploy_gh_release "blinko" "blinkospace/blinko" "tarball"

    restore_backup

    msg_info "Rebuilding ${APP} (Patience)"
    cd /opt/blinko || exit
    $STD bun install --unsafe-perm
    $STD bunx prisma generate
    $STD bun run build:web
    $STD bun run build:seed
    msg_ok "Rebuilt ${APP}"

    msg_info "Assembling Runtime"
    rm -rf /opt/blinko-runtime/server /opt/blinko-runtime/prisma
    mkdir -p /opt/blinko-runtime/server /opt/blinko-runtime/node_modules/.prisma /opt/blinko/.blinko
    cp -r /opt/blinko/dist/. /opt/blinko-runtime/server/
    cp /opt/blinko/server/lute.min.js /opt/blinko-runtime/server/lute.min.js
    cp -r /opt/blinko/prisma /opt/blinko-runtime/prisma
    cp -r /opt/blinko/node_modules/.prisma/client /opt/blinko-runtime/node_modules/.prisma/client
    ln -sfn /opt/blinko/.blinko /opt/blinko-runtime/.blinko
    ln -sfn /opt/blinko/.env /opt/blinko-runtime/.env
    cd /opt/blinko-runtime || exit
    $STD npm install @node-rs/crc32 lightningcss sharp@0.34.1 prisma@5.21.1
    $STD npm install sqlite3@5.1.7
    $STD npm install --legacy-peer-deps llamaindex @langchain/community@0.3.40
    $STD npm install @libsql/client @libsql/core
    $STD npx prisma generate
    rm -rf /opt/blinko/node_modules /opt/blinko/dist
    msg_ok "Assembled Runtime"

    msg_info "Running Migrations"
    set -a
    # shellcheck disable=SC1091
    source /opt/blinko/.env
    set +a
    $STD npx prisma migrate deploy
    $STD node server/seed.js
    msg_ok "Ran Migrations"

    msg_info "Starting Service"
    systemctl start blinko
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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:1111${CL}"
