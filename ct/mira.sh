#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://miracode.ai/ | https://github.com/miracodeai/mira

APP="Mira"
var_tags="${var_tags:-ai;code-review;ci}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_mira_version="${var_mira_version:-}"
export var_mira_openrouter_api_key="${var_mira_openrouter_api_key:-}"
export var_mira_github_app_id="${var_mira_github_app_id:-}"
export var_mira_github_private_key="${var_mira_github_private_key:-}"
export var_mira_webhook_secret="${var_mira_webhook_secret:-}"
export var_mira_admin_password="${var_mira_admin_password:-}"
export var_mira_model="${var_mira_model:-}"

header_info "$APP"
variables
# Pin the slug after variables() so it cannot drift from the shipped
# installer path install/mira-install.sh (cf. ct/netboot-xyz.sh,
# #662/#704 pattern): variables() derives NSAPP/var_install from APP.
NSAPP="mira"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/mira/venv/bin/mira ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Serialize concurrent updates in this guest: the rollback backup
  # (/opt/mira/src.prev, venv.prev) must not be overwritten by a second
  # run while the first is still building. Hold the lock from before
  # the version read until the update completes or rolls back.
  local LOCK_FILE="/run/mira-update.lock"
  exec 9>"${LOCK_FILE}" || {
    msg_error "Cannot open update lock ${LOCK_FILE}"
    exit 1
  }
  if ! flock -n 9; then
    msg_error "Another Mira update is already running (lock ${LOCK_FILE} held); aborting"
    exit 1
  fi

  # Upstream ships no release assets and no PyPI package (the v0.11.1
  # GitHub release has an empty asset list; pypi.org has no
  # mira-reviewer distribution); the supported source install is the
  # tagged source tarball (pyproject.toml [serve] extras) plus the
  # npm-built dashboard UI. Upstream publishes no checksum file for
  # the source tarball, so integrity for the pinned release recorded
  # in install/mira-install.sh is verified against its recorded
  # SHA-256, and every other tag is fetched HTTPS-only (see below).
  local CURRENT=""
  CURRENT="$(tr -d '[:space:]' </opt/mira/VERSION 2>/dev/null || true)"
  if [[ -z "$CURRENT" ]]; then
    CURRENT="$(/opt/mira/venv/bin/mira --version 2>/dev/null | awk '{print $NF}')"
  fi
  local LATEST=""
  if [[ -n "${var_mira_version:-}" && "${var_mira_version}" != "latest" ]]; then
    LATEST="v${var_mira_version#v}"
  else
    LATEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 10 --max-time 30 \
      https://api.github.com/repos/miracodeai/mira/releases/latest 2>/dev/null |
      jq -r '.tag_name // empty' 2>/dev/null || true)"
    if [[ ! "${LATEST}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      LATEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 10 --max-time 30 \
        https://github.com/miracodeai/mira/releases/latest 2>/dev/null |
        grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
    fi
  fi
  if [[ ! "${LATEST}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the latest Mira release tag"
    exit 1
  fi
  # Fast path only for a confirmed-completed update: a pending marker
  # is written after the swap but removed only once the service is
  # healthy, so a same-tag retry after a failed start resumes
  # activation instead of reporting "No update required".
  if [[ -n "$CURRENT" && "v${CURRENT#v}" == "$LATEST" && ! -f /opt/mira/.update-pending ]]; then
    msg_ok "No update required. Already at ${LATEST}."
    exit 0
  fi

  # Download, verify (pinned release) and extract BEFORE stopping the
  # service, so a failed transfer or verification leaves the previous
  # release serving untouched.
  msg_info "Downloading Mira ${LATEST}"
  local MIRA_TMP=""
  MIRA_TMP="$(mktemp -d)"
  local MIRA_TGZ="mira-${LATEST}.tar.gz"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
    "https://github.com/miracodeai/mira/archive/refs/tags/${LATEST}.tar.gz" -o "${MIRA_TMP}/${MIRA_TGZ}"; then
    rm -rf "$MIRA_TMP"
    msg_error "Failed to download Mira ${LATEST}; service left running on previous version"
    exit 1
  fi
  msg_ok "Downloaded Mira ${LATEST}"
  if [[ "$LATEST" == "v0.11.1" ]]; then
    msg_info "Verifying Mira ${LATEST} checksum"
    if ! echo "e86ae323955096984a67c6accf56e6a48076204faa54760baacffead40851260  ${MIRA_TMP}/${MIRA_TGZ}" | sha256sum -c - >/dev/null 2>&1; then
      rm -rf "$MIRA_TMP"
      msg_error "Checksum verification failed for ${MIRA_TGZ}; service left running on previous version"
      exit 1
    fi
    msg_ok "Verified Mira ${LATEST} checksum"
  fi
  mkdir -p "${MIRA_TMP}/new"
  if ! tar xzf "${MIRA_TMP}/${MIRA_TGZ}" -C "${MIRA_TMP}/new" --strip-components=1 ||
    [[ ! -f "${MIRA_TMP}/new/pyproject.toml" || ! -f "${MIRA_TMP}/new/ui/mira/package.json" ]]; then
    rm -rf "$MIRA_TMP"
    msg_error "Failed to extract Mira ${LATEST}; service left running on previous version"
    exit 1
  fi

  local WAS_ENABLED=0
  if systemctl is-enabled --quiet mira 2>/dev/null; then
    WAS_ENABLED=1
  fi
  # Record the active state too: an operator-started (but not enabled)
  # service must resume after the update instead of being left stopped.
  local WAS_ACTIVE=0
  if systemctl is-active --quiet mira 2>/dev/null; then
    WAS_ACTIVE=1
  fi
  local SHOULD_RUN=0
  if [[ "$WAS_ACTIVE" -eq 1 || "$WAS_ENABLED" -eq 1 ]]; then
    SHOULD_RUN=1
  fi

  msg_info "Stopping Service"
  systemctl stop mira
  msg_ok "Stopped Service"

  # Build the new release in a separate staging source tree + venv
  # and keep the previous pair (/opt/mira/src + /opt/mira/venv) intact
  # until the new pair is ready, so any build failure can restart the
  # previous backend and dashboard together. From here on, every
  # failure branch restarts the previous release (explicit systemctl
  # start, mirroring ct/keto.sh): an explicit stop is not recovered by
  # Restart=on-failure, so a failed update must never leave a running
  # service stopped. The operator config (/etc/mira/mira.yaml) and
  # secrets (/etc/mira/mira.env) are never touched by the update.
  rollback_update() {
    rm -rf /opt/mira/src.new /opt/mira/venv.new
    rm -rf "$MIRA_TMP"
    if [[ "$SHOULD_RUN" -eq 1 ]]; then
      systemctl start mira || true
    fi
  }
  msg_info "Updating Mira to ${LATEST}"
  rm -rf /opt/mira/src.new /opt/mira/venv.new /opt/mira/src.prev /opt/mira/venv.prev
  cp -a "${MIRA_TMP}/new" /opt/mira/src.new
  chown -R mira:mira /opt/mira/src.new
  if ! runuser -u mira -- env HOME=/opt/mira python3 -m venv /opt/mira/venv.new ||
    ! runuser -u mira -- env HOME=/opt/mira \
      /opt/mira/venv.new/bin/pip install --quiet "/opt/mira/src.new[serve]"; then
    rollback_update
    msg_error "Failed to install Mira ${LATEST} into the staging venv; restarting previous version"
    exit 1
  fi
  if ! runuser -u mira -- env HOME=/opt/mira npm --prefix /opt/mira/src.new/ui/mira ci --ignore-scripts --no-audit --no-fund ||
    ! runuser -u mira -- env HOME=/opt/mira npm --prefix /opt/mira/src.new/ui/mira run build; then
    rollback_update
    msg_error "Failed to build the Mira dashboard UI for ${LATEST}; restarting previous version"
    exit 1
  fi

  # New pair is ready: swap it in, keeping the previous pair as the
  # rollback backup until activation is confirmed healthy below.
  if [[ -d /opt/mira/src ]]; then
    mv /opt/mira/src /opt/mira/src.prev
  fi
  if [[ -d /opt/mira/venv ]]; then
    mv /opt/mira/venv /opt/mira/venv.prev
  fi
  mv /opt/mira/src.new /opt/mira/src
  mv /opt/mira/venv.new /opt/mira/venv
  echo "${LATEST}" >/opt/mira/.update-pending
  chown mira:mira /opt/mira/.update-pending
  # A venv is not relocatable: its console scripts embed the creation
  # path (/opt/mira/venv.new/bin/python) in their shebangs, so after
  # the rename ExecStart would fail with "bad interpreter". Regenerate
  # the new release's scripts at the final path (deps are already in
  # the moved venv; --no-deps keeps this offline) and prove the entry
  # point runs before anything is marked complete.
  if ! runuser -u mira -- env HOME=/opt/mira \
    /opt/mira/venv/bin/python -m pip install --quiet --force-reinstall --no-deps "/opt/mira/src[serve]"; then
    msg_error "Failed to finalize Mira ${LATEST} console scripts at /opt/mira/venv (pending marker kept for retry)"
    exit 1
  fi
  if ! runuser -u mira -- env HOME=/opt/mira /opt/mira/venv/bin/mira --version >/dev/null 2>&1; then
    msg_error "Mira ${LATEST} entry point does not run from /opt/mira/venv after update (pending marker kept for retry)"
    exit 1
  fi
  rm -rf "$MIRA_TMP"
  msg_ok "Updated Mira to ${LATEST}"

  if [[ "$SHOULD_RUN" -eq 1 ]]; then
    msg_info "Starting Service"
    if ! systemctl start mira || ! systemctl is-active --quiet mira; then
      msg_error "Mira failed to start after update; check: journalctl -u mira"
      exit 1
    fi
    msg_ok "Started Service"

    msg_info "Waiting for Mira to become healthy"
    local MIRA_PROBE_SCHEME="http"
    local MIRA_HEALTHY=""
    local MIRA_HEALTH_DEADLINE=$((SECONDS + 30))
    local MIRA_TIME_LEFT MIRA_CURL_MAX_TIME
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
      msg_error "Mira did not become healthy within 30 seconds after update. Check: journalctl -u mira"
      exit 1
    fi
    msg_ok "Mira is healthy"
  else
    msg_warn "Mira service was not running and is not enabled (no platform credentials configured yet); skipping restart. After editing /etc/mira/mira.env run: systemctl enable --now mira"
  fi

  # Activation confirmed: only now record the release as installed,
  # drop the pending marker and the previous pair. A failure above
  # leaves .update-pending in place so a same-tag retry resumes
  # activation instead of claiming "No update required".
  echo "${LATEST#v}" >/opt/mira/VERSION
  chown mira:mira /opt/mira/VERSION
  rm -f /opt/mira/.update-pending
  rm -rf /opt/mira/src.prev /opt/mira/venv.prev

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8000${CL}"
echo -e "${INFO}${YW} Dashboard login is 'admin'. If var_mira_admin_password was set it is the initial password; otherwise a random one is in /opt/mira/data/indexes/initial_admin_password (mode 0600) - log in, change it, then delete that file.${CL}"
echo -e "${INFO}${YW} Mira only enables a webhook route when its credentials are set. A credential-less install starts with inert GitLab placeholders (MIRA_GITLAB_TOKEN=REPLACE-WITH-YOUR-GITLAB-TOKEN plus a generated MIRA_GITLAB_WEBHOOK_SECRET in /etc/mira/mira.env, mode 0600): replace them (or configure the GitHub App trio via MIRA_GITHUB_*), set OPENROUTER_API_KEY, then run: systemctl restart mira. Model defaults live in /etc/mira/mira.yaml.${CL}"
echo -e "${INFO}${YW} Upstream serves the dashboard over plain HTTP on this port; put it behind your HTTPS reverse proxy before exposing it beyond your LAN.${CL}"
