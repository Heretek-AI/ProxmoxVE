#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
readonly CURL_HTTPS_PROTO="=https"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/exo-explore/exo

APP="EXO"
var_tags="${var_tags:-ai;llm;inference;cluster}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_exo_version="${var_exo_version:-}"

header_info "$APP"
variables
# Pin the slug after variables() so it cannot drift from the shipped
# installer path install/exo-install.sh (cf. ct/mira.sh, #662/#704
# pattern): variables() derives NSAPP/var_install from APP.
NSAPP="exo"
var_install="${NSAPP}-install"
color
catch_errors

function exo_wait_healthy() {
  local deadline=$((SECONDS + 60))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:52415/" 2>/dev/null || true)"
    case "${code}" in
    2* | 3*) return 0 ;;
    esac
    sleep 2
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/exo/.venv/bin/exo ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Serialize concurrent updates in this guest: the staging swap
  # (/opt/exo/src.new, /opt/exo/src.prev) must not be overwritten by a
  # second run while the first is still building. Hold the lock from
  # before the version read until the update completes or rolls back.
  local LOCK_FILE="/run/exo-update.lock"
  exec 9>"${LOCK_FILE}" || {
    msg_error "Cannot open update lock ${LOCK_FILE}"
    exit 1
  }
  if ! flock -n 9; then
    msg_error "Another EXO update is already running (lock ${LOCK_FILE} held); aborting"
    exit 1
  fi

  # Toolchain installed by install/exo-install.sh: uv in /usr/local/bin,
  # rustup cargo under /root/.cargo (needed to rebuild the exo-rs
  # workspace member during uv sync), node/npm from apt.
  export PATH="/root/.cargo/bin:/usr/local/bin:${PATH}"
  export UV_CACHE_DIR="${UV_CACHE_DIR:-/var/cache/uv}"

  local PENDING_FILE="/etc/exo/.update-pending"
  local CURRENT=""
  CURRENT="$(tr -d '[:space:]' </opt/exo/VERSION 2>/dev/null || true)"

  # Upstream ships no Linux release assets (the v1.0.71 release asset is
  # the macOS app .dmg) and no PyPI package; the supported Linux install
  # is the tagged source tarball plus uv sync. Upstream publishes no
  # checksum file for the source tarball, so integrity for the pinned
  # release recorded in install/exo-install.sh is verified against its
  # recorded SHA-256, and every other tag is fetched HTTPS-only.
  local LATEST=""
  if [[ -n "${var_exo_version:-}" && "${var_exo_version}" != "latest" ]]; then
    LATEST="v${var_exo_version#v}"
  else
    LATEST="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 10 --max-time 30 \
      https://api.github.com/repos/exo-explore/exo/releases/latest 2>/dev/null |
      jq -r '.tag_name // empty' 2>/dev/null || true)"
    if [[ ! "${LATEST}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      LATEST="$(curl -fsSI --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 10 --max-time 30 \
        https://github.com/exo-explore/exo/releases/latest 2>/dev/null |
        grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
    fi
  fi
  if [[ ! "${LATEST}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the latest EXO release tag"
    exit 1
  fi
  # Fast path only for a confirmed-completed update: the pending marker
  # is written before the swap and removed only once the service is
  # healthy, so a same-tag retry after a failed activation resumes the
  # swap instead of reporting "No update required".
  if [[ -n "$CURRENT" && "v${CURRENT#v}" == "$LATEST" && ! -f "$PENDING_FILE" ]]; then
    msg_ok "No update required. Already at ${LATEST}."
    exit 0
  fi

  # Download, verify (pinned release), extract and build the dashboard
  # BEFORE stopping the service, so a failed transfer, verification or
  # build leaves the previous release serving untouched.
  msg_info "Downloading EXO ${LATEST}"
  local EXO_TMP=""
  EXO_TMP="$(mktemp -d)"
  local EXO_TGZ="exo-${LATEST}.tar.gz"
  if ! curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    "https://github.com/exo-explore/exo/archive/refs/tags/${LATEST}.tar.gz" -o "${EXO_TMP}/${EXO_TGZ}"; then
    rm -rf "$EXO_TMP"
    msg_error "Failed to download EXO ${LATEST}; service left running on previous version"
    exit 1
  fi
  msg_ok "Downloaded EXO ${LATEST}"
  if [[ "$LATEST" == "v1.0.71" ]]; then
    msg_info "Verifying EXO ${LATEST} checksum"
    if ! echo "d6673fe5e23ddecbf3014e1cab03a6eb2af19428301ec628ab49838c9ee42c56  ${EXO_TMP}/${EXO_TGZ}" | sha256sum -c - >/dev/null 2>&1; then
      rm -rf "$EXO_TMP"
      msg_error "Checksum verification failed for ${EXO_TGZ}; service left running on previous version"
      exit 1
    fi
    msg_ok "Verified EXO ${LATEST} checksum"
  fi
  mkdir -p "${EXO_TMP}/new"
  if ! tar xzf "${EXO_TMP}/${EXO_TGZ}" -C "${EXO_TMP}/new" --strip-components=1 ||
    [[ ! -f "${EXO_TMP}/new/pyproject.toml" || ! -f "${EXO_TMP}/new/dashboard/package.json" ]]; then
    rm -rf "$EXO_TMP"
    msg_error "Failed to extract EXO ${LATEST}; service left running on previous version"
    exit 1
  fi
  msg_info "Building EXO dashboard for ${LATEST}"
  if ! (cd "${EXO_TMP}/new/dashboard" && npm install --ignore-scripts --no-audit --no-fund && npm run build); then
    rm -rf "$EXO_TMP"
    msg_error "Failed to build the EXO dashboard for ${LATEST}; service left running on previous version"
    exit 1
  fi
  msg_ok "Built EXO dashboard for ${LATEST}"

  local was_enabled=0
  if systemctl is-enabled --quiet exo 2>/dev/null; then
    was_enabled=1
  fi
  # Record the active state too: an operator-started (but not enabled)
  # service must resume after the update instead of being left stopped.
  local was_active=0
  if systemctl is-active --quiet exo 2>/dev/null; then
    was_active=1
  fi
  local should_run=0
  if [[ "$was_active" -eq 1 || "$was_enabled" -eq 1 ]]; then
    should_run=1
  fi
  local venv_touched=0

  # From here on, every failure branch rolls back to the previous
  # source tree (kept at /opt/exo/src.prev), re-syncs its environment
  # if the fixed venv (/opt/exo/.venv) was already upgraded, and
  # restarts the previous release: an explicit stop is not recovered
  # by Restart=on-failure, so a failed update must never leave a
  # running service stopped. The marker in root-owned /etc/exo is
  # kept on failure so a retry resumes instead of claiming success;
  # /etc/exo/exo.env and the model data under /var/lib/exo are never
  # touched by the update. /opt/exo stays root-owned throughout: the
  # exo service user only reads/executes it, never writes it.
  rollback_update() {
    systemctl stop exo 2>/dev/null || true
    rm -rf /opt/exo/src.new
    if [[ -d /opt/exo/src.prev ]]; then
      rm -rf /opt/exo/src
      mv /opt/exo/src.prev /opt/exo/src
    fi
    if [[ "${venv_touched}" -eq 1 && -d /opt/exo/src ]] &&
      ! UV_PROJECT_ENVIRONMENT=/opt/exo/.venv uv sync --project /opt/exo/src --extra mlx-cpu --no-build; then
      msg_error "Rollback re-sync of the previous EXO version failed; check: journalctl -u exo"
    fi
    rm -rf "${EXO_TMP}"
    if [[ "${should_run}" -eq 1 ]]; then
      systemctl start exo || true
    fi
  }

  if [[ -L "$PENDING_FILE" ]]; then
    msg_error "Refusing to follow symlink at pending marker ${PENDING_FILE}"
    exit 1
  fi
  printf '%s\n' "${LATEST}" >"$PENDING_FILE"

  msg_info "Stopping Service"
  systemctl stop exo
  msg_ok "Stopped Service"

  msg_info "Updating EXO to ${LATEST}"
  rm -rf /opt/exo/src.new /opt/exo/src.prev
  cp -a "${EXO_TMP}/new" /opt/exo/src.new
  if [[ -d /opt/exo/src ]]; then
    mv /opt/exo/src /opt/exo/src.prev
  fi
  mv /opt/exo/src.new /opt/exo/src
  venv_touched=1
  if ! UV_PROJECT_ENVIRONMENT=/opt/exo/.venv uv sync --project /opt/exo/src --extra mlx-cpu --no-build; then
    rollback_update
    msg_error "Failed to install EXO ${LATEST} into /opt/exo/.venv; previous version restarted (pending marker kept for retry)"
    exit 1
  fi
  if ! runuser -u exo -- env HOME=/var/lib/exo XDG_CONFIG_HOME=/var/lib/exo/.config XDG_DATA_HOME=/var/lib/exo/.local/share XDG_CACHE_HOME=/var/lib/exo/.cache /opt/exo/.venv/bin/exo --version >/dev/null 2>&1; then
    rollback_update
    msg_error "EXO ${LATEST} entry point does not run from /opt/exo/.venv after update; previous version restarted (pending marker kept for retry)"
    exit 1
  fi
  rm -rf "${EXO_TMP}"
  msg_ok "Updated EXO to ${LATEST}"

  if [[ "${should_run}" -eq 1 ]]; then
    msg_info "Starting Service"
    if ! systemctl start exo || ! exo_wait_healthy; then
      rollback_update
      msg_error "EXO failed to start after update; previous version restarted (pending marker kept for retry). Check: journalctl -u exo"
      exit 1
    fi
    msg_ok "Started Service"
    msg_ok "EXO is healthy"
  else
    msg_warn "EXO service was not running and is not enabled; skipping restart. After editing /etc/exo/exo.env run: systemctl enable --now exo"
  fi

  # Activation confirmed: only now record the release as installed,
  # drop the pending marker and the previous source tree.
  echo "${LATEST#v}" >/opt/exo/VERSION
  rm -f "$PENDING_FILE"
  rm -rf /opt/exo/src.prev

  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:52415${CL}"
echo -e "${INFO}${YW} EXO has no built-in authentication: keep it on a trusted LAN (or behind your HTTPS reverse proxy).${CL}"
