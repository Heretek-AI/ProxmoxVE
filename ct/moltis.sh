#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/moltis-org/moltis

APP="Moltis"
var_tags="${var_tags:-ai;agent;assistant}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_moltis_version="${var_moltis_version:-}"

# Single port definition shared by the update probe below: the web UI
# port is also the factory probe port (frontend interface_port).
MOLTIS_PORT="13131"
MOLTIS_EMPTY=""

header_info "$APP"
variables
# Set the slug AFTER variables() so NSAPP/var_install always resolve to
# install/moltis-install.sh regardless of how variables() derives them.
NSAPP="moltis"
var_install="${NSAPP}-install"
color
catch_errors

# Bounded wait until the web UI accepts TCP connections on the
# loopback interface. Runs inside the container (install and update
# flows), so it probes the scheme-less host:port directly and never
# needs a TTY. Returns non-zero only when the deadline passes.
function moltis_wait_for_port() {
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if (exec 3<>"/dev/tcp/127.0.0.1/${MOLTIS_PORT}") 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/moltis/moltis ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "moltis" "moltis-org/moltis" "${var_moltis_version:-${MOLTIS_EMPTY}}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # moltis-update downloads and verifies the release before stopping the
    # service for the binary swap, and restarts it on failure.
    $STD /usr/local/bin/moltis-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start moltis
    msg_ok "Started Service"

    msg_info "Waiting for ${APP} to become healthy"
    if ! moltis_wait_for_port; then
      msg_error "${APP} did not become healthy within 120 seconds after update. Check: journalctl -u moltis -n 50"
      exit 1
    fi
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${MOLTIS_PORT}${CL}"
echo -e "${INFO}${YW} The web UI is served over HTTPS with a self-signed certificate. To trust the Moltis CA in your browser, download it from:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:13132/certs/ca.pem${CL}"

# Best-effort setup-code lookup: on first start the service may not have
# logged the code yet, and grep exits 1 on no match. Under the ERR trap
# (catch_errors) with pipefail that must not abort an otherwise completed
# install, so guard the whole pipeline and keep polling briefly. The
# match is case-insensitive with a tolerant separator and token charset
# so wording drift in the startup log cannot hide the code. Reading
# stdin is never required here (pct exec is given an empty stdin), so a
# missing code degrades to the manual journalctl hint below.
SETUP_CODE="${MOLTIS_EMPTY}"
for _ in $(seq 1 15); do
  SETUP_CODE=$(pct exec "$CTID" -- journalctl -u moltis --no-pager 2>/dev/null </dev/null | grep -oiP 'setup code[^A-Za-z0-9_-]*\K[A-Za-z0-9_-]+' | head -n 1 || true)
  [[ -n "$SETUP_CODE" ]] && break
  sleep 2
done
if [[ -n "$SETUP_CODE" ]]; then
  echo -e "${INFO}${YW} Setup code: ${BGN}${SETUP_CODE}${CL}"
  echo -e "${INFO}${YW} Enter this code in the web UI to set your password${CL}"
else
  echo -e "${INFO}${YW} Setup code: pct exec ${CTID} -- journalctl -u moltis --no-pager | grep -i 'setup code'${CL}"
fi
echo -e "${INFO}${YW} Config: /var/lib/moltis/.config/moltis/moltis.toml${CL}"
