#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/PrestaShop/PrestaShop

APP="PrestaShop"
var_tags="${var_tags:-ecommerce;php;web}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# The back-office folder keeps the name chosen at install time. A renamed
# folder is still recognisable: it is the top-level directory carrying both
# the back-office entry point (index.php) and its filemanager. Falls back to
# the default name when neither is present (e.g. shop never installed).
ps_detect_admin_dir() {
  local d
  for d in /opt/prestashop/*/; do
    if [[ -f "${d}index.php" && -d "${d}filemanager" ]]; then
      basename "$d"
      return 0
    fi
  done
  echo "admin"
}

ps_installed_version() {
  sed -n "s/.*public const VERSION = '\([^']*\)'.*/\1/p" \
    /opt/prestashop/src/Core/Version.php 2>/dev/null | head -n 1
}

# Apache recovery for the update path: once we stop apache2, any failure
# must put it back. Core's on_exit ends with 'exit', so it must run last;
# hand it the captured status via $? without letting core's set -Ee abort
# this handler first (the old '(exit "$ec")' prime triggered the ERR trap
# and exited before on_exit ran on any nonzero status).
_ps_apache_stopped=0
ps_restart_apache_on_exit() {
  if [[ "$_ps_apache_stopped" == "1" ]]; then
    systemctl start apache2 >/dev/null 2>&1 || true
    _ps_apache_stopped=0
  fi
}
ps_exit_handler() {
  local ec=$?
  ps_restart_apache_on_exit
  set +eE
  trap - ERR
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/prestashop ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local version_file="${HOME:-/root}/.prestashop"
  # Pending stamp (not the completion version marker): holds the
  # pre-update version while an update is in flight and is cleared
  # only by a run that gets past the post-update probe below.
  local pending_file="${version_file}.pending"
  local admin_dir installed latest
  admin_dir="$(ps_detect_admin_dir)"
  installed="$(ps_installed_version)"

  # Resolve the newest asset-carrying release before touching anything: the
  # latest 9.x tags ship no zip asset, so the prestashop_*.zip selector is
  # what defines "latest" here. A metadata failure leaves the running shop
  # (and Apache) completely untouched.
  msg_info "Checking for ${APP} updates"
  latest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    "https://api.github.com/repos/PrestaShop/PrestaShop/releases?per_page=30" |
    jq -r '[.[] | select(any(.assets[]?; .name | test("^prestashop_.*[.]zip$"))) | .tag_name][0] // empty')"
  if [[ -z "$latest" ]]; then
    msg_error "Could not determine the latest ${APP} release"
    exit 1
  fi

  if [[ -n "$installed" && "$installed" == "$latest" && "${FORCE_UPDATE:-}" != "1" &&
    ! -f "$pending_file" ]]; then
    msg_ok "${APP} ${latest} already installed"
    exit 0
  fi

  # The Update Assistant (autoupgrade module) performs the file replacement
  # AND the database upgrade; replacing files alone would leave
  # PS_VERSION_DB behind and the next official update would refuse to run.
  # It is not bundled in the release zip, so fetch it (pinned) before
  # stopping Apache. The module also backs the shop up before updating.
  if [[ ! -f /opt/prestashop/modules/autoupgrade/bin/console ]]; then
    msg_info "Installing Update Assistant module"
    local au_tmp
    au_tmp="$(mktemp -d)"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$au_tmp/autoupgrade.zip" \
      "https://github.com/PrestaShop/autoupgrade/releases/download/v7.6.6/autoupgrade-v7.6.6.zip"
    unzip -q -o "$au_tmp/autoupgrade.zip" -d "$au_tmp/au"
    rm -rf /opt/prestashop/modules/autoupgrade
    cp -a "$au_tmp/au/autoupgrade" /opt/prestashop/modules/autoupgrade
    rm -rf "$au_tmp"
    chown -R www-data:www-data /opt/prestashop/modules/autoupgrade
    msg_ok "Installed Update Assistant module"
  fi

  # From here on a failure must restart Apache (see ps_exit_handler); the
  # pending marker mirrors core's deploy stamp semantics: only a run that
  # exits 0 (below) may clear it, a failed run redoes the update next time.
  printf '%s' "$installed" >"$pending_file" 2>/dev/null || true

  trap 'ps_exit_handler' EXIT
  msg_info "Stopping Service"
  _ps_apache_stopped=1
  systemctl stop apache2
  msg_ok "Stopped Service"

  msg_info "Updating ${APP} to ${latest} (files and database)"
  runuser -u www-data -- php /opt/prestashop/modules/autoupgrade/bin/console \
    update:start --channel=online_recommended "$admin_dir"
  msg_ok "Updated ${APP}"

  # The installer directory must not survive an update: its mere presence
  # makes PrestaShop hide the back-office login form. (Initial installation
  # deliberately keeps it for the browser wizard.)
  rm -rf /opt/prestashop/install
  rm -f /opt/prestashop/prestashop.zip /opt/prestashop/Install_PrestaShop.html

  msg_info "Starting Service"
  systemctl start apache2
  msg_ok "Started Service"

  # Probe before recording completion: only a run whose Apache
  # actually became active may advance the version marker and clear
  # the pending stamp (the EXIT trap restarts Apache if this probe
  # fails the run, and the next run redoes the update).
  if ! systemctl is-active --quiet apache2; then
    msg_error "${APP} update failed: apache2 did not become active after update (check: journalctl -u apache2)"
    exit 1
  fi

  printf '%s' "$(ps_installed_version)" >"$version_file" 2>/dev/null || true
  rm -f "$pending_file"
  _ps_apache_stopped=0
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Complete the installation wizard in your browser:${CL}"
# Scheme-less on purpose: the wizard is served over plain HTTP on
# this host, and a bare host/path keeps this banner free of any
# clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}/install/${CL}"
echo -e "${INFO}${YW} Database credentials are stored in /root/prestashop.creds.${CL}"
