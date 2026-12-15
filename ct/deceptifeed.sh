#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/r-smith/deceptifeed

APP="Deceptifeed"
var_tags="${var_tags:-security;honeypot;threat-feed}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Pinned upstream release (MIT). SHA-256 values match the digests GitHub
# publishes for the release assets (r-smith/deceptifeed v0.69.0). Keep the
# version and hashes in sync with install/deceptifeed-install.sh.
DF_VERSION="0.69.0"
DF_INSPATH="/opt/deceptifeed"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "${DF_INSPATH}/bin/deceptifeed" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  case "$(uname -m)" in
  x86_64 | amd64)
    df_asset="deceptifeed_${DF_VERSION}_linux_x64.tar.gz"
    df_sha256="0c0c4be9ca06a238601fad4b0efa77dc4a6c27f84a499fd23b6c6b637c3b3529"
    ;;
  aarch64 | arm64)
    df_asset="deceptifeed_${DF_VERSION}_linux_ARM64.tar.gz"
    df_sha256="f0e506469ace19af18c4c3506236c94672d3daef482d616b31b0b5ac2f7e9db3"
    ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    exit 1
    ;;
  esac
  df_tarball_url="https://github.com/r-smith/deceptifeed/releases/download/v${DF_VERSION}/${df_asset}"

  msg_info "Updating ${APP} to v${DF_VERSION}"
  local workdir tarball
  workdir="$(mktemp -d)"
  tarball="${workdir}/${df_asset}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "${df_tarball_url}" -o "${tarball}"
  echo "${df_sha256}  ${tarball}" | sha256sum -c --quiet - || {
    msg_error "The ${APP} tarball does not match its pinned SHA-256"
    rm -rf "${workdir}"
    exit 1
  }
  tar -xzf "${tarball}" -C "${workdir}"
  rm -f "${tarball}"
  # The upstream installer detects the existing installation and upgrades in
  # place: it stops the service, backs up the old binary, installs the new
  # one, reapplies cap_net_bind_service, and restarts the service. The
  # config (/opt/deceptifeed/etc/config.xml), certs and logs are preserved.
  (cd "${workdir}/deceptifeed" && ./install.sh --yes)
  rm -rf "${workdir}"
  # The upstream upgrade exits 0 after systemctl start even when the
  # restarted application stops at once (e.g. a malformed config.xml makes
  # the new binary log a config error and return from main), so verify the
  # installed unit (deceptifeed.service, per the upstream installer's
  # systemd_unit) is actually active before claiming success. A single
  # sample can pass moments before a retained bad configuration stops the
  # unit, so require it to stay active through a bounded startup period
  # (10 checks, 1s apart); leaving the active state at any point fails.
  for _ in $(seq 1 10); do
    if ! systemctl is-active --quiet deceptifeed; then
      msg_error "${APP} service is not active after the update; check: journalctl -u deceptifeed"
      exit 1
    fi
    sleep 1
  done
  msg_ok "Updated ${APP} to v${DF_VERSION}"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line. The feed serves plain text on 9000, so the address
# is printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_feed '%s%s Threat feed web interface:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_feed}"
printf -v _cs_link '%s%s%s%s:9000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_config_label '%s%s Config file:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_config_label}"
printf -v _cs_config '%s%s%s/etc/config.xml%s' "${TAB}" "${BGN}" "${DF_INSPATH}" "${CL_RESET}"
echo -e "${_cs_config}"
