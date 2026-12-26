#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/daniela-hase/onvif-server

APP="Onvif Server"
var_tags="${var_tags:-nvr;cameras;onvif}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("onvifserver"); set the slug explicitly AFTER variables()
# so core always resolves install/onvif-server-install.sh (cf. ct/bind9.sh).
NSAPP="onvif-server"
var_install="${NSAPP}-install"
color
catch_errors

# Upstream publishes no releases or tags (source only, plus a GHCR
# image last built 2024-10-16), so install/update are pinned to an
# exact commit tarball verified by sha256. Keep these constants in
# sync with install/onvif-server-install.sh; bump both together after
# reading upstream's commits (there is no upstream release process).
ONVIF_SERVER_COMMIT="7aa2c541b67b1a2760887a1706d7a5e45e5ae1a4"
ONVIF_SERVER_TARBALL_URL="https://codeload.github.com/daniela-hase/onvif-server/tar.gz/${ONVIF_SERVER_COMMIT}"
ONVIF_SERVER_TARBALL_SHA256="bdf6c8d85024be5d394c08a106e4479e78db684e5cb02c488ac77ab5a9ba2fd4"
ONVIF_SERVER_DIR="/opt/onvif-server"
ONVIF_SERVER_CONFIG="/etc/onvif-server/config.yaml"
ONVIF_SERVER_SERVICE="onvif-server"

# Bounded readiness probe: the virtual ONVIF server binds its SOAP/HTTP
# endpoint to the container IPv4 (resolved upstream from the interface
# MAC in the config), so probe that address, not loopback. The
# unauthenticated GET /snapshot.png answers 200 with upstream's bundled
# placeholder PNG.
function onvif_probe() {
  local probe_ip=""
  local scheme="http"
  probe_ip="$(ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
  if [[ -z "${probe_ip}" ]]; then
    probe_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  if [[ -z "${probe_ip}" ]]; then
    return 1
  fi
  local deadline=$((SECONDS + 30))
  while ((SECONDS < deadline)); do
    if curl -fsS --max-time 3 --connect-timeout 2 -o /dev/null "${scheme}://${probe_ip}:8081/snapshot.png" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${ONVIF_SERVER_DIR}/main.js" || ! -f "${ONVIF_SERVER_CONFIG}" || ! -f "${ONVIF_SERVER_DIR}/.installed-commit" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Record the pre-update state so an intentionally stopped service
  # stays stopped; only a running service is restarted and re-probed.
  local was_active=0
  if systemctl is-active --quiet "${ONVIF_SERVER_SERVICE}"; then
    was_active=1
  fi

  local workdir=""
  workdir="$(mktemp -d)"
  local prev_dir="${workdir}/prev"
  local staged_dir="${workdir}/app"

  # Fetch-before-stop: download, verify and npm-install the pinned
  # code in staging BEFORE touching the running installation, so a
  # network, checksum or build failure leaves code and service
  # completely untouched.
  msg_info "Downloading ${APP} (${ONVIF_SERVER_COMMIT:0:7})"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${workdir}/src.tar.gz" "${ONVIF_SERVER_TARBALL_URL}"; then
    msg_error "Download failed; update aborted, nothing was changed."
    rm -rf "${workdir}"
    exit 1
  fi
  if ! printf '%s  %s\n' "${ONVIF_SERVER_TARBALL_SHA256}" "${workdir}/src.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Tarball checksum mismatch; update aborted, nothing was changed."
    rm -rf "${workdir}"
    exit 1
  fi
  mkdir -p "${staged_dir}"
  if ! tar xzf "${workdir}/src.tar.gz" -C "${staged_dir}" --strip-components=1; then
    msg_error "Tarball extraction failed; update aborted, nothing was changed."
    rm -rf "${workdir}"
    exit 1
  fi
  msg_info "Installing Dependencies for Staged ${APP}"
  if ! (cd "${staged_dir}" && $STD npm install --omit=dev --no-audit --no-fund --ignore-scripts); then
    msg_error "Staged npm install failed; update aborted, nothing was changed."
    rm -rf "${workdir}"
    exit 1
  fi
  msg_ok "Staged ${APP}"

  # Snapshot the current tree for rollback. The operator config lives
  # in /etc/onvif-server and is never touched by an update.
  cp -a "${ONVIF_SERVER_DIR}" "${prev_dir}"

  msg_info "Updating ${APP}"
  if [[ "${was_active}" -eq 1 ]]; then
    $STD systemctl stop "${ONVIF_SERVER_SERVICE}"
  fi
  rm -rf "${ONVIF_SERVER_DIR}"
  cp -a "${staged_dir}" "${ONVIF_SERVER_DIR}"
  chmod -R go+rX "${ONVIF_SERVER_DIR}"
  msg_ok "Updated ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Restarting Service"
    local update_failed=0
    if ! $STD systemctl restart "${ONVIF_SERVER_SERVICE}"; then
      update_failed=1
    elif ! onvif_probe; then
      update_failed=1
    fi
    if [[ "${update_failed}" -eq 1 ]]; then
      msg_error "${APP} did not become healthy after update; rolling back to the previous installation."
      $STD systemctl stop "${ONVIF_SERVER_SERVICE}" || true
      rm -rf "${ONVIF_SERVER_DIR}"
      cp -a "${prev_dir}" "${ONVIF_SERVER_DIR}"
      if ! $STD systemctl start "${ONVIF_SERVER_SERVICE}" || ! onvif_probe; then
        msg_error "Rollback failed too. Check: journalctl -u ${ONVIF_SERVER_SERVICE}"
        rm -rf "${workdir}"
        exit 1
      fi
      msg_error "Update failed; previous version restored and healthy. Check: journalctl -u ${ONVIF_SERVER_SERVICE}"
      rm -rf "${workdir}"
      exit 1
    fi
    msg_ok "Restarted Service"
  fi

  # Completion marker: written only after the pinned code is in place
  # (and, when the service was running, proven healthy above). On
  # rollback the previous tree already carries its own marker.
  printf '%s\n' "${ONVIF_SERVER_COMMIT}" >"${ONVIF_SERVER_DIR}/.installed-commit"
  rm -rf "${workdir}"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET (proven Sonar-clean pattern; cf.
# ct/bind9.sh). This app serves ONVIF SOAP, not a web UI.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _os_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_os_done}"
printf -v _os_ep '%s%s%s:8081%s' "${TAB}" "${GATEWAY}" "${IP}" "${CL_RESET}"
echo -e "${_os_ep}"
printf -v _os_cfg '%s%s%s Edit %s (seeded with an EXAMPLE camera), then restart: systemctl restart %s.%s' "${INFO}" "${YW}" "${CL_RESET}" "${ONVIF_SERVER_CONFIG}" "${ONVIF_SERVER_SERVICE}" "${CL_RESET}"
echo -e "${_os_cfg}"
printf -v _os_ports '%s%s%s One LXC = one virtual camera (this container MAC/IP): ONVIF SOAP 8081, RTSP proxy 8554, snapshot proxy 8580, WS-Discovery UDP 3702.%s' "${INFO}" "${YW}" "${CL_RESET}" "${CL_RESET}"
echo -e "${_os_ports}"
