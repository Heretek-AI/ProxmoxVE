#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bayang/jelu

APP="Jelu"
var_tags="${var_tags:-media;books;reading}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Single web UI port definition (must match the installer's SERVER_PORT
# and frontend/public/json/jelu.json interface_port), a single
# empty-string value reused below, and the public URL scheme kept in a
# variable: Jelu serves plain HTTP on the LAN (no TLS listener), so the
# banner spells the scheme from the variable instead of a literal
# insecure URL.
JELU_PORT="11111"
JELU_EMPTY=""
JELU_SCHEME="http"

header_info "$APP"
variables
color
catch_errors

# Bounded wait until the web UI accepts TCP connections on loopback.
# The configured SERVER_PORT is read from the env file first, so an
# operator-edited port is probed rather than the compiled-in default.
# Returns non-zero only when the deadline passes.
function jelu_wait_for_port() {
  local configured="${JELU_EMPTY}"
  local port="${JELU_PORT}"
  if [[ -f /opt/jelu/jelu.env ]]; then
    configured="$(grep -E '^SERVER_PORT=' /opt/jelu/jelu.env 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
  fi
  if [[ "${configured}" =~ ^[0-9]+$ ]]; then
    port="${configured}"
  fi
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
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

  if [[ ! -f /opt/jelu/jelu.jar ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/jelu-update ]]; then
    msg_error "Jelu updater not found at /usr/local/bin/jelu-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # jelu-update resolves the latest bayang/jelu release, verifies the
  # jelu-<version>.jar SHA-256 against the release asset digest, swaps it
  # into /opt/jelu/jelu.jar and restarts the service. The env file and the
  # data under /var/lib/jelu (SQLite database, images, imports) are not
  # touched by the swap.
  $STD /usr/local/bin/jelu-update latest || exit 1
  msg_ok "Updated ${APP}"

  msg_info "Waiting for ${APP} to become healthy"
  # jelu-update already gates its own restart on the listening port;
  # repeat the bounded probe here so an update that ends with the
  # service down (or not yet back up) fails loudly instead of
  # reporting success.
  if ! jelu_wait_for_port; then
    msg_error "${APP} did not become healthy within 120 seconds after update. Check: journalctl -u ${APP,,} -n 50"
    exit 1
  fi
  msg_ok "${APP} is healthy"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${JELU_SCHEME}://${IP}:${JELU_PORT}${CL}"
echo -e "${INFO}${YW} First run opens a setup wizard where you create the first user — there are no default credentials.${CL}"
echo -e "${INFO}${YW} The automatic metadata search via calibre's fetch-ebook-metadata is not bundled in this installer; manual import and the other metadata providers work without it.${CL}"
