#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://opentelemetry.io/docs/collector/ | Github: https://github.com/open-telemetry/opentelemetry-collector

APP="OpenTelemetry Collector"
var_tags="${var_tags:-monitoring;telemetry;observability}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("opentelemetrycollector-install"); set the slug explicitly
# AFTER variables() so core always resolves install/otel-collector-install.sh
# (cf. ct/albyhub.sh, ct/keto.sh pattern).
NSAPP="otel-collector"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -x /usr/bin/otelcol-contrib ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if check_for_gh_release "otel-collector" "open-telemetry/opentelemetry-collector-releases"; then
    # apt keeps the existing /etc/otelcol-contrib/*.conf conffiles by
    # default (DPKG_FORCE_CONFOLD is only set by the deploy helper when
    # explicitly requested, so it stays unset here); the package enable
    # plus the core helper's service handling bring the updated binary up.
    msg_info "Updating ${APP}"
    if ! fetch_and_deploy_gh_release "otel-collector" "open-telemetry/opentelemetry-collector-releases" "binary" "latest" "/opt/otel-collector" "otelcol-contrib_*_linux_$(arch_resolve).deb"; then
      msg_error "Failed to update ${APP}; the previous installation and configuration were left in place."
      exit 1
    fi
    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}No web UI. Receivers listen per /etc/otelcol-contrib/config.yaml:${CL}"
echo -e "${INFO}${YW}OTLP gRPC ${IP}:4317, OTLP HTTP ${IP}:4318, internal metrics ${IP}:8888, health check ${IP}:13133${CL}"
