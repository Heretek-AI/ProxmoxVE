#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.nomadproject.io/ | Github: https://github.com/hashicorp/nomad

APP="Nomad"
var_tags="${var_tags:-hashicorp;scheduler;orchestrator}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/nomad ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Nomad publishes its release zips only on releases.hashicorp.com (the
  # GitHub release has no assets), so the latest version is read from the
  # GitHub tag and the zip is verified against that release's SHA256SUMS.
  RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/hashicorp/nomad/releases/latest | jq -r .tag_name)"
  if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
    msg_error "Could not determine the latest ${APP} release"
    exit 1
  fi
  CURRENT="$(/usr/local/bin/nomad version 2>/dev/null | head -n 1 | awk '{print $2}')"
  if [[ "${CURRENT}" == "${RELEASE}" ]]; then
    msg_ok "No update required. ${APP} is already at ${CURRENT}"
    exit
  fi

  ARCH="$(arch_resolve)"
  VERSION="${RELEASE#v}"
  ZIP_NAME="nomad_${VERSION}_linux_${ARCH}.zip"
  DOWNLOAD_DIR="$(mktemp -d)" || {
    msg_error "Could not create a temporary directory; update aborted, service left running"
    exit 1
  }
  # Single exit path for every pre-stop failure below: message, cleanup,
  # exit. The service keeps running throughout preparation, so aborting
  # here never needs a rollback.
  abort_update() {
    msg_error "$1; update aborted, service left running"
    rm -rf "$DOWNLOAD_DIR"
    exit 1
  }

  # Everything that can fail before the service stops runs first: a
  # download or checksum failure leaves the running service untouched.
  # Config (/etc/nomad.d) and data (/var/lib/nomad) are never touched by
  # an update — only the binary and the systemd unit are replaced
  # (the unit is rewritten to Type=notify below), with the old binary
  # kept in DOWNLOAD_DIR so a failed start can be rolled back.
  # Readiness is proven over HTTP, not by is-active alone: with
  # Type=notify is-active already waits for READY=1, but containers
  # updated from an older Type=simple unit would report active at
  # fork, before initialization — a leader answering
  # /v1/status/leader is the ground truth either way.
  # Probe settings come from the operator's preserved config
  # (/etc/nomad.d/nomad.hcl) and are validated BEFORE the service is
  # stopped, so an incompatible probe (TLS listener probed over plain
  # HTTP, missing/unpaired client credentials) aborts while the running
  # service is untouched instead of rolling back a healthy replacement.
  # NOMAD_ADDR overrides the endpoint (use a name covered by the server
  # certificate's SANs when probing over TLS); NOMAD_CACERT /
  # NOMAD_CLIENT_CERT / NOMAD_CLIENT_KEY / NOMAD_TOKEN mirror the CLI
  # environment Nomad itself honours.
  NOMAD_PROBE_URL="http://127.0.0.1:4646"
  NOMAD_PROBE_CURL_ARGS=()
  nomad_hcl_value() {
    local file="$1" key="$2" line=""
    [[ -f "${file}" ]] || return 0
    line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "${file}" | tail -n 1 || true)"
    [[ -n "${line}" ]] || return 0
    printf '%s' "${line}" | sed -E 's/^[^=]*=[[:space:]]*"([^"]*)".*/\1/'
  }
  nomad_hcl_bool_true() {
    local file="$1" key="$2"
    [[ -f "${file}" ]] && grep -Eq "^[[:space:]]*${key}[[:space:]]*=[[:space:]]*true([[:space:]]|#|$)" "${file}"
  }
  nomad_probe_setup() {
    local config="${NOMAD_CONFIG_FILE:-/etc/nomad.d/nomad.hcl}"
    local scheme="http" authority="127.0.0.1:4646" bind_addr=""
    local ca_file="" cert_file="" key_file="" tls_file=""
    bind_addr="$(nomad_hcl_value "${config}" bind_addr)"
    case "${bind_addr}" in
    "" | "0.0.0.0" | "::" | "*") ;;
    \[*\]) authority="${bind_addr}:4646" ;;
    *:*) authority="[${bind_addr}]:4646" ;;
    *) authority="${bind_addr}:4646" ;;
    esac
    if nomad_hcl_bool_true "${config}" http; then
      scheme="https"
    fi
    if [[ -n "${NOMAD_ADDR:-}" ]]; then
      case "${NOMAD_ADDR}" in
      http://* | https://*)
        scheme="${NOMAD_ADDR%%://*}"
        authority="${NOMAD_ADDR#*://}"
        authority="${authority%%/*}"
        authority="${authority##*@}"
        ;;
      *)
        msg_error "NOMAD_ADDR must be an http:// or https:// URL: ${NOMAD_ADDR}"
        return 1
        ;;
      esac
    fi
    ca_file="${NOMAD_CACERT:-$(nomad_hcl_value "${config}" ca_file)}"
    cert_file="${NOMAD_CLIENT_CERT:-$(nomad_hcl_value "${config}" cert_file)}"
    key_file="${NOMAD_CLIENT_KEY:-$(nomad_hcl_value "${config}" key_file)}"
    if [[ -n "${cert_file}" && -z "${key_file}" ]] || [[ -z "${cert_file}" && -n "${key_file}" ]]; then
      msg_error "Nomad TLS client credentials are unpaired: cert_file/NOMAD_CLIENT_CERT and key_file/NOMAD_CLIENT_KEY must both be set"
      return 1
    fi
    for tls_file in "${ca_file}" "${cert_file}" "${key_file}"; do
      if [[ -n "${tls_file}" && ! -f "${tls_file}" ]]; then
        msg_error "Nomad TLS file not found: ${tls_file}"
        return 1
      fi
    done
    NOMAD_PROBE_CURL_ARGS=()
    if [[ -n "${ca_file}" ]]; then
      NOMAD_PROBE_CURL_ARGS+=(--cacert "${ca_file}")
    fi
    if [[ -n "${cert_file}" ]]; then
      NOMAD_PROBE_CURL_ARGS+=(--cert "${cert_file}" --key "${key_file}")
    fi
    if [[ -n "${NOMAD_TOKEN:-}" ]]; then
      NOMAD_PROBE_CURL_ARGS+=(-H "X-Nomad-Token: ${NOMAD_TOKEN}")
    fi
    NOMAD_PROBE_URL="${scheme}://${authority}"
  }
  if ! nomad_probe_setup; then
    abort_update "Nomad readiness probe settings are incompatible; fix the TLS settings in /etc/nomad.d/nomad.hcl (or set NOMAD_ADDR/NOMAD_CACERT/NOMAD_CLIENT_CERT/NOMAD_CLIENT_KEY) and retry"
  fi
  nomad_ready() {
    systemctl is-active --quiet nomad && curl -fsS --max-time 2 "${NOMAD_PROBE_CURL_ARGS[@]}" "${NOMAD_PROBE_URL}/v1/status/leader" >/dev/null 2>&1
  }
  restore_previous() {
    msg_info "Restoring previous ${APP} binary"
    if ! install -m 0755 "${DOWNLOAD_DIR}/nomad.bak" /usr/local/bin/nomad; then
      # Keep the snapshot: it may be the only copy of the previous
      # binary left for manual recovery (e.g. target fs full).
      msg_error "Failed to restore the previous ${APP} binary; service not restarted. Previous binary preserved at ${DOWNLOAD_DIR}/nomad.bak"
      exit 1
    fi
    if ! systemctl restart nomad; then
      msg_error "Restored ${APP} binary failed to restart; previous binary preserved at ${DOWNLOAD_DIR}/nomad.bak. Check: journalctl -u nomad"
      exit 1
    fi
    local j
    for j in $(seq 1 30); do
      nomad_ready && break
      sleep 1
    done
    if ! nomad_ready; then
      msg_error "Restored ${APP} did not become ready; previous binary preserved at ${DOWNLOAD_DIR}/nomad.bak. Check: journalctl -u nomad"
      exit 1
    fi
    msg_error "Previous ${APP} installation restored and ready; update rolled back."
    rm -rf "$DOWNLOAD_DIR"
    exit 1
  }

  msg_info "Downloading ${APP} ${RELEASE}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${DOWNLOAD_DIR}/${ZIP_NAME}" "https://releases.hashicorp.com/nomad/${VERSION}/${ZIP_NAME}" ||
    ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${DOWNLOAD_DIR}/nomad_SHA256SUMS" "https://releases.hashicorp.com/nomad/${VERSION}/nomad_${VERSION}_SHA256SUMS"; then
    abort_update "Failed to download ${APP} ${RELEASE}"
  fi
  EXPECTED_SHA="$(grep " ${ZIP_NAME}\$" "${DOWNLOAD_DIR}/nomad_SHA256SUMS" | awk '{print $1}')"
  ACTUAL_SHA="$(sha256sum "${DOWNLOAD_DIR}/${ZIP_NAME}" | awk '{print $1}')"
  if [[ -z "${EXPECTED_SHA}" || "${EXPECTED_SHA}" != "${ACTUAL_SHA}" ]]; then
    abort_update "Checksum mismatch for ${APP} package"
  fi
  if ! unzip -o -q "${DOWNLOAD_DIR}/${ZIP_NAME}" nomad -d "${DOWNLOAD_DIR}"; then
    abort_update "Failed to extract ${APP} package"
  fi
  if [[ ! -x "${DOWNLOAD_DIR}/nomad" ]]; then
    abort_update "Extracted ${APP} package contains no nomad binary"
  fi
  msg_ok "Downloaded ${APP} ${RELEASE}"

  if ! cp -a /usr/local/bin/nomad "${DOWNLOAD_DIR}/nomad.bak"; then
    abort_update "Failed to preserve the previous ${APP} binary"
  fi

  # Rewrite the systemd unit to Type=notify (as the installer writes
  # it) before stopping: an existing install may still carry a
  # Type=simple unit, under which `systemctl start` returns at fork
  # and a binary that fails during initialization would be reported
  # as a successful update. Nomad sends READY=1 once its agent and
  # HTTP servers are up, so a failed start now reaches the rollback
  # below; the /v1/status/leader probe remains the second check.
  # Only the unit is rewritten — config and data are untouched, and
  # a failure here aborts while the service is still running.
  msg_info "Updating ${APP} Service Unit"
  cat <<'EOF' >"/etc/systemd/system/.nomad.service.new.$$"
[Unit]
Description=HashiCorp Nomad
Documentation=https://developer.hashicorp.com/nomad/docs
Wants=network-online.target
After=network-online.target

[Service]
User=nomad
Group=nomad
Type=notify
NoNewPrivileges=true
PrivateTmp=true
ExecStart=/usr/local/bin/nomad agent -config=/etc/nomad.d/nomad.hcl
ExecReload=/bin/kill -HUP $MAINPID
ExecStop=/bin/kill $MAINPID
KillMode=process
KillSignal=SIGINT
LimitNOFILE=65536
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
  if ! mv "/etc/systemd/system/.nomad.service.new.$$" /etc/systemd/system/nomad.service ||
    ! systemctl daemon-reload; then
    rm -f "/etc/systemd/system/.nomad.service.new.$$"
    abort_update "Failed to update the ${APP} systemd unit"
  fi
  msg_ok "Updated ${APP} Service Unit"

  msg_info "Stopping Service"
  systemctl stop nomad
  msg_ok "Stopped Service"

  # Stage beside the target and rename into place so /usr/local/bin/nomad
  # is never a partially written binary.
  if ! install -m 0755 "${DOWNLOAD_DIR}/nomad" "/usr/local/bin/nomad.new.$$" ||
    ! mv "/usr/local/bin/nomad.new.$$" /usr/local/bin/nomad; then
    rm -f "/usr/local/bin/nomad.new.$$"
    restore_previous
  fi

  msg_info "Starting Service"
  # Guarded: under errexit a bare `systemctl start` failure would exit
  # before the readiness/version check below could roll back.
  if ! systemctl start nomad; then
    msg_error "Updated ${APP} failed to start; rolling back."
    restore_previous
  fi
  local i
  for i in $(seq 1 30); do
    nomad_ready && break
    sleep 1
  done
  # Guarded the same way: an empty/unknown version must reach the
  # rollback branch, not abort the script via errexit.
  NEW_VERSION="$(/usr/local/bin/nomad version 2>/dev/null | head -n 1 | awk '{print $2}' || true)"
  if ! nomad_ready || [[ "${NEW_VERSION}" != "${RELEASE}" ]]; then
    msg_error "Updated ${APP} did not come up as ${RELEASE} (binary reports: ${NEW_VERSION:-unknown}); rolling back."
    restore_previous
  fi
  rm -rf "$DOWNLOAD_DIR"
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4646/ui/${CL}"
