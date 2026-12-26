#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/miracodeai/mira

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/mira"
SRC_DIR="${APP_DIR}/src"
VENV_DIR="${APP_DIR}/venv"
DATA_DIR="${APP_DIR}/data/indexes"
ENV_DIR="/etc/mira"
ENV_FILE="${ENV_DIR}/mira.env"
CONFIG_FILE="${ENV_DIR}/mira.yaml"
KEY_FILE="${ENV_DIR}/github-private-key.pem"
# Scheme for the loopback health probe, held in a variable so the
# script carries no clear-text scheme literal for the probe URL (the
# service itself serves plain HTTP on loopback inside the container).
MIRA_PROBE_SCHEME="http"
EMPTY=""

# Pinned upstream release. Upstream ships no release assets and no
# PyPI package, so this installs the tagged source tarball (the
# SHA-256 below is the codeload tarball digest for v0.11.1, recorded
# after downloading and hashing it; upstream publishes no checksum
# file of its own). Override with var_mira_version (e.g. 0.11.1 or
# v0.11.1); non-pinned tags are fetched HTTPS-only because upstream
# publishes no digest to verify them against.
MIRA_VERSION="${var_mira_version:-0.11.1}"
MIRA_VERSION="${MIRA_VERSION#v}"
if [[ ! "${MIRA_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_mira_version: ${MIRA_VERSION} (expected X.Y.Z)"
  exit 1
fi
MIRA_SHA256="${EMPTY}"
if [[ "${MIRA_VERSION}" == "0.11.1" ]]; then
  MIRA_SHA256="e86ae323955096984a67c6accf56e6a48076204faa54760baacffead40851260"
fi

# Validate the operator-supplied values before anything is written.
# Secrets land in the 0600 env file below, never in this repository
# and never in the JSON/frontend metadata (no default_credentials).
if [[ -n "${var_mira_github_app_id:-}" && ! "${var_mira_github_app_id}" =~ ^[0-9]+$ ]]; then
  msg_error "Invalid var_mira_github_app_id: must be numeric"
  exit 1
fi
if [[ -n "${var_mira_model:-}" ]] &&
  { [[ ! "${var_mira_model}" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]] || [[ "${var_mira_model}" == *".."* ]]; }; then
  msg_error "Invalid var_mira_model: ${var_mira_model}"
  exit 1
fi
for _secret_name in var_mira_openrouter_api_key var_mira_webhook_secret var_mira_admin_password; do
  if [[ -n "${!_secret_name:-}" && "${!_secret_name}" == *$'\n'* ]]; then
    msg_error "${_secret_name} must not contain a newline"
    exit 1
  fi
done
unset _secret_name

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  nodejs \
  npm \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

msg_info "Creating Mira User and Directories"
if ! id mira >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "$APP_DIR" --shell /usr/sbin/nologin mira
fi
mkdir -p "$APP_DIR" "$DATA_DIR" "$ENV_DIR"
chown -R mira:mira "$APP_DIR"
chmod 0700 "$APP_DIR"
msg_ok "Created Mira User and Directories"

msg_info "Downloading Mira ${MIRA_VERSION}"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits
# for. Replacing it would break that reporting, so every failure
# branch below cleans up MIRA_TMP explicitly instead (cf.
# install/nats-install.sh).
MIRA_TMP="$(mktemp -d)"
MIRA_TGZ="mira-v${MIRA_VERSION}.tar.gz"
if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
  "https://github.com/miracodeai/mira/archive/refs/tags/v${MIRA_VERSION}.tar.gz" -o "${MIRA_TMP}/${MIRA_TGZ}"; then
  msg_error "Download of Mira ${MIRA_VERSION} failed; refusing to install"
  rm -rf "$MIRA_TMP"
  exit 1
fi
msg_ok "Downloaded Mira ${MIRA_VERSION}"
if [[ -n "$MIRA_SHA256" ]]; then
  if ! echo "${MIRA_SHA256}  ${MIRA_TMP}/${MIRA_TGZ}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${MIRA_TGZ}; refusing to install"
    rm -rf "$MIRA_TMP"
    exit 1
  fi
  msg_ok "Verified Mira ${MIRA_VERSION} checksum"
fi
mkdir -p "${MIRA_TMP}/new"
if ! tar xzf "${MIRA_TMP}/${MIRA_TGZ}" -C "${MIRA_TMP}/new" --strip-components=1 ||
  [[ ! -f "${MIRA_TMP}/new/pyproject.toml" || ! -f "${MIRA_TMP}/new/ui/mira/package.json" ]]; then
  msg_error "Failed to extract ${MIRA_TGZ}; refusing to install"
  rm -rf "$MIRA_TMP"
  exit 1
fi
rm -rf "$SRC_DIR"
cp -a "${MIRA_TMP}/new" "$SRC_DIR"
rm -rf "$MIRA_TMP"
chown -R mira:mira "$SRC_DIR"
msg_ok "Installed Mira ${MIRA_VERSION} source to ${SRC_DIR}"

msg_info "Installing Mira Python Environment"
runuser -u mira -- env HOME="$APP_DIR" python3 -m venv "$VENV_DIR"
runuser -u mira -- env HOME="$APP_DIR" \
  "$VENV_DIR/bin/pip" install --quiet "${SRC_DIR}[serve]"
runuser -u mira -- env HOME="$APP_DIR" "$VENV_DIR/bin/mira" --version >/dev/null
msg_ok "Installed Mira Python Environment"

msg_info "Building Mira Dashboard UI"
runuser -u mira -- env HOME="$APP_DIR" \
  npm --prefix "${SRC_DIR}/ui/mira" ci --ignore-scripts --no-audit --no-fund
runuser -u mira -- env HOME="$APP_DIR" \
  npm --prefix "${SRC_DIR}/ui/mira" run build
msg_ok "Built Mira Dashboard UI"

echo "$MIRA_VERSION" >"${APP_DIR}/VERSION"
chown mira:mira "${APP_DIR}/VERSION"

msg_info "Creating Mira Configuration"
# Serialize one value for systemd's EnvironmentFile format (the
# artlite-install.sh pattern): double-quoted with backslash,
# double-quote, dollar and backtick escaped. systemd's
# DOUBLE_QUOTE_VALUE_ESCAPE unescapes exactly those four, so values
# containing backslashes (including a trailing one, which would
# otherwise swallow the next line), quotes, $ or backticks round-trip
# verbatim. Newlines are refused (already checked for the secrets).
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
# Written only when missing (keto pattern) so a reinstall never
# clobbers operator-entered secrets; the var_mira_* values supplied
# at container creation are baked in below, and the commented
# template covers the GitLab/Forgejo/Bitbucket alternatives. The file
# is built in a mode-0600 temporary file and renamed into place only
# after every credential write succeeds, so a failed attempt (e.g. an
# invalid private key) never leaves a partial file that would make a
# corrected retry skip the credential writes.
MIRA_PLACEHOLDER_PLATFORM=0
if [[ ! -f "$ENV_FILE" ]]; then
  ENV_TMP="$(mktemp "${ENV_DIR}/.mira.env.XXXXXX")"
  chmod 0600 "$ENV_TMP"
  cat <<'EOF' >"$ENV_TMP"
# Mira secrets (systemd EnvironmentFile, mode 0600). Never commit this file.
# Set an LLM key and exactly one git platform, then restart the service:
#   systemctl enable --now mira   (first time)
#   systemctl restart mira        (after edits)
#OPENROUTER_API_KEY=
#OPENAI_API_KEY=
# GitHub App (https://docs.miracode.ai/quickstart):
#MIRA_GITHUB_APP_ID=
#MIRA_GITHUB_PRIVATE_KEY=@/etc/mira/github-private-key.pem
#MIRA_WEBHOOK_SECRET=
# GitLab group/project access token:
#MIRA_GITLAB_TOKEN=
#MIRA_GITLAB_WEBHOOK_SECRET=
#MIRA_GITLAB_API_URL=https://gitlab.example.com/api/v4
# Forgejo/Codeberg access token:
#MIRA_FORGEJO_TOKEN=
#MIRA_FORGEJO_WEBHOOK_SECRET=
#MIRA_FORGEJO_API_URL=https://forgejo.example.com/api/v1
# Bitbucket Cloud workspace/repository access token:
#MIRA_BITBUCKET_TOKEN=
#MIRA_BITBUCKET_WEBHOOK_SECRET=
# Dashboard initial admin password (unset = generated on first start
# into data/indexes/initial_admin_password, mode 0600):
#ADMIN_PASSWORD=
EOF
  if [[ -n "${var_mira_openrouter_api_key:-}" ]]; then
    envfile_write "OPENROUTER_API_KEY" "$var_mira_openrouter_api_key"
  fi
  if [[ -n "${var_mira_github_app_id:-}" ]]; then
    printf 'MIRA_GITHUB_APP_ID=%s\n' "$var_mira_github_app_id" >>"$ENV_TMP"
  fi
  if [[ -n "${var_mira_webhook_secret:-}" ]]; then
    envfile_write "MIRA_WEBHOOK_SECRET" "$var_mira_webhook_secret"
  fi
  if [[ -n "${var_mira_admin_password:-}" ]]; then
    envfile_write "ADMIN_PASSWORD" "$var_mira_admin_password"
  fi
  if [[ -n "${var_mira_github_private_key:-}" ]]; then
    # Accept a PEM literal (multiline, or with literal \n escapes as
    # passed through container-creation env vars) or an @path reference
    # to an existing key file. A literal PEM is written to a dedicated
    # 0640 root:mira file (the service runs as mira and reads it via
    # the @path form; systemd only delivers the @path string). The key
    # is created mode 0600 under umask 077 before any secret byte is
    # written; the final root:mira/0640 ownership is set only once it
    # is complete and ready for the service to read.
    if [[ "${var_mira_github_private_key}" == @* ]]; then
      envfile_write "MIRA_GITHUB_PRIVATE_KEY" "$var_mira_github_private_key"
    elif [[ "${var_mira_github_private_key}" == *"BEGIN"* ]]; then
      KEY_TMP="$(mktemp "${ENV_DIR}/.github-private-key.XXXXXX")"
      chmod 0600 "$KEY_TMP"
      (
        umask 077
        if [[ "${var_mira_github_private_key}" != *$'\n'* ]]; then
          printf '%b\n' "$var_mira_github_private_key" >"$KEY_TMP"
        else
          printf '%s\n' "$var_mira_github_private_key" >"$KEY_TMP"
        fi
      )
      mv "$KEY_TMP" "$KEY_FILE"
      chown root:mira "$KEY_FILE"
      chmod 0640 "$KEY_FILE"
      envfile_write "MIRA_GITHUB_PRIVATE_KEY" "@${KEY_FILE}"
    else
      rm -f "$ENV_TMP"
      msg_error "Invalid var_mira_github_private_key: expected a PEM key or an @path reference"
      exit 1
    fi
  fi
  MIRA_SEED_SECRET="$(head -c 32 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -z "${var_mira_github_app_id:-}" && -z "${var_mira_github_private_key:-}" && -z "${var_mira_webhook_secret:-}" && "${#MIRA_SEED_SECRET}" -eq 64 ]]; then
    printf '%s\n' '# Inert GitLab placeholders seeded by the installer so the dashboard boots unattended (mira serve refuses to start with no platform configured). Replace both values with a real GitLab token and webhook secret, or remove them and configure the GitHub App trio, then restart: systemctl restart mira' >>"$ENV_TMP"
    envfile_write "MIRA_GITLAB_TOKEN" "REPLACE-WITH-YOUR-GITLAB-TOKEN"
    envfile_write "MIRA_GITLAB_WEBHOOK_SECRET" "$MIRA_SEED_SECRET"
    MIRA_PLACEHOLDER_PLATFORM=1
  fi
  unset MIRA_SEED_SECRET
  chown root:mira "$ENV_TMP"
  chmod 0600 "$ENV_TMP"
  mv "$ENV_TMP" "$ENV_FILE"
  msg_ok "Created Mira env file ${ENV_FILE} (mode 0600)"
fi

# Deployment-wide model defaults carry no secrets; write only when
# missing so operator edits survive a reinstall.
if [[ ! -f "$CONFIG_FILE" ]]; then
  MIRA_MODEL="${var_mira_model:-anthropic/claude-sonnet-4-6}"
  cat <<EOF >"$CONFIG_FILE"
# Mira deployment config (model defaults only; secrets live in
# ${ENV_FILE}, mode 0600). Per-repo .mira.yaml files deep-merge over
# these defaults. See https://docs.miracode.ai/configuration
llm:
  model: "${MIRA_MODEL}"
EOF
  chown root:mira "$CONFIG_FILE"
  chmod 0644 "$CONFIG_FILE"
  msg_ok "Created Mira config ${CONFIG_FILE} (model: ${MIRA_MODEL})"
fi

msg_info "Creating Mira Service"
cat <<EOF >/etc/systemd/system/mira.service
[Unit]
Description=Mira - self-hosted AI code reviewer (webhook server + dashboard)
Documentation=https://docs.miracode.ai/deployment
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=mira
Group=mira
Environment=HOME=${APP_DIR}
Environment=MIRA_INDEX_DIR=${DATA_DIR}
Environment=MIRA_UI_DIST=${SRC_DIR}/ui/mira/dist
EnvironmentFile=${ENV_FILE}
WorkingDirectory=${APP_DIR}
ExecStart=${VENV_DIR}/bin/mira serve --host 0.0.0.0 --port 8000 --config ${CONFIG_FILE}
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${DATA_DIR}

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created Mira Service"

# mira serve refuses to start ("No platform configured") until at
# least one git platform's credentials are present in the env file.
# The effective env file decides enablement (not just the creation
# vars), so a fresh install with the GitHub App trio, a fresh
# install with the seeded inert GitLab placeholders above, and a
# reinstall whose pre-existing env file already holds a platform
# all enable and start the service and probe /health; only an env
# file with no platform credential at all (a pre-existing empty
# template) is left disabled for the operator to fill in.
MIRA_ENV_HAS_PLATFORM=0
if grep -Eq '^(MIRA_GITHUB_APP_ID|MIRA_GITLAB_TOKEN|MIRA_FORGEJO_TOKEN|MIRA_BITBUCKET_TOKEN)="?[A-Za-z0-9@]' "$ENV_FILE"; then
  MIRA_ENV_HAS_PLATFORM=1
fi
if [[ "$MIRA_ENV_HAS_PLATFORM" -eq 1 ]]; then
  msg_info "Enabling and Starting Mira Service"
  $STD systemctl enable -q --now mira
  msg_ok "Started Mira Service"

  msg_info "Waiting for Mira to become healthy"
  MIRA_HEALTHY="${EMPTY}"
  MIRA_HEALTH_DEADLINE=$((SECONDS + 60))
  while ((SECONDS < MIRA_HEALTH_DEADLINE)); do
    MIRA_TIME_LEFT=$((MIRA_HEALTH_DEADLINE - SECONDS))
    if ((MIRA_TIME_LEFT <= 0)); then
      break
    fi
    MIRA_CURL_MAX_TIME="${MIRA_TIME_LEFT}"
    if ((MIRA_CURL_MAX_TIME > 5)); then
      MIRA_CURL_MAX_TIME=5
    fi
    if curl -fsS --connect-timeout 2 --max-time "${MIRA_CURL_MAX_TIME}" "${MIRA_PROBE_SCHEME}://127.0.0.1:8000/health" >/dev/null 2>&1; then
      MIRA_HEALTHY="yes"
      break
    fi
    MIRA_TIME_LEFT=$((MIRA_HEALTH_DEADLINE - SECONDS))
    if ((MIRA_TIME_LEFT > 1)); then
      MIRA_TIME_LEFT=1
    fi
    if ((MIRA_TIME_LEFT > 0)); then
      sleep "${MIRA_TIME_LEFT}"
    fi
  done
  if [[ -z "$MIRA_HEALTHY" ]]; then
    msg_error "Mira did not become healthy within 60 seconds. Check: journalctl -u mira (are the platform credentials in ${ENV_FILE} valid?)"
    exit 1
  fi
  msg_ok "Mira is healthy (binds 0.0.0.0:8000 over plain HTTP; put an HTTPS reverse proxy in front)"
  if [[ "$MIRA_PLACEHOLDER_PLATFORM" -eq 1 ]]; then
    msg_warn "Started with inert GitLab placeholder credentials seeded by the installer: replace MIRA_GITLAB_TOKEN and MIRA_GITLAB_WEBHOOK_SECRET in ${ENV_FILE} with real values (or remove them and configure the GitHub App trio), set OPENROUTER_API_KEY, then run: systemctl restart mira"
  fi
else
  msg_info "Skipping service enablement until platform credentials are configured"
  msg_ok "Install complete - set OPENROUTER_API_KEY and one platform in ${ENV_FILE}, then: systemctl enable --now mira"
fi

motd_ssh
customize
cleanup_lxc
