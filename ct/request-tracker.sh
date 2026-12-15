#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://requesttracker.com/

APP="Request Tracker"
var_tags="${var_tags:-ticketing;helpdesk;perl}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/rt6/sbin/rt-server.fcgi ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  RT_VERSION="6.0.4"
  RT_SHA256="0db34899b0462e63c15d0cb23308deac1fe0b84104c65c1e528fedeb52fc33e3"
  RT_TARBALL="rt-${RT_VERSION}.tar.gz"
  RT_URL="https://download.bestpractical.com/pub/rt/release/${RT_TARBALL}"
  RT_SRC_DIR="/usr/local/src/${RT_TARBALL%.tar.gz}"
  BUILD_DIR="/tmp/rt-build-$$"

  msg_info "Downloading ${APP} ${RT_VERSION}"
  curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --remove-on-error -o "/tmp/${RT_TARBALL}" "${RT_URL}"
  echo "${RT_SHA256}  /tmp/${RT_TARBALL}" | sha256sum -c - >/dev/null ||
    {
      msg_error "SHA-256 verification failed for downloaded ${APP} tarball; refusing to proceed."
      rm -f "/tmp/${RT_TARBALL}"
      exit 1
    }
  msg_ok "Downloaded ${APP} ${RT_VERSION}"

  msg_info "Extracting ${APP}"
  extract_cleanup() { rm -rf "${BUILD_DIR}" "/tmp/${RT_TARBALL}" 2>/dev/null || true; }
  if ! tar -xzf "/tmp/${RT_TARBALL}" -C /tmp || [[ ! -d /tmp/${RT_TARBALL%.tar.gz} ]]; then
    msg_error "Failed to extract ${APP} tarball."
    extract_cleanup
    exit 1
  fi
  mv "/tmp/${RT_TARBALL%.tar.gz}" "${BUILD_DIR}"
  msg_ok "Extracted ${APP}"

  pushd "${BUILD_DIR}" >/dev/null || exit 1
  trap 'popd >/dev/null 2>&1 || true; extract_cleanup' EXIT

  msg_info "Configuring ${APP}"
  if [[ ! -x ./configure ]]; then
    msg_error "Missing configure script in extracted ${APP} sources."
    exit 1
  fi
  if ! ./configure \
    --prefix=/opt/rt6 \
    --with-db-type=MariaDB \
    --with-web-handler=fastcgi \
    --with-web-user=www-data \
    --with-web-group=www-data \
    --with-rt-group=www-data \
    --with-db-database=rt6 \
    --with-db-rt-user=rt_user >/dev/null; then
    msg_error "Configuring ${APP} failed."
    exit 1
  fi
  msg_ok "Configured ${APP}"

  msg_info "Installing Perl Dependencies"
  if ! make fixdeps >/dev/null 2>&1; then
    msg_error "Installing Perl dependencies for ${APP} failed."
    exit 1
  fi
  make testdeps >/dev/null || {
    msg_error "Perl dependency check for ${APP} still failing after fixdeps."
    exit 1
  }
  msg_ok "Installed Perl Dependencies"

  msg_info "Updating ${APP} ${RT_VERSION}"
  systemctl stop apache2 >/dev/null 2>&1 || true
  if ! make install >/dev/null 2>&1; then
    msg_error "Installing updated ${APP} failed."
    exit 1
  fi
  msg_ok "Updated ${APP} binaries, preserving /opt/rt6/etc/RT_SiteConfig.pm"

  msg_info "Upgrading ${APP} Database"
  if ! /opt/rt6/sbin/rt-setup-database --action upgrade --upgrade-from 6.0.4 --dba-user root </dev/null >/dev/null 2>&1; then
    msg_warn "Database upgrade for ${APP} reported errors; check journalctl and run: /opt/rt6/sbin/rt-setup-database --action upgrade"
  fi
  msg_ok "Upgraded ${APP} Database"

  msg_info "Restarting Apache"
  systemctl restart apache2 || {
    msg_error "Failed to restart apache2 after ${APP} update."
    exit 1
  }
  msg_ok "Restarted Apache"

  popd >/dev/null || true
  trap - EXIT
  extract_cleanup
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}${CL}"
echo -e "${INFO}${YW} The RT superuser is 'root'; its one-time password was printed during installation and stored in /root/.rt-root-password.${CL}"
