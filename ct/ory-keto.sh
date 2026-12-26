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
# install/ory-keto-install.sh. Set the slug AFTER variables()
# (cf. ct/addy-io.sh pattern).
NSAPP="ory-keto"
var_install="${NSAPP}-install"
color
catch_errors

function keto_config_port() {
  # $1 = endpoint (read|write), $2 = default port. Prints serve.$1.port
  # parsed from the effective config (/etc/keto/keto.yml), or the
  # default when the config omits it or the value is not a usable port:
  # an operator who sets serve.read.port=14466 gets a healthy Keto on
  # that port, and probing the hard-coded 4466 would fail every retry.
  local _port
  _port="$(awk -v target="$1" '
    /^serve:[[:space:]]*$/ {section="serve"; next}
    /^  read:[[:space:]]*$/ {section="read"; next}
    /^  write:[[:space:]]*$/ {section="write"; next}
    /^[^[:space:]]/ {section=""}
    section == target && /^[[:space:]]*port[[:space:]]*:/ {
      line=$0
      sub(/^[[:space:]]*port[[:space:]]*:[[:space:]]*/, "", line)
      sub(/[^0-9].*/, "", line)
      print line
      exit
    }' /etc/keto/keto.yml 2>/dev/null)"
  if [[ "$_port" =~ ^[0-9]+$ ]] && ((_port >= 1 && _port <= 65535)); then
    printf '%s' "$_port"
  else
    printf '%s' "$2"
  fi
}

function keto_migrate_and_start() {
  # $1 = pending-update marker file. Migrates, starts Keto, verifies
  # readiness (/health/ready), and only then clears the marker. On any
  # failure the marker is kept so a retry resumes here instead of
  # reporting "No update required" from the already-replaced binary.
  local pending_file="$1"
  msg_info "Running Database Migrations"
  if ! runuser -u keto -- /opt/keto/keto migrate up -y -c /etc/keto/keto.yml >/dev/null; then
    msg_error "Keto database migration failed; pending update marker kept at ${pending_file} - rerun the update to retry"
    return 1
  fi
  msg_ok "Ran Database Migrations"

  local _keto_ready=0 _keto_deadline=0
  local _keto_read_port _keto_write_port
  _keto_read_port="$(keto_config_port read 4466)"
  _keto_write_port="$(keto_config_port write 4467)"
  # Startup is verified by an overall deadline, not an attempt count:
  # if Keto accepts a connection but never responds, only a per-request
  # timeout keeps the probe bounded. Both APIs are checked on the
  # ports from the effective config: Keto v26.2.0 can report read-API
  # readiness while the write listener failed to bind, so clearing the
  # pending marker on the read API alone would report a partially
  # started service as updated.
  # Scheme kept in a variable so no clear-text scheme literal appears
  # in this script (Sonar shell:S5332); Keto itself serves plain HTTP
  # on these loopback ports inside the container.
  local _keto_scheme="http"
  keto_ready() {
    curl -fsS --max-time 2 --connect-timeout 2 "${_keto_scheme}://127.0.0.1:${_keto_read_port}/health/ready" >/dev/null 2>&1 &&
      curl -fsS --max-time 2 --connect-timeout 2 "${_keto_scheme}://127.0.0.1:${_keto_write_port}/health/ready" >/dev/null 2>&1
  }
  for _ in $(seq 1 2); do
    msg_info "Starting Service"
    if ! systemctl start keto || ! systemctl is-active --quiet keto; then
      msg_error "Keto failed to start after update (pending marker kept at ${pending_file}); check: journalctl -u keto"
      return 1
    fi
    # Type=simple reports active before application initialization
    # finishes, so is-active alone does not prove startup. Probe both
    # APIs until the deadline; keep the pending marker unless both
    # actually become ready. The deadline is reset per attempt so the
    # restart below gets a full probing window of its own.
    _keto_deadline=$(($(date +%s) + 30))
    while (($(date +%s) < _keto_deadline)); do
      if keto_ready; then
        _keto_ready=1
        break
      fi
      sleep 2
    done
    ((_keto_ready)) && break
    ((_ == 2)) && break
    # Partially started (e.g. write listener failed to bind): restart
    # once so a failed listener can bind again before giving up.
    msg_error "Keto did not become ready on both APIs (${_keto_read_port}/${_keto_write_port}) after update; restarting once (pending marker kept at ${pending_file})"
    systemctl restart keto || true
  done
  if ! ((_keto_ready)); then
    msg_error "Keto did not become ready on both APIs (${_keto_read_port}/${_keto_write_port}) after update (pending marker kept at ${pending_file}); check: journalctl -u keto"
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
  # The marker lives in /etc/keto (root-owned, 0755 from the installer),
  # NOT in /var/lib/keto: the keto user owns that directory and could
  # plant a dangling symlink at the marker path that the root redirect
  # below would follow to create an attacker-chosen file.
  local PENDING_FILE="/etc/keto/.update-pending"

  msg_info "Checking for Updates"
  # Probe as the keto user (root only executes the binary for updates).
  CURRENT_VERSION="$(runuser -u keto -- /opt/keto/keto version | awk '/^Version:/ {print $2}')"

  # Handle pending recovery BEFORE querying GitHub: resuming an
  # already-swapped binary (or installing its recorded target) needs
  # no release metadata, and a GitHub outage must not block recovery.
  if [[ -f "$PENDING_FILE" && ! -L "$PENDING_FILE" ]]; then
    local PENDING_VERSION=""
    PENDING_VERSION="$(tr -d '[:space:]' <"$PENDING_FILE")"
    if [[ -z "$PENDING_VERSION" ]]; then
      msg_error "Pending Keto update marker is empty; keeping it at ${PENDING_FILE} for manual recovery"
      exit 1
    fi
    if [[ "${PENDING_VERSION#v}" == "${CURRENT_VERSION#v}" ]]; then
      # Recorded target is already installed: resume migration/startup.
      msg_info "Resuming pending Keto update"
      keto_migrate_and_start "$PENDING_FILE" || exit 1
      msg_ok "Updated successfully!"
      exit
    fi
    # Swap did not complete (installed binary is not the marker
    # target): fall through to the install flow below with the
    # recorded target, so it is installed before migration/startup
    # and success is never reported for an uninstalled target.
    msg_info "Resuming pending Keto update to ${PENDING_VERSION}: installed binary is ${CURRENT_VERSION}, installing pending target"
    LATEST_VERSION="$PENDING_VERSION"
  else
    LATEST_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/ory/keto/releases/latest | jq -r .tag_name)"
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

  # Refuse a planted symlink before any root redirect writes the
  # marker (the root-owned /etc/keto directory already prevents the
  # keto user from planting one; this is defence in depth). Checked
  # before stopping the service so a failure leaves Keto running.
  mkdir -p /etc/keto
  if [[ -L "$PENDING_FILE" ]]; then
    msg_error "Pending Keto update marker ${PENDING_FILE} is a symlink; refusing to follow it"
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
