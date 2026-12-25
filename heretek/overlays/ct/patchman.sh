#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/furlongm/patchman

APP="Patchman"
var_tags="${var_tags:-monitoring;patch-management;security}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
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

	if [[ ! -x /usr/bin/patchman-manage ]]; then
		msg_error "No ${APP} Installation Found!"
		exit
	fi

	# Upstream's native Debian path (INSTALL.md, Debian 13): the signed
	# openbytes apt repo ships python3-patchman. Re-assert the repo + keyring
	# (they survive updates, but a hand-removed source should not strand the
	# updater) and then let apt upgrade the package; the package postinst
	# re-runs its migrations/collectstatic and restarts celery. Only restart
	# the web tier afterwards if Apache is actually active.
	msg_info "Updating ${APP} Repository"
	curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://repo.openbytes.ie/openbytes-1.gpg >/usr/share/keyrings/openbytes.gpg
	cat >/etc/apt/sources.list.d/patchman.list <<EOF
deb [signed-by=/usr/share/keyrings/openbytes.gpg] https://repo.openbytes.ie/patchman/debian trixie main
EOF
	$STD apt-get update
	msg_ok "Updated ${APP} Repository"

	msg_info "Upgrading ${APP}"
	DEBIAN_FRONTEND=noninteractive $STD apt-get install -y --only-upgrade python3-patchman
	msg_ok "Upgraded ${APP}"

	if systemctl is-active --quiet apache2; then
		msg_info "Restarting Apache2"
		systemctl restart apache2
		msg_ok "Restarted Apache2"
	fi
	msg_ok "Updated successfully!"
	exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/patchman/${CL}"
echo -e "${INFO}${YW} Create the admin user, then log in:${CL}"
echo -e "${TAB}${BGN}patchman-manage createsuperuser${CL}"
echo -e "${INFO}${YW} Point clients at this server (on each client host):${CL}"
echo -e "${TAB}${BGN}patchman-client -s http://${IP}/patchman/${CL}"
echo -e "${INFO}${YW} To allow report uploads from your LAN, replace the 127.0.0.0/8${CL}"
echo -e "${TAB}${BGN}rule in /etc/apache2/conf-available/patchman.conf, then:${CL}"
echo -e "${TAB}${BGN}systemctl restart apache2${CL}"
