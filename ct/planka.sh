#!/usr/bin/env bash
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Slaviša Arežina (tremor021)
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/plankanban/planka

APP="PLANKA"
var_tags="${var_tags:-Todo;kanban}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/systemd/system/planka.service ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Heal units written by older installs: the old npm prod flag form is
  # rejected by current npm ("Invalid abbreviated flag"). Run the prebuild
  # bundle's production entrypoint directly (upstream start:prod) instead.
  # This must run before the release gate so crash-looping installs recover
  # even when no new upstream release exists. In production Sails resolves
  # the public path under .tmp, so ensure that runtime view exists too.
  planka_service_repaired=0
  if grep -q '^ExecStart=.*/npm start --prod' /etc/systemd/system/planka.service; then
    msg_info "Repairing planka service"
    sed -i 's|^ExecStart=.*/npm start --prod.*$|ExecStart=/usr/bin/node app.js --prod|' /etc/systemd/system/planka.service
    if ! grep -q '^Environment=NODE_ENV=production' /etc/systemd/system/planka.service; then
      sed -i '/^ExecStart=\/usr\/bin\/node app.js --prod$/i Environment=NODE_ENV=production' /etc/systemd/system/planka.service
    fi
    planka_service_repaired=1
  fi
  if [ -d /opt/planka/public ] && [ ! -e /opt/planka/.tmp/public ]; then
    mkdir -p /opt/planka/.tmp
    ln -s ../public /opt/planka/.tmp/public
    planka_service_repaired=1
  fi
  if [ "$planka_service_repaired" == 1 ]; then
    systemctl daemon-reload
    systemctl restart planka
    msg_ok "Repaired Service"
  fi

  if check_for_gh_release "planka" "plankanban/planka"; then
    msg_info "Stopping Service"
    systemctl stop planka
    msg_ok "Stopped Service"

    msg_info "Backing up data"
    BK="/opt/planka-backup"
    mkdir -p "$BK"/{favicons,user-avatars,background-images,attachments}
    [ -f /opt/planka/.env ] && mv /opt/planka/.env "$BK"/
    # Support both old (pre-v2) and new (v2) directory layouts
    if [ -d /opt/planka/data/protected ]; then
      [ -d /opt/planka/data/protected/favicons ] && cp -a /opt/planka/data/protected/favicons/. "$BK/favicons/"
      [ -d /opt/planka/data/protected/user-avatars ] && cp -a /opt/planka/data/protected/user-avatars/. "$BK/user-avatars/"
      [ -d /opt/planka/data/protected/background-images ] && cp -a /opt/planka/data/protected/background-images/. "$BK/background-images/"
      [ -d /opt/planka/data/private/attachments ] && cp -a /opt/planka/data/private/attachments/. "$BK/attachments/"
    else
      [ -d /opt/planka/public/favicons ] && cp -a /opt/planka/public/favicons/. "$BK/favicons/"
      [ -d /opt/planka/public/user-avatars ] && cp -a /opt/planka/public/user-avatars/. "$BK/user-avatars/"
      [ -d /opt/planka/public/background-images ] && cp -a /opt/planka/public/background-images/. "$BK/background-images/"
      [ -d /opt/planka/private/attachments ] && cp -a /opt/planka/private/attachments/. "$BK/attachments/"
    fi
    rm -rf /opt/planka
    msg_ok "Backed up data"

    fetch_and_deploy_gh_release "planka" "plankanban/planka" "prebuild" "latest" "/opt/planka" "planka-prebuild.zip"
    NODE_VERSION="24" setup_nodejs

    msg_info "Update Frontend"
    cd /opt/planka
    $STD npm install
    msg_ok "Updated Frontend"

    msg_info "Restoring data"
    [ -f "$BK/.env" ] && mv "$BK/.env" /opt/planka/.env
    # Planka v2 uses unified data directory structure
    mkdir -p /opt/planka/data/protected/{favicons,user-avatars,background-images} /opt/planka/data/private/attachments
    [ -d "$BK/favicons" ] && cp -a "$BK/favicons/." /opt/planka/data/protected/favicons/
    [ -d "$BK/user-avatars" ] && cp -a "$BK/user-avatars/." /opt/planka/data/protected/user-avatars/
    [ -d "$BK/background-images" ] && cp -a "$BK/background-images/." /opt/planka/data/protected/background-images/
    [ -d "$BK/attachments" ] && cp -a "$BK/attachments/." /opt/planka/data/private/attachments/
    rm -rf "$BK"
    msg_ok "Restored data"

    msg_info "Migrate Database"
    cd /opt/planka
    $STD npm run db:upgrade
    $STD npm run db:migrate
    msg_ok "Migrated Database"

    # Fresh prebuild deploys have no .tmp yet; production Sails resolves
    # the public path under .tmp, so link it before starting the service.
    if [ -d /opt/planka/public ] && [ ! -e /opt/planka/.tmp/public ]; then
      mkdir -p /opt/planka/.tmp
      ln -s ../public /opt/planka/.tmp/public
    fi

    msg_info "Starting Service"
    systemctl start planka
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:1337${CL}"
