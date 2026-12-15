#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jaroslawhartman/withings-sync

APP="Withings Sync"
var_tags="${var_tags:-health;fitness;garmin}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# ("withingssync-install"), which does not match the real installer
# path install/withings-sync-install.sh. Set the slug AFTER variables()
# (pattern: ct/netboot-xyz.sh).
NSAPP="withings-sync"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/withings-sync/venv/bin/withings-sync ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Checking for Updates"
  CURRENT=$(cat /opt/withings-sync/VERSION 2>/dev/null ||
    /opt/withings-sync/venv/bin/withings-sync --version 2>/dev/null)
  RELEASE_JSON=$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 \
    "https://pypi.org/pypi/withings-sync/json") || {
      msg_error "Failed to query PyPI for the latest withings-sync release"
      exit 1
    }
  LATEST=$(echo "$RELEASE_JSON" | jq -r '.info.version')
  WHEEL_NAME=$(echo "$RELEASE_JSON" | jq -r \
    '.urls[] | select(.filename | test("^withings_sync-.*-py3-none-any\\.whl$")) | .filename' | head -n1)
  EXPECTED_SHA256=$(echo "$RELEASE_JSON" | jq -r --arg name "$WHEEL_NAME" \
    '.urls[] | select(.filename == $name) | .digests.sha256')
  WHEEL_URL=$(echo "$RELEASE_JSON" | jq -r --arg name "$WHEEL_NAME" \
    '.urls[] | select(.filename == $name) | .url')
  if [[ -z "$LATEST" || "$LATEST" == "null" || -z "$WHEEL_NAME" || "$WHEEL_NAME" == "null" ||
    -z "$EXPECTED_SHA256" || "$EXPECTED_SHA256" == "null" ||
    -z "$WHEEL_URL" || "$WHEEL_URL" == "null" ]]; then
    msg_error "Could not resolve the latest withings-sync wheel on PyPI"
    exit 1
  fi
  msg_ok "Checked for updates"

  if [[ "$CURRENT" == "$LATEST" ]]; then
    msg_ok "No update required. Already at ${LATEST}."
    exit
  fi

  msg_info "Updating withings-sync ${CURRENT} -> ${LATEST}"
  # Stage the wheel under its complete filename in a private directory:
  # pip rejects a suffixless path and validates the wheel filename, and
  # a bare mktemp file is root-owned 0600, unreadable by the withings
  # user pip runs as. Hand the staging directory to withings after the
  # checksum check (permissions stay restrictive; removed after pip).
  WHEEL_DIR=$(mktemp -d)
  WHEEL_TMP="${WHEEL_DIR}/${WHEEL_NAME}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "$WHEEL_URL" -o "$WHEEL_TMP" || {
      rm -rf "$WHEEL_DIR"
      msg_error "Failed to download withings-sync ${LATEST}"
      exit 1
    }
  echo "${EXPECTED_SHA256}  ${WHEEL_TMP}" | sha256sum -c --quiet - || {
    rm -rf "$WHEEL_DIR"
    msg_error "The withings-sync wheel does not match its SHA-256"
    exit 1
  }
  chown -R withings:withings "$WHEEL_DIR"
  runuser -u withings -- env HOME=/opt/withings-sync \
    /opt/withings-sync/venv/bin/pip install --quiet --upgrade "$WHEEL_TMP" || {
      rm -rf "$WHEEL_DIR"
      msg_error "Failed to install withings-sync ${LATEST} into the venv"
      exit 1
    }
  rm -rf "$WHEEL_DIR"
  echo "$LATEST" >/opt/withings-sync/VERSION
  chown withings:withings /opt/withings-sync/VERSION
  msg_ok "Updated withings-sync"

  msg_info "Reloading systemd units"
  systemctl daemon-reload
  msg_ok "Reloaded systemd units"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} One-time interactive authorization is required before scheduling:${CL}"
echo -e "${TAB}pct exec ${CTID} -- runuser -u withings -- bash -c 'set -a; . /opt/withings-sync/withings-sync.env && set +a && cd /opt/withings-sync/config && exec env HOME=/opt/withings-sync /opt/withings-sync/venv/bin/withings-sync --config-folder /opt/withings-sync/config'${CL}"
echo -e "${INFO}${YW} Then enable the periodic sync timer:${CL}"
echo -e "${TAB}pct exec ${CTID} -- systemctl enable --now withings-sync.timer${CL}"
