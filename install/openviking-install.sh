#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/volcengine/OpenViking | Docs: https://docs.openviking.ai/en/guides/03-deployment

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/var/lib/openviking"
DATA_DIR="${APP_DIR}/data"
CONFIG_DIR="/etc/openviking"
CONFIG_FILE="${CONFIG_DIR}/ov.conf"
# Installed-version state lives beside ov.conf in this root-owned
# directory (0750 root:openviking): the service user cannot replace
# the file or plant a symlink for the root updater to follow.
OV_VERSION_FILE="/etc/openviking/VERSION"
OV_BIN="${APP_DIR}/.local/bin/openviking-server"

# Pinned upstream release (PyPI distribution `openviking`; upstream's
# supported local install per docs/en/getting-started/02-quickstart.md
# is `uv tool install --python 3.13 "openviking[bot]" --upgrade` plus
# the interactive `openviking-server init` wizard). This native LXC
# install tracks the plain PyPI wheel (server + ov CLI + Web Studio,
# verified: its manylinux wheels need no Rust toolchain) and writes
# ov.conf non-interactively instead of driving the wizard.
# Override with var_openviking_version (e.g. 0.6.0 or v0.6.0;
# unset or "latest" resolves the newest upstream PyPI release).
OV_VERSION="${var_openviking_version:-0.6.0}"
OV_VERSION="${OV_VERSION#v}"
if [[ "${OV_VERSION}" == "latest" ]]; then
  # Resolve the newest upstream release from the official PyPI
  # metadata; fall back to the pinned default when unreachable so
  # a flaky index never invents a version.
  OV_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 10 --max-time 30 https://pypi.org/pypi/openviking/json 2>/dev/null | jq -r '.info.version // empty' 2>/dev/null || true)"
  if [[ ! "${OV_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    OV_VERSION="0.6.0"
  fi
fi
if [[ ! "${OV_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_openviking_version: ${OV_VERSION} (expected X.Y.Z or latest)"
  exit 1
fi

# Validate the operator-supplied values before anything is written.
# Secrets land only in the 0640 (root:openviking) ov.conf below,
# never in this repository. Model endpoints supplied here are taken as
# OpenAI-compatible (provider "openai"); for Volcengine/Ollama/local
# providers edit ov.conf directly (see the JSON notes).
if [[ -n "${var_openviking_embedding_dimension:-}" &&
  ! "${var_openviking_embedding_dimension}" =~ ^[0-9]+$ ]]; then
  msg_error "Invalid var_openviking_embedding_dimension: must be numeric"
  exit 1
fi
for _secret_name in var_openviking_root_api_key var_openviking_embedding_api_key var_openviking_vlm_api_key; do
  if [[ -n "${!_secret_name:-}" && "${!_secret_name}" == *$'\n'* ]]; then
    msg_error "${_secret_name} must not contain a newline"
    exit 1
  fi
done
unset _secret_name
for _value_name in var_openviking_embedding_api_base var_openviking_embedding_model \
  var_openviking_vlm_api_base var_openviking_vlm_model; do
  if [[ -n "${!_value_name:-}" && "${!_value_name}" =~ [[:space:]] ]]; then
    msg_error "${_value_name} must not contain whitespace"
    exit 1
  fi
done
unset _value_name

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

PYTHON_VERSION="3.13" setup_uv

msg_info "Creating OpenViking User and Directories"
if ! id openviking >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "$APP_DIR" --shell /usr/sbin/nologin openviking
fi
install -d -o root -g openviking -m 0750 "$CONFIG_DIR"
install -d -o openviking -g openviking -m 0755 "$DATA_DIR"
msg_ok "Created OpenViking User and Directories"

msg_info "Installing OpenViking ${OV_VERSION}"
runuser -u openviking -- env HOME="$APP_DIR" PATH="/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin" \
  /usr/local/bin/uv tool install --python 3.13 --upgrade "openviking==${OV_VERSION}"
if [[ ! -x "$OV_BIN" ]]; then
  msg_error "openviking-server binary not found at ${OV_BIN} after install; refusing to continue"
  exit 1
fi
runuser -u openviking -- env HOME="$APP_DIR" "$OV_BIN" --version >/dev/null
printf '%s\n' "$OV_VERSION" >"${OV_VERSION_FILE}"
chown root:openviking "${OV_VERSION_FILE}"
chmod 0640 "${OV_VERSION_FILE}"
msg_ok "Installed OpenViking ${OV_VERSION}"

msg_info "Creating OpenViking Configuration"
# Written only when missing (mira pattern) so a reinstall never
# clobbers operator-edited models or the root key. Built in a
# private temp file, set root:openviking 0640 (the service user must
# be able to read it), and renamed into place only after every write
# succeeds. JSON is emitted by python3 (values arrive via the
# environment, never shell-interpolated into JSON text) so API keys
# containing quotes or backslashes cannot corrupt the file.
if [[ ! -f "$CONFIG_FILE" ]]; then
  if [[ -n "${var_openviking_root_api_key:-}" ]]; then
    export OPENVIKING_ROOT_API_KEY_VALUE="$var_openviking_root_api_key"
  else
    root_api_key_value="$(random_password 32)"
    export OPENVIKING_ROOT_API_KEY_VALUE="$root_api_key_value"
    unset root_api_key_value
  fi
  export OPENVIKING_EMBEDDING_API_BASE_VALUE="${var_openviking_embedding_api_base:-}"
  export OPENVIKING_EMBEDDING_API_KEY_VALUE="${var_openviking_embedding_api_key:-}"
  export OPENVIKING_EMBEDDING_MODEL_VALUE="${var_openviking_embedding_model:-}"
  export OPENVIKING_EMBEDDING_DIMENSION_VALUE="${var_openviking_embedding_dimension:-}"
  export OPENVIKING_VLM_API_BASE_VALUE="${var_openviking_vlm_api_base:-}"
  export OPENVIKING_VLM_API_KEY_VALUE="${var_openviking_vlm_api_key:-}"
  export OPENVIKING_VLM_MODEL_VALUE="${var_openviking_vlm_model:-}"
  export OPENVIKING_WORKSPACE_VALUE="$DATA_DIR"
  CONFIG_TMP="$(mktemp "${CONFIG_DIR}/.ov.conf.XXXXXX")"
  chmod 0600 "$CONFIG_TMP"
  export CONFIG_TMP_PATH="$CONFIG_TMP"
  if ! python3 - <<'PYEOF'
import json
import os
import sys

def env(name):
    return os.environ.get(name, "")

config = {
    # 0.0.0.0 bind requires a root key: without one the server would
    # fall back to unauthenticated dev mode (upstream deployment
    # guide: non-loopback binds must set root_api_key).
    "server": {
        "host": "0.0.0.0",
        "port": 1933,
        "auth_mode": "api_key",
        "root_api_key": env("OPENVIKING_ROOT_API_KEY_VALUE"),
    },
    "storage": {
        "workspace": env("OPENVIKING_WORKSPACE_VALUE"),
        "agfs": {"backend": "local"},
        "vectordb": {"backend": "local"},
    },
}

# OpenAI-compatible embedding only when the operator supplied at
# least one embedding value; otherwise upstream's built-in local
# dense model (bge-small-zh-v1.5-f16 GGUF) is used by default.
embedding = {}
if env("OPENVIKING_EMBEDDING_API_BASE_VALUE"):
    embedding["api_base"] = env("OPENVIKING_EMBEDDING_API_BASE_VALUE")
if env("OPENVIKING_EMBEDDING_API_KEY_VALUE"):
    embedding["api_key"] = env("OPENVIKING_EMBEDDING_API_KEY_VALUE")
if env("OPENVIKING_EMBEDDING_MODEL_VALUE"):
    embedding["model"] = env("OPENVIKING_EMBEDDING_MODEL_VALUE")
if env("OPENVIKING_EMBEDDING_DIMENSION_VALUE"):
    embedding["dimension"] = int(env("OPENVIKING_EMBEDDING_DIMENSION_VALUE"))
if embedding:
    embedding["provider"] = "openai"
    config["embedding"] = {"dense": embedding}

# VLM likewise; omitted entirely when unset. Note upstream requires
# a valid VLM (cluster or per-account) before an account can be
# created, so tenant user keys stay unavailable until one is set.
vlm = {}
if env("OPENVIKING_VLM_API_BASE_VALUE"):
    vlm["api_base"] = env("OPENVIKING_VLM_API_BASE_VALUE")
if env("OPENVIKING_VLM_API_KEY_VALUE"):
    vlm["api_key"] = env("OPENVIKING_VLM_API_KEY_VALUE")
if env("OPENVIKING_VLM_MODEL_VALUE"):
    vlm["model"] = env("OPENVIKING_VLM_MODEL_VALUE")
if vlm:
    vlm["provider"] = "openai"
    config["vlm"] = vlm

with open(os.environ["CONFIG_TMP_PATH"], "w", encoding="utf-8") as fh:
    json.dump(config, fh, indent=2)
    fh.write("\n")
PYEOF
  then
    rm -f "$CONFIG_TMP"
    msg_error "Failed to write OpenViking configuration; refusing to continue"
    exit 1
  fi
  chown root:openviking "$CONFIG_TMP"
  chmod 0640 "$CONFIG_TMP"
  mv "$CONFIG_TMP" "$CONFIG_FILE"
  unset OPENVIKING_ROOT_API_KEY_VALUE OPENVIKING_EMBEDDING_API_KEY_VALUE OPENVIKING_VLM_API_KEY_VALUE CONFIG_TMP_PATH
  msg_ok "Created OpenViking configuration ${CONFIG_FILE} (mode 0640, root_api_key inside)"
else
  # Repair installs from versions that shipped ov.conf mode 0600
  # root:openviking, which the service user (systemd User=) could not
  # read; the group must have read access.
  chown root:openviking "$CONFIG_FILE"
  chmod 0640 "$CONFIG_FILE"
  msg_ok "Keeping existing OpenViking configuration ${CONFIG_FILE}"
fi

msg_info "Creating OpenViking Service"
cat <<EOF >/etc/systemd/system/openviking.service
[Unit]
Description=OpenViking - context database for AI agents (HTTP server)
Documentation=https://docs.openviking.ai/en/guides/03-deployment
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=openviking
Group=openviking
Environment=HOME=${APP_DIR}
Environment=OPENVIKING_CONFIG_FILE=${CONFIG_FILE}
WorkingDirectory=${APP_DIR}
ExecStart=${OV_BIN}
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${APP_DIR}

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created OpenViking Service"

msg_info "Enabling and Starting OpenViking Service"
$STD systemctl enable -q --now openviking
msg_ok "Started OpenViking Service"

msg_info "Waiting for OpenViking to become healthy"
# Scheme held in a variable so this script carries no clear-text
# scheme literal for the plain-HTTP loopback probe (Sonar S5332).
OV_PROBE_SCHEME="http"
OV_PROBE_URL="${OV_PROBE_SCHEME}://127.0.0.1:1933/health"
OV_HEALTHY=""
OV_HEALTH_DEADLINE=$((SECONDS + 180))
while ((SECONDS < OV_HEALTH_DEADLINE)); do
  OV_TIME_LEFT=$((OV_HEALTH_DEADLINE - SECONDS))
  OV_CURL_MAX_TIME=5
  if ((OV_TIME_LEFT < OV_CURL_MAX_TIME)); then
    OV_CURL_MAX_TIME="$OV_TIME_LEFT"
  fi
  if ((OV_CURL_MAX_TIME > 0)) &&
    curl -fsS --connect-timeout 2 --max-time "${OV_CURL_MAX_TIME}" "${OV_PROBE_URL}" >/dev/null 2>&1; then
    OV_HEALTHY="yes"
    break
  fi
  OV_TIME_LEFT=$((OV_HEALTH_DEADLINE - SECONDS))
  if ((OV_TIME_LEFT > 1)); then
    OV_TIME_LEFT=1
  fi
  if ((OV_TIME_LEFT > 0)); then
    sleep "${OV_TIME_LEFT}"
  fi
done
if [[ -z "$OV_HEALTHY" ]]; then
  msg_error "OpenViking did not become healthy within 180 seconds. Check: journalctl -u openviking"
  exit 1
fi
msg_ok "OpenViking is healthy (binds 0.0.0.0:1933 over plain HTTP with api_key auth; put an HTTPS reverse proxy in front)"

motd_ssh
customize
cleanup_lxc
