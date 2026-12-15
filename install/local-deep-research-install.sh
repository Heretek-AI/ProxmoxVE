#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/LearningCircuit/local-deep-research

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/local-deep-research"
VENV_DIR="${APP_DIR}/.venv"
STATE_DIR="/var/lib/local-deep-research"
CONFIG_FILE="${STATE_DIR}/local-deep-research.env"
NLTK_DATA_DIR="${STATE_DIR}/nltk_data"

# Local Deep Research (LDR) is a Python research assistant whose
# documented installs are: the official Docker image / Docker Compose
# stack, or the PyPI package (docs/install-pip.md: `pip install
# local-deep-research`, then `ldr-web` serves the web UI on port 5000).
# Upstream prefers Docker because it bundles Ollama + SearXNG and the
# system libraries, but the pip path is the documented native install,
# and it is what this LXC uses (no Docker-in-LXC): uv provides a pinned
# Python 3.13 interpreter and venv under /opt, and LDR runs as a
# hardened systemd service. The venv is ~7 GB on disk (torch,
# sentence-transformers, crawl4ai, playwright, ...); the update path
# therefore stages the replacement venv beside the live one.
#
# Nothing here is configured for you beyond reaching the login page:
#   - No LLM is bundled or configured. llm.model has no default since
#     v1.6.3 (research fails with a clear error until you pick one in
#     Settings -> LLM). Point LDR at an existing Ollama / llama.cpp /
#     LM Studio endpoint or a cloud provider in the web UI, or set
#     LDR_LLM_* variables in CONFIG_FILE. LLM API keys are never
#     generated or committed by this installer; per upstream docs they
#     belong in per-user settings or LDR_* environment variables.
#   - No search engine key is needed for the built-in free engines
#     (arXiv, PubMed, Wikipedia, Semantic Scholar, ...). SearXNG is
#     the recommended self-hosted engine but is NOT installed here;
#     upstream's pip guide runs it separately (its own Docker host).
#     To use one, set
#     LDR_SEARCH_ENGINE_WEB_SEARXNG_DEFAULT_PARAMS_INSTANCE_URL in
#     CONFIG_FILE - pinning the URL through the environment also
#     satisfies upstream's private-engine-URL protection (v1.10.3+).
#   - No account or password is created. LDR creates per-user
#     SQLCipher databases encrypted with a key derived from each
#     user's password, so register the first account in the web UI.
#     Disable open registration after that (LDR_APP_ALLOW_REGISTRATIONS
#     or Settings) unless this container sits on a trusted network.
#
# LDR reads only its process environment (rendered here from
# CONFIG_FILE by the unit's EnvironmentFile=); it never loads a .env
# file itself. Keep CONFIG_FILE out of any directory crawl4ai's
# import-time load_dotenv() can reach (see upstream
# docs/env_configuration.md) - it lives in STATE_DIR, never next to
# the venv under /opt.
LDR_VERSION="2.0.7"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  fonts-noto-cjk \
  fonts-noto-color-emoji \
  jq \
  libcairo2 \
  libffi-dev \
  libgdk-pixbuf-2.0-0 \
  libglib2.0-0 \
  libpango-1.0-0 \
  libpangocairo-1.0-0 \
  libsqlcipher-dev \
  openssl \
  shared-mime-info \
  sqlcipher
msg_ok "Installed Dependencies"

msg_info "Creating Local Deep Research User"
if ! id local-deep-research >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${STATE_DIR}" --create-home --shell /usr/sbin/nologin local-deep-research
fi
msg_ok "Created Local Deep Research User"

# Python 3.13 via uv managed interpreter (upstream requires >=3.12,<3.15;
# its Docker image ships 3.14, but the PyPI wheels used here are verified
# on 3.13). UV_PYTHON_INSTALL_DIR roots the interpreter under APP_DIR so
# the hardened unit can execute it (ProtectHome); setup_uv is the core
# helper the freqtrade pair uses.
UV_PYTHON_INSTALL_DIR="${APP_DIR}/uv-python" PYTHON_VERSION="3.13" setup_uv

msg_info "Installing Local Deep Research ${LDR_VERSION}"
install -d -m 0755 "${APP_DIR}"
UV_PYTHON_INSTALL_DIR="${APP_DIR}/uv-python" $STD uv venv --clear "${VENV_DIR}"
$STD uv pip install -p "${VENV_DIR}/bin/python" "local-deep-research==${LDR_VERSION}"
if ! "${VENV_DIR}/bin/python" -c "import importlib.metadata, sys; sys.exit(0 if importlib.metadata.version('local-deep-research') == '${LDR_VERSION}' else 1)"; then
  msg_error "Installed Local Deep Research does not report version ${LDR_VERSION}; refusing to start"
  exit 1
fi
printf '%s\n' "${LDR_VERSION}" >"${APP_DIR}/VERSION"
msg_ok "Installed Local Deep Research ${LDR_VERSION}"

# NLTK corpora for document-upload parsing. Upstream's pip guide runs
# these downloads as the server user (the data installs into that
# user's ~/nltk_data); here the service account is nologin and state
# lives in STATE_DIR, so download explicitly into NLTK_DATA_DIR and
# point the unit at it with NLTK_DATA=. Without the data, uploads of
# doc/docx/epub/html/md/odt/pptx/xlsx/... are refused (research itself
# is unaffected). The official Docker image ships the same data.
msg_info "Downloading NLTK Data"
install -d -m 0750 -o local-deep-research -g local-deep-research "${NLTK_DATA_DIR}"
runuser -u local-deep-research -- env HOME="${STATE_DIR}" \
  "${VENV_DIR}/bin/python" -m nltk.downloader -d "${NLTK_DATA_DIR}" punkt_tab averaged_perceptron_tagger_eng
msg_ok "Downloaded NLTK Data"

msg_info "Configuring Local Deep Research"
install -d -m 0750 -o local-deep-research -g local-deep-research "${STATE_DIR}"
# Create the environment file at mode 0600 BEFORE writing it: a plain
# redirection would create it world-readable under the inherited umask
# until a later chmod, and this file is where operators put LLM keys.
# Everything written now is a non-secret bind/env default; add real
# LDR_* keys yourself (empty values are treated as unset by LDR).
if [[ ! -f "${CONFIG_FILE}" ]]; then
  install -m 0600 -o local-deep-research -g local-deep-research /dev/null "${CONFIG_FILE}"
  cat >"${CONFIG_FILE}" <<EOF
# Local Deep Research - operator configuration (mode 0600)
# Loaded by systemd EnvironmentFile=; LDR reads only its process
# environment. Non-empty LDR_* values override and lock the matching
# web-UI setting until removed, so prefer the web UI (Settings) for
# anything you may want to change later, and put only secrets here.
LDR_WEB_HOST=0.0.0.0
LDR_WEB_PORT=5000
LDR_DATA_DIR=${STATE_DIR}
HF_HUB_CACHE=${STATE_DIR}/cache/huggingface/hub
NLTK_DATA=${NLTK_DATA_DIR}
# First-run: register the first account in the web UI, then uncomment:
# LDR_APP_ALLOW_REGISTRATIONS=false
# LLM (configure in the web UI, or lock here - never commit real keys):
# LDR_LLM_PROVIDER=ollama
# LDR_LLM_OLLAMA_URL=http://<your-ollama-host>:11434
# LDR_LLM_MODEL=<model-name>
# LDR_LLM_OPENAI_API_KEY=<your-key>
# LDR_LLM_ANTHROPIC_API_KEY=<your-key>
# Self-hosted SearXNG (optional; not installed by this script - pinning
# the URL here also approves the private/localhost engine address):
# LDR_SEARCH_ENGINE_WEB_SEARXNG_DEFAULT_PARAMS_INSTANCE_URL=http://<searxng-host>:8080
EOF
  chown local-deep-research:local-deep-research "${CONFIG_FILE}"
  chmod 0600 "${CONFIG_FILE}"
fi
install -d -m 0750 -o local-deep-research -g local-deep-research \
  "${STATE_DIR}/cache" "${STATE_DIR}/encrypted_databases" \
  "${STATE_DIR}/logs" "${STATE_DIR}/research_outputs"
chown -R local-deep-research:local-deep-research "${STATE_DIR}"
chmod 0750 "${STATE_DIR}"
chmod 0600 "${CONFIG_FILE}"
# The code tree and venv stay root-owned; the service only executes
# them (ProtectSystem=strict below) and writes STATE_DIR.
chmod 0755 "${APP_DIR}" "${APP_DIR}/.venv" "${APP_DIR}/uv-python" 2>/dev/null || true
msg_ok "Created Configuration"

msg_info "Creating Operator Notes"
install -m 0600 /dev/null /root/local-deep-research-credentials
cat <<EOF >/root/local-deep-research-credentials
Local Deep Research - operator notes
====================================
Web UI: http://<container-ip>:5000 (first run: register the first account;
there is no installer-created credential - the account password derives
the encryption key for that user's SQLCipher database)
Config (mode 0600): ${CONFIG_FILE}
Data (encrypted per-user databases, research outputs, cache, logs): ${STATE_DIR}
Logs: journalctl -u local-deep-research -f

No LLM is configured by the installer. In the web UI (Settings -> LLM)
pick a provider and model - an existing Ollama / llama.cpp / LM Studio
endpoint on your network, or a cloud provider with your own API key -
or set LDR_LLM_* variables in ${CONFIG_FILE} and restart:
  systemctl restart local-deep-research
After registering, disable open registration unless this container is
on a trusted network only: Settings, or LDR_APP_ALLOW_REGISTRATIONS=false
in ${CONFIG_FILE}. Put the web UI behind a TLS reverse proxy before
exposing it beyond a trusted LAN.
EOF
chmod 0600 /root/local-deep-research-credentials
msg_ok "Created Operator Notes"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/local-deep-research.service <<EOF
[Unit]
Description=Local Deep Research (AI research assistant)
Documentation=https://github.com/LearningCircuit/local-deep-research
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=local-deep-research
Group=local-deep-research
WorkingDirectory=${STATE_DIR}
EnvironmentFile=${CONFIG_FILE}
Environment=HOME=${STATE_DIR}
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=${VENV_DIR}/bin/ldr-web
Restart=on-failure
RestartSec=10
TimeoutStopSec=60
SyslogIdentifier=local-deep-research
UMask=0027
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
ReadWritePaths=${STATE_DIR}
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Starting Local Deep Research Service"
$STD systemctl enable --now local-deep-research
msg_ok "Started Local Deep Research Service"

# Bounded health probe on upstream's own endpoint (the same one its
# Docker HEALTHCHECK uses). LDR binds 0.0.0.0:5000 via CONFIG_FILE;
# reaching /api/v1/health proves the service started - it does not
# prove any LLM is configured, and research will fail until one is.
msg_info "Waiting for Local Deep Research to answer on port 5000"
ldr_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --max-time 3 http://127.0.0.1:5000/api/v1/health >/dev/null 2>&1; then
    ldr_ready=1
    break
  fi
  sleep 3
done
if [[ "${ldr_ready}" != "1" ]]; then
  msg_error "Local Deep Research did not become ready (check: journalctl -u local-deep-research -n 50)"
  exit 1
fi
msg_ok "Local Deep Research is ready"

motd_ssh
customize
cleanup_lxc
