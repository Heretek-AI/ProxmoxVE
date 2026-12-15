#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

APP="Gufo"
var_tags="${var_tags:-ai;llm;inference;rocm}"
var_cpu="${var_cpu:-8}"
var_ram="${var_ram:-49152}"
var_disk="${var_disk:-120}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  # The service runs as root, so no group remapping is needed. Warn only
  # when the GPU device nodes are missing inside the container.
  if [[ ! -e /dev/kfd ]]; then
    msg_warn "Warning: /dev/kfd is missing inside the container; Gufo needs GPU passthrough for ROCm"
  fi
  if ! ls /dev/dri/renderD* >/dev/null 2>&1; then
    msg_warn "Warning: no /dev/dri/renderD* node found inside the container; Gufo needs GPU passthrough for ROCm"
  fi

  # Tap installs keep tap-pkg.func inside the container at install time.
  # A tap tree can remain after install rejected it (binary load check)
  # and selected Nix, so tree presence alone does not mean tap is the
  # active backend. The active backend is where /usr/local/bin/gufo --
  # the service ExecStart -- resolves: only take the tap update path
  # when it points at the tap binary. TAP_ROOT is set before sourcing
  # because tap-pkg.func defaults it to /opt at source time.
  if [[ -s /usr/local/lib/heretek/tap-pkg.func && -x /opt/gufo-tap/gufo/current/bin/gufo \
    && "$(readlink -f /usr/local/bin/gufo 2>/dev/null)" == "$(readlink -f /opt/gufo-tap/gufo/current/bin/gufo 2>/dev/null)" ]]; then
    export TAP_ROOT="${TAP_ROOT:-/opt/gufo-tap}"
    # shellcheck disable=SC1091
    source /usr/local/lib/heretek/tap-pkg.func
    msg_info "Updating ${APP} from the Heretek tap"
    if tap_pkg_update rocm-runtime && tap_pkg_update gufo; then
      mkdir -p "${TAP_ROOT}/gufo/current/lib"
      cp -a "${TAP_ROOT}/rocm-runtime/current/lib/." "${TAP_ROOT}/gufo/current/lib/"
      ln -sf "${TAP_ROOT}/gufo/current/bin/gufo" /usr/local/bin/gufo
      echo "tap" >"${HOME:-/root}/.gufo"
      msg_ok "Updated ${APP}"
      msg_info "Restarting Service"
      systemctl restart gufo
      msg_ok "Restarted Service"
      msg_ok "Updated successfully!"
      exit
    fi
    msg_error "Tap update failed; keeping the current ${APP} install"
    exit 1
  fi

  if [[ ! -x /usr/local/bin/gufo-build ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "gufo" "gufo-org/gufo"; then
    msg_info "Building ${APP} ${CHECK_UPDATE_RELEASE} (can take a while if not cached)"
    $STD /usr/local/bin/gufo-build "$CHECK_UPDATE_RELEASE"
    msg_ok "Built ${APP} ${CHECK_UPDATE_RELEASE}"

    msg_info "Restarting Service"
    systemctl restart gufo
    msg_ok "Restarted Service"

    msg_info "Removing Old Builds"
    $STD /nix/var/nix/profiles/default/bin/nix-collect-garbage -d
    msg_ok "Removed Old Builds"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API (after the model download finishes):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080/v1${CL}"
echo -e "${INFO}${YW} Gufo ignores API keys; any Bearer token is accepted (no key is generated).${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/gufo/gufo.env${CL}"
