#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/keto | Docs: https://www.ory.com/docs/keto/reference/configuration

APP="Ory Keto"
var_tags="${var_tags:-auth;security;permissions}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# ("oryketo-install"), but the shipped installer is
# install/keto-install.sh. Set the slug AFTER variables()
# (cf. ct/netboot-xyz.sh, #662/#704 pattern).
NSAPP="keto"
var_install="${NSAPP}-install"
color
catch_errors

function keto_migrate_and_start() {
  # $1 = pending-update marker file. Migrates, starts Keto, verifies it
  # is active, and only then clears the marker. On any failure the
  # marker is kept so a retry resumes here instead of reporting
  # "No update required" from the already-replaced binary version.
  local pending_file="$1"
  msg_info "Running Database Migrations"
  if ! runuser -u keto -- /opt/keto/keto migrate up -y -c /etc/keto/keto.yml >/dev/null; then
    msg_error "Keto database migration failed; pending update marker kept at ${pending_file} - rerun the update to retry"
    return 1
  fi
  msg_ok "Ran Database Migrations"

  msg_info "Starting Service"
  if ! systemctl start keto || ! systemctl is-active --quiet keto; then
    msg_error "Keto failed to start after update (pending marker kept at ${pending_file}); check: journalctl -u keto"
    return 1
  fi
  msg_ok "Started Service"
  rm -f "$pending_file"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/keto/keto ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Marker written just before the binary swap and cleared only after
  # migration + verified startup. A previous attempt that replaced the
  # binary but failed later must resume migration/startup on retry —
  # the binary version alone cannot tell (it already equals latest).
  local PENDING_FILE="/var/lib/keto/.update-pending"

  msg_info "Checking for Updates"
  # Probe as the keto user (root only executes the binary for updates).
  CURRENT_VERSION="$(runuser -u keto -- /opt/keto/keto version | awk '/^Version:/ {print $2}')"
  LATEST_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/ory/keto/releases/latest | jq -r .tag_name)"

  if [[ -f "$PENDING_FILE" ]]; then
    msg_info "Resuming pending Keto update"
    keto_migrate_and_start "$PENDING_FILE" || exit 1
    msg_ok "Updated successfully!"
    exit
  fi

  if [[ -z "$LATEST_VERSION" || "$CURRENT_VERSION" == "$LATEST_VERSION" ]]; then
    msg_ok "No update required. Already at ${CURRENT_VERSION}."
    exit
  fi
  # Only the *_sqlite_* builds have sqlite compiled in; they are required
  # for the sqlite DSN in /etc/keto/keto.yml.
  case "$(dpkg --print-architecture)" in
  amd64) KETO_ASSET="keto_${LATEST_VERSION#v}-linux_sqlite_64bit.tar.gz" ;;
  arm64) KETO_ASSET="keto_${LATEST_VERSION#v}-linux_sqlite_arm64.tar.gz" ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture)"
    exit 1
    ;;
  esac

  # Download, verify and extract BEFORE stopping the service: a failed
  # download or checksum mismatch leaves Keto running untouched (an
  # explicit stop is not recovered by Restart=on-failure).
  msg_info "Downloading Ory Keto ${LATEST_VERSION}"
  KETO_TMP="$(mktemp -d)"
  RELEASE_URL="https://github.com/ory/keto/releases/download/${LATEST_VERSION}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${KETO_TMP}/${KETO_ASSET}" "${RELEASE_URL}/${KETO_ASSET}" ||
    ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${KETO_TMP}/checksums.txt" "${RELEASE_URL}/checksums.txt"; then
    rm -rf "${KETO_TMP}"
    msg_error "Failed to download Keto ${LATEST_VERSION}; service left running on previous version"
    exit 1
  fi
  EXPECTED_SHA256="$(awk -v f="${KETO_ASSET}" '$2 == f {print $1}' "${KETO_TMP}/checksums.txt")"
  ACTUAL_SHA256="$(sha256sum "${KETO_TMP}/${KETO_ASSET}" | awk '{print $1}')"
  if [[ -z "$EXPECTED_SHA256" || "$EXPECTED_SHA256" != "$ACTUAL_SHA256" ]]; then
    rm -rf "${KETO_TMP}"
    msg_error "Checksum verification failed for ${KETO_ASSET}; aborting update."
    exit 1
  fi
  if ! tar -xzf "${KETO_TMP}/${KETO_ASSET}" -C "${KETO_TMP}" keto; then
    rm -rf "${KETO_TMP}"
    msg_error "Failed to extract ${KETO_ASSET}; aborting update."
    exit 1
  fi

  msg_info "Stopping Service"
  systemctl stop keto
  msg_ok "Stopped Service"

  # Record pending work before the swap (cleared by
  # keto_migrate_and_start only after migration + startup succeed).
  printf '%s\n' "$LATEST_VERSION" >"$PENDING_FILE"

  msg_info "Updating Ory Keto to ${LATEST_VERSION}"
  if ! install -m 0755 "${KETO_TMP}/keto" /opt/keto/keto.new || ! mv -f /opt/keto/keto.new /opt/keto/keto; then
    # Binary unchanged (atomic .new + mv): clear the marker and restart.
    rm -f "$PENDING_FILE"
    rm -rf "${KETO_TMP}"
    msg_error "Failed to install updated Keto binary; restarting previous version"
    systemctl start keto || true
    exit 1
  fi
  rm -rf "${KETO_TMP}"
  msg_ok "Updated Ory Keto"

  keto_migrate_and_start "$PENDING_FILE" || exit 1
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Read (check) API:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4466${CL}"
echo -e "${INFO}${YW} Write (admin) API:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4467${CL}"
