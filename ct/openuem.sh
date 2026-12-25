#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openuem.eu

APP="OpenUEM"
var_tags="${var_tags:-monitoring;inventory;endpoint;uem}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-12}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
NSAPP="openuem"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/openuem-server/openuem.ini ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Upstream ships the native Debian build as the openuem-server package
  # from its signed apt repository (apt.openuem.eu); the .rpm asset in the
  # GitHub release is the RedHat build and must not be installed on Debian.
  # Check the candidate version in the repository BEFORE touching any
  # service, so a network or repository failure leaves everything running.
  # The GitHub tag check must not decide on its own: the stamp holds the
  # full Debian version (e.g. 0.12.0-1), so while upstream still tags
  # 0.12.0 the check reports "current" (exit 1) even when apt.openuem.eu
  # offers a newer Debian revision of the same upstream version. The apt
  # candidate comparison below is authoritative; exit 1 from the GitHub
  # check therefore falls through to it instead of exiting here.
  local gh_rc=0
  check_for_gh_release "openuem" "open-uem/openuem-console" || gh_rc=$?
  if [[ "$gh_rc" != "0" && "$gh_rc" != "1" ]]; then
    msg_error "Could not check for ${APP} updates (check_for_gh_release exit ${gh_rc}); services left running."
    exit 1
  fi

  if ! $STD apt-get update; then
    msg_error "Failed to refresh package indexes; ${APP} services left running."
    exit 1
  fi

  candidate="$(apt-cache policy openuem-server 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
  installed="$(dpkg-query -W -f='${Version}' openuem-server 2>/dev/null || echo '')"
  if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
    msg_error "OpenUEM apt repository did not offer an openuem-server candidate; services left running."
    exit 1
  fi
  if [[ "$candidate" == "$installed" ]]; then
    printf '%s\n' "${candidate}" >"$HOME/.openuem"
    msg_ok "No update required. ${APP} is already at ${installed}."
    exit
  fi

  # Stop every OpenUEM service before dpkg replaces the binaries and the
  # postinst migrates the schema: the old daemons keep the deleted
  # binaries (and the old schema expectation) stoplisted in memory while
  # the package files change under them.
  local -a openuem_services=(
    openuem-console
    openuem-agent-worker
    openuem-notification-worker
    openuem-cert-manager-worker
    openuem-nats
    openuem-ocsp-responder
    openuem-server-updater
  )
  local svc
  msg_info "Stopping ${APP} Services"
  for svc in "${openuem_services[@]}"; do
    if systemctl list-unit-files --no-legend "${svc}.service" 2>/dev/null | grep -q .; then
      systemctl stop "$svc" || true
    fi
  done
  msg_ok "Stopped ${APP} Services"

  msg_info "Updating ${APP} to ${candidate}"
  # The package postinst only (re)writes /etc/openuem-server/openuem.ini
  # on a fresh install, so an upgrade preserves the existing database
  # credentials, JWT key and certificates. Enable the services the
  # postinst (re)starts explicitly afterwards, since dpkg upgrade hooks
  # for already-enabled units can be skipped when the unit was disabled.
  if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "openuem-server=${candidate}"; then
    msg_error "Failed to install ${APP} ${candidate}; restarting existing services"
    for svc in "${openuem_services[@]}"; do
      if systemctl list-unit-files --no-legend "${svc}.service" 2>/dev/null | grep -q .; then
        systemctl restart "$svc" || true
      fi
    done
    exit 1
  fi
  msg_ok "Updated ${APP}"
  printf '%s\n' "${candidate}" >"$HOME/.openuem"

  msg_info "Starting ${APP} Services"
  local -a start_order=(
    openuem-ocsp-responder
    openuem-nats
    openuem-server-updater
    openuem-cert-manager-worker
    openuem-notification-worker
    openuem-agent-worker
    openuem-console
  )
  local start_failed=0
  for svc in "${start_order[@]}"; do
    if systemctl list-unit-files --no-legend "${svc}.service" 2>/dev/null | grep -q .; then
      systemctl enable "$svc" >/dev/null 2>&1 || true
      if ! systemctl restart "$svc"; then
        msg_error "Failed to start ${svc} after update"
        start_failed=1
      fi
    fi
  done
  if [[ "$start_failed" == "1" ]]; then
    msg_error "${APP} update installed but one or more services failed to start; check: journalctl -u 'openuem-*'."
    exit 1
  fi
  msg_ok "Started ${APP} Services"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

# The certificates are issued for the DNS name the installer preseeded
# into openuem.ini (console-server, falling back to domain) — which may
# be an FQDN expanded via the search domain, not this script's short
# container hostname. Print the name the certificates actually cover.
openuem_name="$(pct exec "$CTID" -- awk -F'=' '/^[[:space:]]*console-server[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); v=$2} END {print v}' /etc/openuem-server/openuem.ini 2>/dev/null || true)"
[[ -n "$openuem_name" ]] || openuem_name="$(pct exec "$CTID" -- awk -F'=' '/^[[:space:]]*domain[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); v=$2} END {print v}' /etc/openuem-server/openuem.ini 2>/dev/null || true)"
openuem_name="${openuem_name:-${HN}}"

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access the web console by hostname (the console certificate is issued for ${openuem_name}, so IP access fails TLS verification):${CL}"
echo -e "${TAB}${GATEWAY}https://${openuem_name}:1323${CL}"
echo -e "${INFO}${YW} The admin client certificate (default password: changeit) is in /etc/openuem-server/certificates/users/admin.pfx — import it into your browser before opening the console. The database password and the generated JWT key are in /root/.openuem-secrets (0600).${CL}"
echo -e "${INFO}${YW} Agents enrol with openuem-agent from the agent certificate in /etc/openuem-server/certificates/agents/ and the NATS endpoint ${openuem_name}:4433. See frontend notes for the full first-steps list.${CL}"
