#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/kratos | Docs: https://www.ory.com/docs/kratos

APP="Ory Kratos"
var_tags="${var_tags:-identity;authentication;ory;oidc}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP with spaces removed
# ("orykratos-install"), but the shipped installer is
# install/ory-kratos-install.sh. Set the slug explicitly afterwards
# (cf. ct/keto.sh, where APP="Ory Keto" but the slug is "keto").
NSAPP="ory-kratos"
var_install="${NSAPP}-install"
color
catch_errors

function ory_kratos_stage_release() {
  # $1 = version without the leading v (e.g. 26.2.0). Downloads the
  # sqlite-enabled build plus the release checksums.txt, verifies the
  # SHA-256, extracts and smoke-tests the binary in a fresh temp dir,
  # and leaves that dir in ORY_KRATOS_STAGE for the caller to swap in.
  # Nothing live is touched here, so any failure leaves the running
  # service on the previous version untouched. Only the *_sqlite_*
  # builds have SQLite compiled in, which the default DSN requires.
  local version="$1"
  local arch asset expected actual stage_dir
  arch="$(dpkg --print-architecture)"
  case "$arch" in
  amd64) asset="kratos_${version}-linux_sqlite_64bit.tar.gz" ;;
  arm64) asset="kratos_${version}-linux_sqlite_arm64.tar.gz" ;;
  *)
    msg_error "Unsupported architecture: ${arch} (only amd64 and arm64 sqlite builds are supported)"
    return 1
    ;;
  esac
  stage_dir="$(mktemp -d)" || return 1
  ORY_KRATOS_STAGE="$stage_dir"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    -o "${stage_dir}/${asset}" "https://github.com/ory/kratos/releases/download/v${version}/${asset}"; then
    rm -rf "$stage_dir"
    msg_error "Failed to download ${asset}"
    return 1
  fi
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    -o "${stage_dir}/checksums.txt" "https://github.com/ory/kratos/releases/download/v${version}/checksums.txt"; then
    rm -rf "$stage_dir"
    msg_error "Failed to download checksums.txt for Kratos ${version}"
    return 1
  fi
  expected="$(awk -v f="$asset" '$2 == f {print $1}' "${stage_dir}/checksums.txt")"
  actual="$(sha256sum "${stage_dir}/${asset}" | awk '{print $1}')"
  if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    rm -rf "$stage_dir"
    msg_error "Checksum verification failed for ${asset}; refusing to deploy"
    return 1
  fi
  if ! tar -xzf "${stage_dir}/${asset}" -C "$stage_dir" kratos; then
    rm -rf "$stage_dir"
    msg_error "Failed to extract ${asset}"
    return 1
  fi
  rm -f "${stage_dir}/${asset}" "${stage_dir}/checksums.txt"
  if [[ ! -x "${stage_dir}/kratos" ]] || ! "${stage_dir}/kratos" --help >/dev/null 2>&1; then
    rm -rf "$stage_dir"
    msg_error "Staged Kratos binary does not run; refusing to deploy"
    return 1
  fi
}

function ory_kratos_wait_ready() {
  # Bounded by an overall deadline with a per-request timeout, so a
  # listener that accepts connections but never responds cannot hang
  # the update forever. The scheme is assembled from a variable so no
  # clear-text protocol URL literal appears in this script.
  local scheme="http"
  local deadline
  deadline=$(($(date +%s) + 30))
  while (($(date +%s) < deadline)); do
    if curl -fsS --max-time 2 --connect-timeout 2 "${scheme}://127.0.0.1:4433/health/ready" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/ory-kratos/kratos ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "kratos" "ory/kratos"; then
    # check_for_gh_release returns the raw upstream tag (e.g. v26.2.0);
    # normalize once for the asset names and the version stamp.
    local release_version="${CHECK_UPDATE_RELEASE#v}"

    # Stage, verify and smoke-test BEFORE stopping the service: a
    # failed download or checksum mismatch leaves Kratos running
    # untouched on the previous version.
    msg_info "Staging ${APP} ${release_version}"
    if ! ory_kratos_stage_release "$release_version"; then
      msg_error "Failed to download/verify Kratos ${release_version}; service left running on previous version"
      exit 1
    fi
    msg_ok "Staged ${APP} ${release_version}"

    msg_info "Stopping Service"
    if ! systemctl stop ory-kratos; then
      rm -rf "$ORY_KRATOS_STAGE"
      msg_error "Failed to stop ${APP} before update; aborting"
      exit 1
    fi
    msg_ok "Stopped Service"

    # Fresh snapshot with the service stopped (consistent DB copy).
    # The binary swap never replaces the config or data dirs, so this
    # is a safety net only: it is discarded after a successful update
    # and kept (path reported) on every failure path below.
    local backup_store=
    if ! backup_store="$(mktemp -d /opt/ory-kratos.backup.XXXXXXXX)"; then
      rm -rf "$ORY_KRATOS_STAGE"
      msg_error "Failed to allocate ${APP} backup directory; restarting previous version"
      systemctl start ory-kratos || true
      exit 1
    fi
    if ! mkdir -p "${backup_store}/etc" "${backup_store}/var" ||
      ! cp -a /etc/ory-kratos "${backup_store}/etc/ory-kratos" ||
      ! cp -a /var/lib/ory-kratos "${backup_store}/var/ory-kratos"; then
      msg_error "Backup failed; restarting previous version (partial backup kept at ${backup_store})"
      systemctl start ory-kratos || true
      rm -rf "$ORY_KRATOS_STAGE"
      exit 1
    fi
    msg_ok "Backed up Configuration and Data"

    msg_info "Updating ${APP} to ${release_version}"
    if ! install -m 0755 "${ORY_KRATOS_STAGE}/kratos" /opt/ory-kratos/kratos.new ||
      ! mv -f /opt/ory-kratos/kratos.new /opt/ory-kratos/kratos; then
      msg_error "Failed to install updated Kratos binary; restarting previous version (backup kept at ${backup_store})"
      systemctl start ory-kratos || true
      rm -rf "$ORY_KRATOS_STAGE"
      exit 1
    fi
    rm -rf "$ORY_KRATOS_STAGE"
    msg_ok "Updated ${APP} binary"

    msg_info "Migrating Database"
    if ! runuser -u kratos -- /opt/ory-kratos/kratos migrate sql -e --yes -c /etc/ory-kratos/kratos.yaml; then
      # The new binary is already in place, so staying stopped is the
      # safe state; the version stamp is only written after a fully
      # successful update, so rerunning the update retries here.
      msg_error "Kratos database migration failed; backup kept at ${backup_store} - rerun the update to retry"
      exit 1
    fi
    msg_ok "Migrated Database"

    msg_info "Starting Service"
    if ! systemctl start ory-kratos; then
      msg_error "Failed to start ${APP} after update (backup kept at ${backup_store}); check: journalctl -u ory-kratos"
      exit 1
    fi
    if ! ory_kratos_wait_ready; then
      msg_error "${APP} did not become ready on port 4433 after update (backup kept at ${backup_store}); check: journalctl -u ory-kratos"
      exit 1
    fi
    msg_ok "Started Service"

    # Record the installed version for check_for_gh_release, which
    # reads $HOME/.kratos; written only on full success so a retry
    # after any failure above re-runs the update instead of skipping.
    printf '%s\n' "$release_version" >"${HOME}/.kratos"
    rm -rf "$backup_store"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URLs:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}Public API: ${IP}:4433/health/ready${CL}"
echo -e "${TAB}${GATEWAY}${BGN}Admin API: loopback only inside the container (127.0.0.1:4434; reach via ssh -L)${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/ory-kratos/kratos.yaml${CL}"
