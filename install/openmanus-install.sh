#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/FoundationAgents/OpenManus

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/openmanus"
STATE_DIR="/var/lib/openmanus"
CONFIG_FILE="${STATE_DIR}/config.toml"
VENV_DIR="${APP_DIR}/.venv"

# OpenManus is primarily an interactive CLI framework (`python main.py`
# prompts on stdin). The only headless server upstream ships is the
# experimental A2A protocol server in protocol/a2a/app (port 10000,
# non-streaming; protocol/a2a/app/README.md), so that is what this
# installer serves as a systemd service. Two defects on upstream main
# (3309bf4, 2026-08-16) prevent it from starting, and the installer
# works around both - loudly, and fail-closed:
#
# 1. protocol/a2a/app/main.py imports _BROWSER_DESCRIPTION from
#    app.tool.browser_use_tool, a module deleted when browsing moved
#    to the Browser Use CLI MCP server (2026-08-15 refactor). The
#    module import dies before run_server() starts. Upstream PR #1475
#    fixes exactly this but is unmerged, so om_patch_a2a_main applies
#    the same one-hunk change locally and refuses to continue if the
#    expected import is not found verbatim.
# 2. Dependency triangle: requirements.txt pins pydantic~=2.10.6 and
#    mcp~=1.5.0; upstream's A2A README requires a2a-sdk==0.2.5, which
#    needs pydantic>=2.11.3; pydantic 2.14 removes an internal helper
#    mcp 1.5.0 imports. Installing requirements first, then
#    a2a-sdk==0.2.5, then pydantic==2.11.7 (the line satisfying both
#    a2a-sdk and mcp) is the sequence verified to import and serve.
#
# Additionally app/config.py crashes at import unless config.toml
# carries a [daytona] section (bare DaytonaSettings() requires
# daytona_api_key), so the generated template appends one with an
# empty placeholder key; Daytona sandbox tools stay unused until the
# operator sets a real key. No real secret is ever written by this
# installer: the [llm] api_key stays upstream's YOUR_API_KEY
# placeholder for the operator to replace.
OPENMANUS_SHA="3309bf4e416fb1c74b008f3e86494439a31bad53"
A2A_SDK_VERSION="0.2.5"
PYDANTIC_VERSION="2.11.7"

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
  $STD uv pip install -p "${VENV_DIR}/bin/python" -r "${APP_DIR}/requirements.txt"
  $STD uv pip install -p "${VENV_DIR}/bin/python" "a2a-sdk==${A2A_SDK_VERSION}"
  $STD uv pip install -p "${VENV_DIR}/bin/python" "pydantic==${PYDANTIC_VERSION}"
}

om_link_state() {
  # Upstream resolves config/config.toml, workspace/ and logs/ from
  # the project root, so all three become symlinks into STATE_DIR:
  # the code tree stays root-owned, and code updates never touch the
  # operator's config.toml (LLM keys), workspace files or logs.
  if [[ -e "${APP_DIR}/config/config.toml" || -L "${APP_DIR}/config/config.toml" ]]; then
    rm -rf "${APP_DIR:?}/config/config.toml"
  fi
  ln -s "${CONFIG_FILE}" "${APP_DIR}/config/config.toml"
  if [[ -e "${APP_DIR}/workspace" || -L "${APP_DIR}/workspace" ]]; then
    rm -rf "${APP_DIR:?}/workspace"
  fi
  ln -s "${STATE_DIR}/workspace" "${APP_DIR}/workspace"
  if [[ -e "${APP_DIR}/logs" || -L "${APP_DIR}/logs" ]]; then
    rm -rf "${APP_DIR:?}/logs"
  fi
  ln -s "${STATE_DIR}/logs" "${APP_DIR}/logs"
}

om_probe_agent_card() {
  curl -fsS --max-time 3 "http://127.0.0.1:10000/.well-known/agent.json" >/dev/null 2>&1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  chromium \
  curl \
  git \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating OpenManus User"
if ! id openmanus >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${STATE_DIR}" --create-home --shell /usr/sbin/nologin openmanus
fi
msg_ok "Created OpenManus User"

# Python 3.12 via uv managed interpreter (upstream README's documented
# version), rooted under APP_DIR so the hardened unit can execute it
# (ProtectHome); setup_uv is the core helper the freqtrade pair uses.
UV_PYTHON_INSTALL_DIR="${APP_DIR}/uv-python" PYTHON_VERSION="3.12" setup_uv

msg_info "Installing OpenManus (${OPENMANUS_SHA})"
install -d -m 0755 "${APP_DIR}"
git init -q "${APP_DIR}"
git -C "${APP_DIR}" remote add origin "https://github.com/FoundationAgents/OpenManus.git"
git -C "${APP_DIR}" fetch -q --depth 1 origin "${OPENMANUS_SHA}"
git -C "${APP_DIR}" checkout -q FETCH_HEAD
actual_sha="$(git -C "${APP_DIR}" rev-parse HEAD)"
if [[ "${actual_sha}" != "${OPENMANUS_SHA}" ]]; then
  msg_error "Cloned OpenManus is at ${actual_sha}, expected pinned ${OPENMANUS_SHA}"
  exit 1
fi
printf '%s\n' "${OPENMANUS_SHA}" >"${APP_DIR}/VERSION"
msg_ok "Installed OpenManus source"

msg_info "Patching A2A entry point (upstream PR #1475 equivalent)"
if ! om_patch_a2a_main "${APP_DIR}/protocol/a2a/app/main.py"; then
  msg_error "Could not patch protocol/a2a/app/main.py (upstream layout changed?) - refusing to install a server that cannot start"
  exit 1
fi
msg_ok "Patched A2A entry point"

msg_info "Installing Python Dependencies (Patience)"
UV_PYTHON_INSTALL_DIR="${APP_DIR}/uv-python" $STD uv venv --clear "${VENV_DIR}"
om_install_deps
if [[ ! -x "${VENV_DIR}/bin/python" ]]; then
  msg_error "Virtual environment python missing after dependency install; refusing to start"
  exit 1
fi
msg_ok "Installed Python Dependencies"

msg_info "Configuring OpenManus"
install -d -m 0750 -o openmanus -g openmanus "${STATE_DIR}/workspace" "${STATE_DIR}/logs"
if [[ -f "${APP_DIR}/workspace/example.txt" && ! -f "${STATE_DIR}/workspace/example.txt" ]]; then
  cp "${APP_DIR}/workspace/example.txt" "${STATE_DIR}/workspace/example.txt"
fi
# Create the config at mode 0600 BEFORE writing it: a plain
# redirection would create it world-readable under the inherited
# umask until a later chmod. The template is upstream's own example
# (placeholder YOUR_API_KEY only - replace it with your real LLM key
# in [llm] / [llm.vision]) plus the [daytona] section app/config.py
# requires at import time (empty key = Daytona tools unused).
if [[ ! -f "${CONFIG_FILE}" ]]; then
  install -d -m 0750 -o openmanus -g openmanus "${STATE_DIR}"
  install -m 0600 -o openmanus -g openmanus /dev/null "${CONFIG_FILE}"
  cat "${APP_DIR}/config/config.example.toml" >"${CONFIG_FILE}"
  cat >>"${CONFIG_FILE}" <<'EOF'

# Added by the OpenManus LXC installer: app/config.py requires a
# [daytona] section at import time. The empty key keeps the optional
# Daytona sandbox tools unused; set a real key only if you enable
# the Daytona sandbox in upstream's configuration.
[daytona]
daytona_api_key = ""
EOF
  chown openmanus:openmanus "${CONFIG_FILE}"
  chmod 0600 "${CONFIG_FILE}"
fi
om_link_state
chown -R openmanus:openmanus "${STATE_DIR}"
chmod 0750 "${STATE_DIR}"
chmod 0600 "${CONFIG_FILE}"
# The code tree and venv stay root-owned and read-only for the
# service (ProtectSystem=strict below); only STATE_DIR is writable.
# The venv interpreter must be executable by the service user.
chmod 0755 "${APP_DIR}" "${APP_DIR}/.venv" "${APP_DIR}/uv-python" 2>/dev/null || true
msg_ok "Created Configuration"

msg_info "Creating Credentials File"
install -m 0600 /dev/null /root/openmanus-credentials
cat <<EOF >/root/openmanus-credentials
OpenManus (A2A server) - operator notes
=======================================
Config: ${CONFIG_FILE} (mode 0600, owned by the openmanus user)
Workspace (agent files): ${STATE_DIR}/workspace
Logs: journalctl -u openmanus -f

No secret is generated or stored by the installer. Before the agent
can answer tasks, replace the YOUR_API_KEY placeholders in
${CONFIG_FILE} with your own LLM API key ([llm] and [llm.vision]),
then restart: systemctl restart openmanus

The A2A server binds 127.0.0.1:10000 inside this container and has
NO authentication of its own: anyone able to send it a task gets an
agent with bash, python-execute and file-editor tools running as
the openmanus user. Reach it via an SSH tunnel or an authenticated
TLS reverse proxy. Only bind it to a LAN interface (edit --host in
/etc/systemd/system/openmanus.service) on a trusted network you
control, and never port-forward port 10000 to the internet.
EOF
chmod 0600 /root/openmanus-credentials
msg_ok "Created Credentials File"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/openmanus.service
[Unit]
Description=OpenManus A2A Agent Server (experimental upstream protocol server)
Documentation=https://github.com/FoundationAgents/OpenManus/blob/main/protocol/a2a/app/README.md
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=openmanus
Group=openmanus
WorkingDirectory=/opt/openmanus
Environment=HOME=/var/lib/openmanus
Environment=PYTHONUNBUFFERED=1
Environment=PATH=/opt/openmanus/.venv/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/opt/openmanus/.venv/bin/python -m protocol.a2a.app.main --host 127.0.0.1 --port 10000
Restart=on-failure
RestartSec=10
SyslogIdentifier=openmanus
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/openmanus
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now openmanus
msg_ok "Created Service"

msg_info "Checking A2A Agent Card"
agent_card_ready=0
for attempt in $(seq 1 30); do
  if om_probe_agent_card; then
    agent_card_ready=1
    break
  fi
  sleep 2
done
if [[ "${agent_card_ready}" -ne 1 ]]; then
  msg_error "OpenManus A2A server did not serve /.well-known/agent.json on 127.0.0.1:10000 - check journalctl -u openmanus"
  exit 1
fi
msg_ok "OpenManus A2A server responding on port 10000 (container-localhost)"

motd_ssh
customize
cleanup_lxc
