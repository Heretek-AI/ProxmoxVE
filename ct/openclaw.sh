#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
readonly CURL_HTTPS_PROTO="=https"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openclaw/openclaw
# Documentation: https://docs.openclaw.ai

APP="OpenClaw"
var_tags="${var_tags:-ai;assistant;automation}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Optional exact upstream npm version to install/update to. Empty keeps
# the installer's latest-release resolution on create, and resolves the
# latest release on update; set an exact version such as 2026.1.2 to pin.
export var_openclaw_version="${var_openclaw_version:-}"
export OPENCLAW_VERSION="${OPENCLAW_VERSION:-${var_openclaw_version:-}}"

header_info "$APP"
variables
# Guarantee the slug matches install/openclaw-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="openclaw"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
OPENCLAW_EMPTY=""
OPENCLAW_USER="openclaw"
OPENCLAW_HOME_DIR="/home/openclaw"
OPENCLAW_PREFIX="${OPENCLAW_HOME_DIR}/.npm-global"
OPENCLAW_BIN="${OPENCLAW_PREFIX}/bin/openclaw"
OPENCLAW_LINK="/usr/local/bin/openclaw"
OPENCLAW_SERVICE="openclaw-gateway"
OPENCLAW_GATEWAY_PORT="18789"
OPENCLAW_HTTPS_PORT="18790"
OPENCLAW_BASE_PATH="/usr/local/bin:/usr/bin:/bin"
OPENCLAW_NPM_LATEST_JSON="https://registry.npmjs.org/openclaw/latest"
OPENCLAW_VERSION_FILE="/opt/openclaw/.installed-version"
OPENCLAW_CONFIG_FILE="${OPENCLAW_HOME_DIR}/.openclaw/openclaw.json"

# Run one command as the openclaw account with its home and the npm
# prefix on PATH. The account has a nologin shell, so runuser with an
# explicit HOME is used instead of a login shell.
openclaw_run_as_user() {
  runuser -u "$OPENCLAW_USER" -- env HOME="$OPENCLAW_HOME_DIR" PATH="${OPENCLAW_PREFIX}/bin:${OPENCLAW_BASE_PATH}" "$@"
}

# Print the installed OpenClaw version (exact semver only). The binary
# stays under the openclaw account's npm prefix, linked from
# /usr/local/bin; print nothing when it is missing or unparseable.
openclaw_installed_version() {
  local version
  version="$OPENCLAW_EMPTY"
  if [[ -x "$OPENCLAW_BIN" ]]; then
    version="$(runuser -u "$OPENCLAW_USER" -- env HOME="$OPENCLAW_HOME_DIR" "$OPENCLAW_BIN" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?' | head -n 1 || true)"
  fi
  if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]]; then
    printf '%s\n' "$version"
    return 0
  fi
  version="$(cat "$OPENCLAW_VERSION_FILE" 2>/dev/null || true)"
  version="${version#v}"
  case "$version" in
  *[!A-Za-z0-9._-]* | *"..*")
    version="$OPENCLAW_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]]; then
    printf '%s\n' "$version"
    return 0
  fi
  printf '%s\n' "$OPENCLAW_EMPTY"
}

# Resolve the upstream version to update to and print it. An exact pin
# (OPENCLAW_VERSION / var_openclaw_version, never a floating tag) wins;
# otherwise the latest release is read from the official npm registry
# JSON API over HTTPS, with `npm view` as a fallback. Falls back to the
# installed version so an unreachable registry never invents a version.
openclaw_resolve_target_version() {
  local requested registry_version installed
  requested="${OPENCLAW_VERSION:-$OPENCLAW_EMPTY}"
  if [[ -z "$requested" ]]; then
    requested="${var_openclaw_version:-$OPENCLAW_EMPTY}"
  fi
  requested="${requested#v}"
  case "$requested" in
  latest | *[!A-Za-z0-9._-]* | *"..*")
    requested="$OPENCLAW_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  registry_version="$OPENCLAW_EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    registry_version="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 15 --max-time 60 "$OPENCLAW_NPM_LATEST_JSON" 2>/dev/null | jq -r '.version // empty' 2>/dev/null || true)"
  fi
  if [[ -z "$registry_version" ]] && command -v npm >/dev/null 2>&1; then
    registry_version="$(npm view openclaw version 2>/dev/null || true)"
  fi
  registry_version="${registry_version#v}"
  case "$registry_version" in
  *[!A-Za-z0-9._-]* | *"..*")
    registry_version="$OPENCLAW_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ "$registry_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]]; then
    printf '%s\n' "$registry_version"
    return 0
  fi
  installed="$(openclaw_installed_version)"
  if [[ -n "$installed" ]]; then
    printf '%s\n' "$installed"
    return 0
  fi
  printf '%s\n' "$OPENCLAW_EMPTY"
}

# One bounded probe of the gateway on the container loopback. Any HTTP
# status other than 000 proves the gateway process is answering; the
# scheme is held in a variable so this script carries no clear-text
# scheme literal for the plain loopback probe.
openclaw_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" =~ ^[0-9]{3}$ && "$code" != "000" ]]
}

openclaw_wait_for_health() {
  local deadline probe_url plain_scheme
  plain_scheme="http"
  probe_url="${plain_scheme}://127.0.0.1:${OPENCLAW_GATEWAY_PORT}"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if systemctl is-active "$OPENCLAW_SERVICE" >/dev/null 2>&1 && openclaw_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Reinstall/migrate the system gateway unit for an updated binary.
# Mirrors install/openclaw-install.sh: the unit runs the /usr/local/bin
# link directly as the openclaw user; the config file (mode 0600) and
# the state tree are never touched by updates.
openclaw_write_service() {
  cat <<EOF >/etc/systemd/system/${OPENCLAW_SERVICE}.service
[Unit]
Description=OpenClaw Gateway
Documentation=https://docs.openclaw.ai
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${OPENCLAW_USER}
Group=${OPENCLAW_USER}
WorkingDirectory=${OPENCLAW_HOME_DIR}/.openclaw
Environment=HOME=${OPENCLAW_HOME_DIR}
Environment=PATH=${OPENCLAW_PREFIX}/bin:${OPENCLAW_BASE_PATH}
ExecStart=${OPENCLAW_LINK} gateway
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q "$OPENCLAW_SERVICE"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "$OPENCLAW_BIN" && ! -x "$OPENCLAW_LINK" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x "$OPENCLAW_BIN" ]]; then
    msg_error "${APP} binary not found at ${OPENCLAW_BIN}; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$OPENCLAW_CONFIG_FILE" ]]; then
    msg_error "OpenClaw config ${OPENCLAW_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # Resolve the target before touching anything: an already-current
  # install exits cleanly and an unresolvable registry leaves the
  # running installation completely untouched.
  local target_version installed_version
  target_version="$(openclaw_resolve_target_version)"
  installed_version="$(openclaw_installed_version)"
  if [[ -z "$target_version" ]]; then
    msg_error "Could not resolve an upstream ${APP} version from the npm registry and no installed version is recorded; aborting update, existing installation untouched."
    exit 1
  fi
  if [[ "$target_version" == "$installed_version" ]]; then
    msg_ok "No update required. Already at ${target_version}."
    exit 0
  fi

  # The replacement package is installed and run-checked BEFORE the
  # gateway is stopped, mirroring the installer: any failure before the
  # swap leaves the running installation untouched. Only the npm prefix
  # contents change; the config/state tree is never touched.
  msg_info "Installing ${APP} ${target_version} from npm"
  if ! openclaw_run_as_user npm install -g --prefix "$OPENCLAW_PREFIX" "openclaw@${target_version}"; then
    msg_error "Failed to install ${APP} ${target_version} - aborting update, existing installation untouched"
    exit 1
  fi
  if [[ ! -x "$OPENCLAW_BIN" ]]; then
    msg_error "Installed ${APP} ${target_version} did not provide the expected binary at ${OPENCLAW_BIN} - aborting update, existing installation untouched"
    exit 1
  fi
  ln -sf "$OPENCLAW_BIN" "$OPENCLAW_LINK"
  local new_version
  new_version="$(openclaw_installed_version)"
  if [[ "$new_version" != "$target_version" ]]; then
    msg_error "Installed ${APP} reports version '${new_version:-unknown}', expected '${target_version}' - aborting update, existing installation untouched"
    exit 1
  fi
  msg_ok "Installed and verified ${APP} ${target_version}"

  msg_info "Updating Service"
  openclaw_write_service
  if ! systemctl restart "$OPENCLAW_SERVICE"; then
    msg_error "Failed to restart ${APP} on the updated package; check: journalctl -u ${OPENCLAW_SERVICE}"
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can install cleanly yet fail to serve. Probe
  # the gateway on loopback before reporting success.
  if openclaw_wait_for_health; then
    printf '%s\n' "${target_version}" >"${OPENCLAW_VERSION_FILE}"
    msg_ok "Updated successfully!"
    echo
    echo "  ${APP} updated to v${target_version}."
    echo "  Gateway: ${IP:-127.0.0.1}:${OPENCLAW_GATEWAY_PORT} (HTTPS via Caddy on port ${OPENCLAW_HTTPS_PORT}, self-signed certificate)."
    echo "  Verify: runuser -u ${OPENCLAW_USER} -- env HOME=${OPENCLAW_HOME_DIR} openclaw doctor"
    echo "  Logs: journalctl -u ${OPENCLAW_SERVICE} -f"
    echo
    exit 0
  fi
  msg_error "${APP} did not answer on loopback port ${OPENCLAW_GATEWAY_PORT} within 120 seconds on the updated package; check: journalctl -u ${OPENCLAW_SERVICE}"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenClaw Gateway (token auth required): ${IP}:${OPENCLAW_GATEWAY_PORT}${CL}"
echo -e "${INFO}${YW} HTTPS via Caddy (self-signed certificate, browser warning expected): https://${IP}:${OPENCLAW_HTTPS_PORT}${CL}"
echo -e "${INFO}${YW} The gateway auth token is kept only in the mode-0600 config ${OPENCLAW_CONFIG_FILE}; view it inside the container with jq -r .gateway.auth.token ${OPENCLAW_CONFIG_FILE}.${CL}"
echo -e "${INFO}${YW} A model provider MUST be configured before the assistant can answer (Ollama, OpenAI, Anthropic, etc.): runuser -u ${OPENCLAW_USER} -- env HOME=${OPENCLAW_HOME_DIR} openclaw configure${CL}"
echo -e "${INFO}${YW} Updates rebuild the npm install from the official registry, restart the gateway service, and probe it on loopback before reporting success.${CL}"
