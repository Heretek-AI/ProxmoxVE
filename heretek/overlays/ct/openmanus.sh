#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/FoundationAgents/OpenManus

APP="OpenManus"
var_tags="${var_tags:-ai;agents;llm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="openmanus"
var_install="${NSAPP}-install"
color
catch_errors

# OpenManus update recovery for the /usr/bin/update path: an update
# checks out the newest upstream main commit in place, reapplies the
# same A2A import patch and dependency pins as
# install/openmanus-install.sh (upstream main cannot start its A2A
# server without them - see the installer header), and only reports
# success once the restarted service serves its A2A agent card.
# Any failure rolls the checkout back to the SHA recorded in
# /opt/openmanus/VERSION and reinstalls its dependencies. State
# (config.toml with the operator's LLM keys, workspace/, logs/)
# lives in /var/lib/openmanus behind symlinks and is never touched.
_om_was_active=0
_om_service_stopped=0
om_restart_service_on_exit() {
  if [[ "$_om_service_stopped" == "1" && "$_om_was_active" == "1" ]]; then
    systemctl start openmanus >/dev/null 2>&1 || true
    _om_service_stopped=0
  fi
}
om_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the
  # nonzero subshell below before on_exit runs; disable it first.
  set +e
  om_restart_service_on_exit
  (exit "$ec")
  on_exit
}

om_probe_agent_card() {
  curl -fsS --max-time 3 "http://127.0.0.1:10000/.well-known/agent.json" >/dev/null 2>&1
}

om_patch_a2a_main() {
  local target="$1"
  python3 - "${target}" <<'PYEOF'
import sys

path = sys.argv[1]
with open(path) as fh:
    src = fh.read()

dead_import = "from app.tool.browser_use_tool import _BROWSER_DESCRIPTION\n"
replacement = (
    "# Browser skill description advertised in the agent card. Browsing is\n"
    "# provided by the Browser Use CLI 3.0 MCP server, so the card describes\n"
    "# those tools instead of the removed local browser_use_tool module.\n"
    "# (Same fix as upstream FoundationAgents/OpenManus PR #1475, applied\n"
    "# here because that PR is unmerged and main cannot start without it.)\n"
    '_BROWSER_DESCRIPTION = """Web browsing tool backed by the Browser Use CLI 3.0 MCP server.\n'
    "* `browser_exec` runs Browser Use CLI 3.0 Python snippets inside the persistent browser session\n"
    "* `browser_screenshot` captures the current page when visual context is needed\n"
    "* The browser session stays alive across calls until it is explicitly closed\n"
    "* Use this when you need to browse websites, fill forms, click buttons, or extract content\n"
    '"""\n'
)

if dead_import in src:
    if src.count(dead_import) != 1:
        sys.exit("expected exactly one dead browser_use_tool import")
    src = src.replace(dead_import, replacement)
elif "_BROWSER_DESCRIPTION = " in src:
    pass  # already patched, or upstream merged an equivalent fix
else:
    sys.exit("neither the dead browser_use_tool import nor a patched "
             "_BROWSER_DESCRIPTION block was found; refusing to guess")

with open(path, "w") as fh:
    fh.write(src)
PYEOF
}

om_install_deps() {
  $STD uv pip install -p /opt/openmanus/.venv/bin/python -r /opt/openmanus/requirements.txt || return 1
  $STD uv pip install -p /opt/openmanus/.venv/bin/python "a2a-sdk==0.2.5" || return 1
  $STD uv pip install -p /opt/openmanus/.venv/bin/python "pydantic==2.11.7" || return 1
}

om_link_state() {
  if [[ -e /opt/openmanus/config/config.toml || -L /opt/openmanus/config/config.toml ]]; then
    rm -rf /opt/openmanus/config/config.toml
  fi
  ln -s /var/lib/openmanus/config.toml /opt/openmanus/config/config.toml || return 1
  if [[ -e /opt/openmanus/workspace || -L /opt/openmanus/workspace ]]; then
    rm -rf /opt/openmanus/workspace
  fi
  ln -s /var/lib/openmanus/workspace /opt/openmanus/workspace || return 1
  if [[ -e /opt/openmanus/logs || -L /opt/openmanus/logs ]]; then
    rm -rf /opt/openmanus/logs
  fi
  ln -s /var/lib/openmanus/logs /opt/openmanus/logs || return 1
}

om_checkout_and_patch() {
  local sha="$1"
  if [[ -L /opt/openmanus/config/config.toml ]]; then
    rm -f /opt/openmanus/config/config.toml
  fi
  if [[ -L /opt/openmanus/workspace ]]; then
    rm -f /opt/openmanus/workspace
  fi
  if [[ -L /opt/openmanus/logs ]]; then
    rm -f /opt/openmanus/logs
  fi
  git -C /opt/openmanus fetch -q --depth 1 origin "${sha}" || return 1
  git -C /opt/openmanus checkout -q FETCH_HEAD || return 1
  if [[ "$(git -C /opt/openmanus rev-parse HEAD)" != "${sha}" ]]; then
    return 1
  fi
  om_link_state || return 1
  om_patch_a2a_main /opt/openmanus/protocol/a2a/app/main.py || return 1
}

om_rollback() {
  local sha="$1"
  msg_info "Rolling back ${APP} to ${sha}"
  systemctl stop openmanus >/dev/null 2>&1 || true
  _om_service_stopped=1
  if ! om_checkout_and_patch "${sha}"; then
    msg_error "Rollback checkout to ${sha} failed - check git -C /opt/openmanus status and journalctl -u openmanus"
    return 1
  fi
  printf '%s\n' "${sha}" >/opt/openmanus/VERSION
  if ! om_install_deps; then
    msg_error "Rollback dependency install failed - check uv output above and journalctl -u openmanus"
    return 1
  fi
  if [[ "${_om_was_active}" -eq 1 ]]; then
    systemctl start openmanus || true
    _om_service_stopped=0
  fi
  msg_ok "Rolled back ${APP} to ${sha}"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/openmanus/.venv/bin/python || ! -f /opt/openmanus/protocol/a2a/app/main.py ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'om_exit_handler' EXIT
  _om_was_active=0
  if systemctl is-active --quiet openmanus; then
    _om_was_active=1
  fi

  local current_sha=""
  if [[ -f /opt/openmanus/VERSION ]]; then
    current_sha="$(tr -d '[:space:]' </opt/openmanus/VERSION)"
  fi
  if [[ ! "${current_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Cannot determine the installed OpenManus commit from /opt/openmanus/VERSION - aborting update, existing installation untouched"
    exit 1
  fi

  # Upstream publishes no release carrying the A2A server (v0.3.0
  # predates it), so the newest upstream main commit is the update
  # target - resolved before anything is touched, fail-closed.
  local latest_sha=""
  latest_sha="$(git ls-remote https://github.com/FoundationAgents/OpenManus.git refs/heads/main 2>/dev/null | awk 'NR == 1 {print $1}')"
  if [[ ! "${latest_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Could not resolve the latest upstream ${APP} main commit - aborting update, existing installation untouched"
    exit 1
  fi
  if [[ "${current_sha}" == "${latest_sha}" ]]; then
    msg_ok "${APP} is already at the latest upstream main (${latest_sha})"
    exit 0
  fi

  export PATH="/usr/local/bin:${PATH}"
  UV_PYTHON_INSTALL_DIR="/opt/openmanus/uv-python" PYTHON_VERSION="3.12" setup_uv

  # State (config.toml, workspace/, logs/) lives in
  # /var/lib/openmanus behind symlinks and survives the checkout;
  # the symlinks themselves are recreated by om_checkout_and_patch.
  if [[ "${_om_was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    systemctl stop openmanus
    _om_service_stopped=1
    msg_ok "Stopped Service"
  fi

  msg_info "Updating ${APP} to upstream main (${latest_sha})"
  if ! om_checkout_and_patch "${latest_sha}" || ! om_install_deps; then
    msg_error "Update to ${latest_sha} failed before activation"
    om_rollback "${current_sha}" || true
    exit 1
  fi
  printf '%s\n' "${latest_sha}" >/opt/openmanus/VERSION
  msg_ok "Updated ${APP} tree and dependencies"

  if [[ "${_om_was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start openmanus
    _om_service_stopped=0
    msg_ok "Started Service"
    local healthy=0
    local attempt
    for attempt in $(seq 1 30); do
      if om_probe_agent_card; then
        healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${healthy}" != "1" ]]; then
      msg_error "Updated ${APP} did not serve its A2A agent card - rolling back (check journalctl -u openmanus)"
      om_rollback "${current_sha}" || true
      exit 1
    fi
  else
    msg_ok "Service was not running and stays stopped"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /var/lib/openmanus/config.toml (holds your LLM API keys) before moving the container; see the OpenManus catalogue notes."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} The A2A server binds 127.0.0.1:10000 inside the container (no auth of its own). Set your LLM API key in /var/lib/openmanus/config.toml, restart openmanus, and reach it via SSH tunnel or an authenticated TLS reverse proxy - details in /root/openmanus-credentials. Logs: journalctl -u openmanus -f${CL}"
