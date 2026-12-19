#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://prometheus.io/ | Github: https://github.com/prometheus/pushgateway

APP="Prometheus Pushgateway"
var_tags="${var_tags:-monitoring;prometheus}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-2}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/prometheus-pushgateway-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="prometheus-pushgateway"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -f /opt/prometheus_pushgateway/pushgateway ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  if check_for_gh_release "prometheus-pushgateway" "prometheus/pushgateway"; then
    # Preserve the previous installation BEFORE stopping or deploying.
    # The deploy helper wipes the target (CLEAN_INSTALL=1) before
    # copying the new payload in, so a placement failure after that
    # wipe returns 252 with an empty target: restarting alone cannot
    # recover the service, which needs the pushgateway binary. A
    # failed snapshot aborts the update with the service untouched.
    BACKUP_DIR="$(mktemp -d)" || {
      msg_error "Could not create a backup directory for the previous ${APP} installation; update aborted, service left running"
      exit 1
    }
    if ! cp -a /opt/prometheus_pushgateway/. "$BACKUP_DIR/"; then
      rm -rf "$BACKUP_DIR"
      msg_error "Failed to preserve the previous ${APP} installation; update aborted, service left running"
      exit 1
    fi

    msg_info "Stopping Service"
    systemctl stop prometheus-pushgateway
    msg_ok "Stopped Service"

    if ! CLEAN_INSTALL=1 fetch_and_deploy_gh_release "prometheus-pushgateway" "prometheus/pushgateway" "prebuild" "latest" "/opt/prometheus_pushgateway" "pushgateway-*linux-$(arch_resolve).tar.gz"; then
      msg_error "Failed to update ${APP}; restoring the previous installation."
      # Wipe whatever partial payload the failed deploy left, using the
      # same mountpoint-aware wipe the deploy itself performs, then put
      # the preserved installation back before restarting it.
      mkdir -p /opt/prometheus_pushgateway
      find /opt/prometheus_pushgateway -mindepth 1 \( -type d -exec mountpoint -q {} \; -prune \) -o -print0 | xargs -0 -r rm -rf --
      if ! cp -a "$BACKUP_DIR/." /opt/prometheus_pushgateway/ ||
        [[ ! -f /opt/prometheus_pushgateway/pushgateway ]]; then
        # Keep the snapshot: it may be the only copy of the previous
        # installation left for manual recovery (e.g. target fs full).
        msg_error "Failed to restore the previous ${APP} installation; service not restarted with a partial install. Previous installation preserved at $BACKUP_DIR"
        exit 1
      fi
      rm -rf "$BACKUP_DIR"
      msg_error "Previous ${APP} installation restored; restarting service."
      systemctl start prometheus-pushgateway
      exit 1
    fi
    rm -rf "$BACKUP_DIR"

    msg_info "Starting Service"
    systemctl start prometheus-pushgateway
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
echo -e "${GATEWAY}${BGN}${IP}:9091${CL}"
