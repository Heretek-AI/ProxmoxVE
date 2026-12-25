#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/NVIDIA-NeMo/Switchyard

APP="Switchyard"
var_tags="${var_tags:-ai;llm;gateway;routing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_switchyard_version="${var_switchyard_version:-}"
export var_switchyard_openrouter_api_key="${var_switchyard_openrouter_api_key:-}"
export var_switchyard_openai_api_key="${var_switchyard_openai_api_key:-}"
export var_switchyard_anthropic_api_key="${var_switchyard_anthropic_api_key:-}"
export var_switchyard_nvidia_api_key="${var_switchyard_nvidia_api_key:-}"

header_info "$APP"
variables
# Pin the slug after variables() so it cannot drift from the shipped
# installer path install/switchyard-install.sh (cf. ct/mira.sh): variables()
# derives NSAPP/var_install from APP.
NSAPP="switchyard"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/switchyard/bin/switchyard-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Serialize concurrent updates in this guest: the rollback binaries
  # (switchyard-server.prev[new]) must not be overwritten by a second
  # run while the first is still building. Hold the lock from before
  # the version read until the update completes or rolls back.
  local LOCK_FILE="/run/switchyard-update.lock"
  exec 9>"${LOCK_FILE}" || {
    msg_error "Cannot open update lock ${LOCK_FILE}"
    exit 1
  }
  if ! flock -n 9; then
    msg_error "Another Switchyard update is already running (lock ${LOCK_FILE} held); aborting"
    exit 1
  fi

  # Switchyard publishes no prebuilt server binary (the v0.4.0 GitHub
  # release has an empty asset list); the supported standalone install
  # is 'cargo install --locked switchyard-server' from crates.io. The
  # update path therefore rebuilds the crates.io version matching the
  # latest GitHub release tag into a staging root and swaps it in,
  # keeping the previous binary until activation is confirmed. The
  # operator config (/etc/switchyard/routes.toml) and secrets
  # (/etc/switchyard/switchyard.env) are never touched by the update.
  local CURRENT=""
  CURRENT="$(tr -d '[:space:]' </opt/switchyard/VERSION 2>/dev/null || true)"
  if [[ -z "$CURRENT" ]]; then
    CURRENT="$(/opt/switchyard/bin/switchyard-server --version 2>/dev/null | awk '{print $NF}')"
  fi
  local LATEST=""
  if [[ -n "${var_switchyard_version:-}" && "${var_switchyard_version}" != "latest" ]]; then
    LATEST="${var_switchyard_version#v}"
  else
    LATEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 10 --max-time 30 \
      https://api.github.com/repos/NVIDIA-NeMo/Switchyard/releases/latest 2>/dev/null |
      jq -r '.tag_name // empty' 2>/dev/null || true)"
    LATEST="${LATEST#v}"
  fi
  if [[ ! "${LATEST}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the latest Switchyard release version"
    exit 1
  fi
  # Fast path only for a confirmed-completed update: a pending marker
  # is written after the swap but removed only once the service is
  # healthy, so a same-tag retry after a failed start resumes
  # activation instead of reporting "No update required".
  if [[ -n "$CURRENT" && "$CURRENT" == "$LATEST" && ! -f /opt/switchyard/.update-pending ]]; then
    msg_ok "No update required. Already at ${LATEST}."
    exit 0
  fi

  local WAS_ENABLED=0
  if systemctl is-enabled --quiet switchyard 2>/dev/null; then
    WAS_ENABLED=1
  fi
  # Record the active state too: an operator-started (but not enabled)
  # service must resume after the update instead of being left stopped.
  local WAS_ACTIVE=0
  if systemctl is-active --quiet switchyard 2>/dev/null; then
    WAS_ACTIVE=1
  fi
  # A service that was never enabled (no provider key configured yet)
  # stays disabled after the update, matching the installer's offline
  # waiver: a binary-only update never enables a credential-less
  # server whose dry-run would fail.
  local SHOULD_RUN=0
  if [[ "$WAS_ACTIVE" -eq 1 || "$WAS_ENABLED" -eq 1 ]]; then
    SHOULD_RUN=1
  fi

  # Build the new release in a staging cargo root BEFORE stopping the
  # service, so a failed build leaves the previous release serving
  # untouched. From here on, every failure branch restarts the
  # previous binary (explicit systemctl start, mirroring ct/mira.sh):
  # an explicit stop is not recovered by Restart=on-failure, so a
  # failed update must never leave a running service stopped.
  rollback_update() {
    rm -rf /opt/switchyard/stage.new
    if [[ "$SHOULD_RUN" -eq 1 ]]; then
      systemctl start switchyard || true
    fi
  }
  msg_info "Building Switchyard ${LATEST} (cargo install, can take a few minutes)"
  rm -rf /opt/switchyard/stage.new /opt/switchyard/stage.prev
  mkdir -p /opt/switchyard/stage.new
  if ! runuser -u switchyard -- env HOME=/opt/switchyard RUSTUP_HOME=/opt/switchyard/.rustup CARGO_HOME=/opt/switchyard/.cargo \
    /opt/switchyard/.cargo/bin/cargo install --locked --version "${LATEST}" --root /opt/switchyard/stage.new switchyard-server; then
    rollback_update
    msg_error "Failed to build Switchyard ${LATEST}; previous version left running"
    exit 1
  fi
  if [[ ! -x /opt/switchyard/stage.new/bin/switchyard-server ]] ||
    ! runuser -u switchyard -- /opt/switchyard/stage.new/bin/switchyard-server --version >/dev/null 2>&1; then
    rollback_update
    msg_error "Staged Switchyard ${LATEST} binary does not run; previous version left running"
    exit 1
  fi
  msg_ok "Built Switchyard ${LATEST}"

  msg_info "Stopping Service"
  systemctl stop switchyard
  msg_ok "Stopped Service"

  # New binary is ready: swap it in, keeping the previous binary as
  # the rollback backup until activation is confirmed healthy below.
  if [[ -f /opt/switchyard/bin/switchyard-server ]]; then
    mv /opt/switchyard/bin/switchyard-server /opt/switchyard/bin/switchyard-server.prev
  fi
  mv /opt/switchyard/stage.new/bin/switchyard-server /opt/switchyard/bin/switchyard-server
  rm -rf /opt/switchyard/stage.new
  echo "${LATEST}" >/opt/switchyard/.update-pending
  chown switchyard:switchyard /opt/switchyard/.update-pending /opt/switchyard/bin/switchyard-server

  if [[ "$SHOULD_RUN" -eq 1 ]]; then
    msg_info "Starting Service"
    if ! systemctl start switchyard || ! systemctl is-active --quiet switchyard; then
      msg_error "Switchyard failed to start after update; check: journalctl -u switchyard"
      exit 1
    fi
    msg_ok "Started Service"

    msg_info "Waiting for Switchyard to become healthy"
    local switchyard_healthy=""
    local switchyard_health_deadline=$((SECONDS + 30))
    local switchyard_time_left switchyard_curl_max_time
    while ((SECONDS < switchyard_health_deadline)); do
      switchyard_time_left=$((switchyard_health_deadline - SECONDS))
      if ((switchyard_time_left <= 0)); then
        break
      fi
      switchyard_curl_max_time="${switchyard_time_left}"
      if ((switchyard_curl_max_time > 5)); then
        switchyard_curl_max_time=5
      fi
      if curl -fsS --connect-timeout 2 --max-time "${switchyard_curl_max_time}" "http://127.0.0.1:4000/health" >/dev/null 2>&1; then
        switchyard_healthy="yes"
        break
      fi
      switchyard_time_left=$((switchyard_health_deadline - SECONDS))
      if ((switchyard_time_left > 1)); then
        switchyard_time_left=1
      fi
      if ((switchyard_time_left > 0)); then
        sleep "${switchyard_time_left}"
      fi
    done
    if [[ -z "$switchyard_healthy" ]]; then
      msg_error "Switchyard did not become healthy within 30 seconds after update. Check: journalctl -u switchyard"
      exit 1
    fi
    msg_ok "Switchyard is healthy"
  else
    msg_warn "Switchyard service was not running and is not enabled (no provider key configured yet); skipping restart. After editing /etc/switchyard/switchyard.env run: systemctl enable --now switchyard"
  fi

  # Activation confirmed: only now record the release as installed,
  # drop the pending marker and the previous binary. A failure above
  # leaves .update-pending in place so a same-tag retry resumes
  # activation instead of claiming "No update required".
  echo "${LATEST}" >/opt/switchyard/VERSION
  chown switchyard:switchyard /opt/switchyard/VERSION
  rm -f /opt/switchyard/.update-pending
  rm -f /opt/switchyard/bin/switchyard-server.prev

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Switchyard is an LLM routing gateway (OpenAI/Anthropic-compatible). Call model 'switchyard' at ${IP}:4000/v1 - routing picks efficient vs capable models per request.${CL}"
echo -e "${INFO}${YW} Before first use, set a provider key in /etc/switchyard/switchyard.env (mode 0600) and your models in /etc/switchyard/routes.toml, validate with switchyard-server --dry-run, then run: systemctl enable --now switchyard${CL}"
echo -e "${INFO}${YW} The standalone server is upstream's demo/evaluation deployment (not a supported production path) and has no built-in client authentication: it binds 0.0.0.0:4000 over plain HTTP with your provider keys, so restrict network access to trusted clients only and put an HTTPS reverse proxy in front before exposing it beyond your LAN.${CL}"
