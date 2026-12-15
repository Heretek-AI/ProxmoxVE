#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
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
    exit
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
    LATEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
      https://api.github.com/repos/miracodeai/mira/releases/latest 2>/dev/null |
      jq -r '.tag_name // empty' 2>/dev/null || true)"
    if [[ ! "${LATEST}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      LATEST="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
        https://github.com/miracodeai/mira/releases/latest 2>/dev/null |
        grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
    fi
  fi
  if [[ ! "${LATEST}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the latest Mira release tag"
    exit 1
  fi
  if [[ -n "$CURRENT" && "v${CURRENT#v}" == "$LATEST" ]]; then
    msg_ok "No update required. Already at ${LATEST}."
    exit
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

  msg_info "Stopping Service"
  systemctl stop mira
  msg_ok "Stopped Service"

  # From here on, every failure branch restarts the previous release
  # (explicit systemctl start, mirroring ct/keto.sh): an explicit stop
  # is not recovered by Restart=on-failure, so a failed update must
  # never leave the service stopped. The operator config
  # (/etc/mira/mira.yaml) and secrets (/etc/mira/mira.env) are never
  # touched by the update.
  msg_info "Updating Mira to ${LATEST}"
  rm -rf /opt/mira/src.prev
  if [[ -d /opt/mira/src ]]; then
    mv /opt/mira/src /opt/mira/src.prev
  fi
  cp -a "${MIRA_TMP}/new" /opt/mira/src
  chown -R mira:mira /opt/mira/src
  if ! runuser -u mira -- env HOME=/opt/mira \
    /opt/mira/venv/bin/pip install --quiet --upgrade "/opt/mira/src[serve]"; then
    rm -rf /opt/mira/src
    if [[ -d /opt/mira/src.prev ]]; then
      mv /opt/mira/src.prev /opt/mira/src
    fi
    rm -rf "$MIRA_TMP"
    msg_error "Failed to install Mira ${LATEST} into the venv; restarting previous version"
    if [[ "$WAS_ENABLED" -eq 1 ]]; then
      systemctl start mira || true
    fi
    exit 1
  fi
  if ! runuser -u mira -- env HOME=/opt/mira npm --prefix /opt/mira/src/ui/mira ci --no-audit --no-fund ||
    ! runuser -u mira -- env HOME=/opt/mira npm --prefix /opt/mira/src/ui/mira run build; then
    rm -rf /opt/mira/src
    if [[ -d /opt/mira/src.prev ]]; then
      mv /opt/mira/src.prev /opt/mira/src
    fi
    rm -rf "$MIRA_TMP"
    msg_error "Failed to build the Mira dashboard UI for ${LATEST}; restarting previous version"
    if [[ "$WAS_ENABLED" -eq 1 ]]; then
      systemctl start mira || true
    fi
    exit 1
  fi
  echo "${LATEST#v}" >/opt/mira/VERSION
  chown mira:mira /opt/mira/VERSION
  rm -rf /opt/mira/src.prev "$MIRA_TMP"
  msg_ok "Updated Mira to ${LATEST}"

  if [[ "$WAS_ENABLED" -eq 1 ]]; then
    msg_info "Starting Service"
    if ! systemctl start mira || ! systemctl is-active --quiet mira; then
      msg_error "Mira failed to start after update; check: journalctl -u mira"
      exit 1
    fi
    msg_ok "Started Service"

    msg_info "Waiting for Mira to become healthy"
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
      if curl -fsS --connect-timeout 2 --max-time "${MIRA_CURL_MAX_TIME}" "http://127.0.0.1:8000/health" >/dev/null 2>&1; then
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
    msg_warn "Mira service is not enabled (no platform credentials configured yet); skipping restart. After editing /etc/mira/mira.env run: systemctl enable --now mira"
  fi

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
echo -e "${INFO}${YW} Mira only enables a webhook route when its credentials are set. Edit /etc/mira/mira.env (mode 0600: OPENROUTER_API_KEY, MIRA_GITHUB_*, MIRA_WEBHOOK_SECRET) and /etc/mira/mira.yaml (model defaults), then run: systemctl enable --now mira${CL}"
echo -e "${INFO}${YW} Upstream serves the dashboard over plain HTTP on this port; put it behind your HTTPS reverse proxy before exposing it beyond your LAN.${CL}"
