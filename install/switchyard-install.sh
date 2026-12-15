#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/NVIDIA-NeMo/Switchyard

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/switchyard"
BIN_DIR="${APP_DIR}/bin"
CARGO_HOME_DIR="${APP_DIR}/.cargo"
RUSTUP_HOME_DIR="${APP_DIR}/.rustup"
ENV_DIR="/etc/switchyard"
ENV_FILE="${ENV_DIR}/switchyard.env"
CONFIG_FILE="${ENV_DIR}/routes.toml"

# Pinned upstream release. Switchyard publishes no prebuilt server
# binary (the v0.4.0 GitHub release has an empty asset list) and the
# Python wheel's server is loopback-only by design (upstream
# switchyard_rust.server.Server binds 127.0.0.1 and takes no host
# argument), so the supported standalone install is the crates.io
# package built with `cargo install --locked switchyard-server`
# (upstream INSTALLATION.md). --locked pins the exact dependency
# tree. Override with var_switchyard_version (e.g. 0.4.0 or v0.4.0).
SWITCHYARD_VERSION="${var_switchyard_version:-0.4.0}"
SWITCHYARD_VERSION="${SWITCHYARD_VERSION#v}"
if [[ ! "${SWITCHYARD_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_switchyard_version: ${SWITCHYARD_VERSION} (expected X.Y.Z)"
  exit 1
fi

# Validate the operator-supplied values before anything is written.
# Secrets land in the 0600 env file below, never in this repository
# and never in the JSON/frontend metadata (no default_credentials).
for _secret_name in var_switchyard_openrouter_api_key var_switchyard_openai_api_key var_switchyard_anthropic_api_key var_switchyard_nvidia_api_key; do
  if [[ -n "${!_secret_name:-}" && "${!_secret_name}" == *$'\n'* ]]; then
    msg_error "${_secret_name} must not contain a newline"
    exit 1
  fi
done
unset _secret_name

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  pkg-config
msg_ok "Installed Dependencies"

msg_info "Creating Switchyard User and Directories"
if ! id switchyard >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "$APP_DIR" --shell /usr/sbin/nologin switchyard
fi
mkdir -p "$BIN_DIR" "$ENV_DIR"
chown -R switchyard:switchyard "$APP_DIR"
chmod 0700 "$APP_DIR"
msg_ok "Created Switchyard User and Directories"

msg_info "Installing Rust Toolchain"
# Upstream requires Rust 1.96.1+ for switchyard-server
# (INSTALLATION.md / rust-toolchain.toml). The pinned 1.96.1 toolchain
# is installed for the service user only; the rustup script is
# fetched HTTPS-only with TLS 1.2+.
if ! runuser -u switchyard -- env HOME="$APP_DIR" RUSTUP_HOME="$RUSTUP_HOME_DIR" CARGO_HOME="$CARGO_HOME_DIR" \
  sh -c 'curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --default-toolchain 1.96.1 --profile minimal'; then
  msg_error "Rust toolchain installation failed; refusing to install Switchyard"
  exit 1
fi
msg_ok "Installed Rust Toolchain"

msg_info "Building Switchyard Server ${SWITCHYARD_VERSION}"
# --locked from crates.io: the same release the installer pins, with
# the exact dependency tree. A failed build aborts before any service
# unit exists, so a broken compile never leaves a half-installed
# gateway claiming success.
rm -rf "${APP_DIR}/stage.new"
mkdir -p "${APP_DIR}/stage.new"
chown switchyard:switchyard "${APP_DIR}/stage.new"
if ! runuser -u switchyard -- env HOME="$APP_DIR" RUSTUP_HOME="$RUSTUP_HOME_DIR" CARGO_HOME="$CARGO_HOME_DIR" \
  "${CARGO_HOME_DIR}/bin/cargo" install --locked --version "${SWITCHYARD_VERSION}" --root "${APP_DIR}/stage.new" switchyard-server; then
  msg_error "cargo install of switchyard-server ${SWITCHYARD_VERSION} failed; refusing to install"
  rm -rf "${APP_DIR}/stage.new"
  exit 1
fi
if [[ ! -x "${APP_DIR}/stage.new/bin/switchyard-server" ]] ||
  ! runuser -u switchyard -- "${APP_DIR}/stage.new/bin/switchyard-server" --version >/dev/null 2>&1; then
  msg_error "Built switchyard-server binary does not run; refusing to install"
  rm -rf "${APP_DIR}/stage.new"
  exit 1
fi
mkdir -p "$BIN_DIR"
mv "${APP_DIR}/stage.new/bin/switchyard-server" "${BIN_DIR}/switchyard-server"
rm -rf "${APP_DIR}/stage.new"
echo "$SWITCHYARD_VERSION" >"${APP_DIR}/VERSION"
chown -R switchyard:switchyard "$APP_DIR"
msg_ok "Installed Switchyard Server ${SWITCHYARD_VERSION} to ${BIN_DIR}/switchyard-server"

msg_info "Creating Switchyard Configuration"
# Serialize one value for systemd's EnvironmentFile format (the
# mira-install.sh pattern): double-quoted with backslash, double-quote,
# dollar and backtick escaped. systemd's DOUBLE_QUOTE_VALUE_ESCAPE
# unescapes exactly those four, so values containing backslashes
# (including a trailing one, which would otherwise swallow the next
# line), quotes, $ or backticks round-trip verbatim. Newlines are
# refused (already checked for the secrets).
envfile_write() {
  local key="$1" value="$2"
  if [[ "$value" == *$'\n'* ]]; then
    msg_error "Cannot safely serialize ${key}: values containing a newline are not supported in the EnvironmentFile"
    exit 1
  fi
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//\$/\\\$}
  value=${value//\`/\\\`}
  printf '%s="%s"\n' "$key" "$value" >>"$ENV_TMP"
}

# Secrets live only in the 0600 env file (never in the repository).
# routes.toml references them by name via api_key_env, so the server
# reads provider keys from its environment and never from the TOML.
# Written only when missing (mira pattern) so a reinstall never
# clobbers operator-entered secrets; the var_switchyard_* values
# supplied at container creation are baked in below. The file is
# built in a mode-0600 temporary file and renamed into place only
# after every credential write succeeds, so a failed attempt never
# leaves a partial file that would make a corrected retry skip the
# credential writes.
if [[ ! -f "$ENV_FILE" ]]; then
  ENV_TMP="$(mktemp "${ENV_DIR}/.switchyard.env.XXXXXX")"
  chmod 0600 "$ENV_TMP"
  cat <<'EOF' >"$ENV_TMP"
# Switchyard provider secrets (systemd EnvironmentFile, mode 0600).
# Never commit this file. The names below must match api_key_env in
# /etc/switchyard/routes.toml. Set at least the key(s) your routes.toml
# references, validate, then enable the service:
#   /opt/switchyard/bin/switchyard-server --config /etc/switchyard/routes.toml --dry-run
#   systemctl enable --now switchyard
#OPENROUTER_API_KEY=
#OPENAI_API_KEY=
#ANTHROPIC_API_KEY=
#NVIDIA_API_KEY=
EOF
  if [[ -n "${var_switchyard_openrouter_api_key:-}" ]]; then
    envfile_write "OPENROUTER_API_KEY" "$var_switchyard_openrouter_api_key"
  fi
  if [[ -n "${var_switchyard_openai_api_key:-}" ]]; then
    envfile_write "OPENAI_API_KEY" "$var_switchyard_openai_api_key"
  fi
  if [[ -n "${var_switchyard_anthropic_api_key:-}" ]]; then
    envfile_write "ANTHROPIC_API_KEY" "$var_switchyard_anthropic_api_key"
  fi
  if [[ -n "${var_switchyard_nvidia_api_key:-}" ]]; then
    envfile_write "NVIDIA_API_KEY" "$var_switchyard_nvidia_api_key"
  fi
  chown root:switchyard "$ENV_TMP"
  chmod 0600 "$ENV_TMP"
  mv "$ENV_TMP" "$ENV_FILE"
  msg_ok "Created Switchyard env file ${ENV_FILE} (mode 0600)"
fi

# Routing config carries no secrets (only api_key_env names); write
# only when missing so operator edits survive a reinstall. The
# template follows upstream's local-evaluation example: an Auto
# (Stage, efficient-first) route named "switchyard" over an
# OpenRouter model pool. Change base_url/api_key_env, the target
# model IDs, or add llm_clients entries for other providers.
if [[ ! -f "$CONFIG_FILE" ]]; then
  cat <<'EOF' >"$CONFIG_FILE"
# Switchyard routing config (TOML). Secrets are named via api_key_env
# and live in /etc/switchyard/switchyard.env (mode 0600) - never put a
# literal key in this file. Validate after edits with the service
# stopped: source the env file (values are quoted, so plain sourcing
# works), run the dry-run check, then restart the service:
#   set -a; . /etc/switchyard/switchyard.env; set +a
#   /opt/switchyard/bin/switchyard-server --config /etc/switchyard/routes.toml --dry-run
#   systemctl restart switchyard
# See https://github.com/NVIDIA-NeMo/Switchyard/blob/main/docs/reference/toml_schema.md
schema_version = 1

[llm_clients.openrouter]
format = "openai_chat"
base_url = "https://openrouter.ai/api/v1"
api_key_env = "OPENROUTER_API_KEY"

[targets.efficient]
id = "z-ai/glm-5.2"
llm_client = "openrouter"

[targets.capable]
id = "anthropic/claude-opus-4.8"
llm_client = "openrouter"

[routes.smart]
id = "switchyard"
type = "auto"
capable_target = "capable"
efficient_target = "efficient"
EOF
  chown root:switchyard "$CONFIG_FILE"
  chmod 0644 "$CONFIG_FILE"
  msg_ok "Created Switchyard routing config ${CONFIG_FILE}"
fi

msg_info "Creating Switchyard Service"
cat <<EOF >/etc/systemd/system/switchyard.service
[Unit]
Description=Switchyard LLM routing gateway (OpenAI/Anthropic-compatible)
Documentation=https://github.com/NVIDIA-NeMo/Switchyard/blob/main/docs/operations/local_evaluation.md
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=switchyard
Group=switchyard
Environment=HOME=${APP_DIR}
Environment=RUST_LOG=info
EnvironmentFile=${ENV_FILE}
WorkingDirectory=${APP_DIR}
ExecStartPre=${BIN_DIR}/switchyard-server --config ${CONFIG_FILE} --dry-run
ExecStart=${BIN_DIR}/switchyard-server --config ${CONFIG_FILE} --host 0.0.0.0 --port 4000
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created Switchyard Service"

# switchyard-server --dry-run fails while any api_key_env referenced
# by routes.toml is unset ("could not read api_key_env ... environment
# variable not found"), so the service is only enabled+started when
# at least the template's OPENROUTER_API_KEY was supplied at creation
# time (a successful dry-run makes /health answer). Otherwise it is
# installed but deliberately NOT enabled (mira/withings-sync pattern):
# fill in ${ENV_FILE}, validate with --dry-run, then enable it. This
# offline waiver keeps unattended installs working with no secrets.
if [[ -n "${var_switchyard_openrouter_api_key:-}" ]]; then
  msg_info "Validating Switchyard Configuration"
  if ! runuser -u switchyard -- env HOME="$APP_DIR" OPENROUTER_API_KEY="$var_switchyard_openrouter_api_key" \
    "${BIN_DIR}/switchyard-server" --config "$CONFIG_FILE" --dry-run >/dev/null 2>&1; then
    msg_error "Switchyard configuration validation (--dry-run) failed with the supplied key; the service was installed but NOT enabled. Check ${CONFIG_FILE} and ${ENV_FILE}, then validate and enable manually."
    exit 1
  fi
  msg_ok "Validated Switchyard Configuration"

  msg_info "Enabling and Starting Switchyard Service"
  $STD systemctl enable -q --now switchyard
  msg_ok "Started Switchyard Service"

  msg_info "Waiting for Switchyard to become healthy"
  SWITCHYARD_HEALTHY=""
  SWITCHYARD_HEALTH_DEADLINE=$((SECONDS + 60))
  while ((SECONDS < SWITCHYARD_HEALTH_DEADLINE)); do
    SWITCHYARD_TIME_LEFT=$((SWITCHYARD_HEALTH_DEADLINE - SECONDS))
    if ((SWITCHYARD_TIME_LEFT <= 0)); then
      break
    fi
    SWITCHYARD_CURL_MAX_TIME="${SWITCHYARD_TIME_LEFT}"
    if ((SWITCHYARD_CURL_MAX_TIME > 5)); then
      SWITCHYARD_CURL_MAX_TIME=5
    fi
    if curl -fsS --connect-timeout 2 --max-time "${SWITCHYARD_CURL_MAX_TIME}" "http://127.0.0.1:4000/health" >/dev/null 2>&1; then
      SWITCHYARD_HEALTHY="yes"
      break
    fi
    SWITCHYARD_TIME_LEFT=$((SWITCHYARD_HEALTH_DEADLINE - SECONDS))
    if ((SWITCHYARD_TIME_LEFT > 1)); then
      SWITCHYARD_TIME_LEFT=1
    fi
    if ((SWITCHYARD_TIME_LEFT > 0)); then
      sleep "${SWITCHYARD_TIME_LEFT}"
    fi
  done
  if [[ -z "$SWITCHYARD_HEALTHY" ]]; then
    msg_error "Switchyard did not become healthy within 60 seconds. Check: journalctl -u switchyard"
    exit 1
  fi
  msg_ok "Switchyard is healthy (binds 0.0.0.0:4000 over plain HTTP with no client authentication; restrict network access to trusted clients and put an HTTPS reverse proxy in front)"
else
  msg_info "Skipping service enablement until a provider key is configured"
  msg_ok "Install complete - set OPENROUTER_API_KEY (or your routes.toml api_key_env names) in ${ENV_FILE} (mode 0600), validate with ${BIN_DIR}/switchyard-server --config ${CONFIG_FILE} --dry-run, then: systemctl enable --now switchyard"
fi

motd_ssh
customize
cleanup_lxc
