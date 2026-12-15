#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://greenbone.github.io/docs/latest/22.4/kali/index.html

APP="OpenVAS"
var_tags="${var_tags:-security;scanner;vulnerability;gvm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-kali}"
var_version="${var_version:-current}"
# Privileged by default: the OpenVAS scanner uses raw sockets and
# promiscuous-mode packet capture (e.g. alive detection), which an
# unprivileged LXC cannot provide reliably.
var_unprivileged="${var_unprivileged:-0}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
	header_info
	check_container_storage
	check_container_resources

	if ! dpkg -s gvm >/dev/null 2>&1 && ! command -v gvm-setup >/dev/null 2>&1; then
		msg_error "No ${APP} Installation Found!"
		exit
	fi

	msg_info "Updating ${APP} Packages"
	$STD apt-get update
	$STD apt-get upgrade -y
	msg_ok "Updated ${APP} Packages"

	msg_info "Synchronizing Vulnerability Feeds"
	if command -v greenbone-feed-sync >/dev/null 2>&1; then
		$STD greenbone-feed-sync
		msg_ok "Synchronized Vulnerability Feeds"
	else
		msg_warn "greenbone-feed-sync not found; skipping feed synchronization"
	fi

	msg_info "Restarting ${APP} Services"
	systemctl restart gvmd gsad ospd-openvas 2>/dev/null || true
	msg_ok "Restarted ${APP} Services"
	msg_ok "Updated successfully!"
	exit
}

# Download Kali template from images.linuxcontainers.org
# This runs BEFORE build_container to ensure template is available.
# community-scripts/core has no Kali template support, so this follows the
# same approach as ct/kali.sh.
function fetch_kali_template() {
	local STORAGE="${var_template_storage:-local}"
	local TEMPLATE_DIR

	if [[ "$STORAGE" == "local" ]]; then
		TEMPLATE_DIR="/var/lib/vz/template/cache"
	else
		TEMPLATE_DIR=$(grep -E "^[^:]+: ${STORAGE}$" /etc/pve/storage.cfg -A10 2>/dev/null | grep "path" | awk '{print $2}')
		[[ -z "$TEMPLATE_DIR" ]] && TEMPLATE_DIR="/var/lib/vz"
		TEMPLATE_DIR="${TEMPLATE_DIR}/template/cache"
	fi

	mkdir -p "${TEMPLATE_DIR}"

	local KALI_BASE_URL="https://images.linuxcontainers.org/images/kali/current/amd64/default/"

	msg_info "Fetching latest Kali template from images.linuxcontainers.org"

	local PAGE_CONTENT
	PAGE_CONTENT=$(curl -fsSL "${KALI_BASE_URL}" 2>/dev/null)

	if [[ -z "$PAGE_CONTENT" ]]; then
		msg_error "Failed to fetch Kali template listing from ${KALI_BASE_URL}"
		msg_error "Please check your network connection and try again"
		exit 225
	fi

	local LATEST_DIR
	LATEST_DIR=$(echo "$PAGE_CONTENT" | grep -o '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9]:[0-9][0-9]' | sort -r | head -n 1)

	if [[ -z "$LATEST_DIR" ]]; then
		msg_error "Could not find Kali template directory in the listing"
		msg_error "Please visit ${KALI_BASE_URL} manually"
		exit 225
	fi

	LATEST_DIR="${LATEST_DIR%/}"

	msg_info "Found latest Kali template directory: ${LATEST_DIR}"

	local TEMPLATE_URL="${KALI_BASE_URL}${LATEST_DIR}/rootfs.tar.xz"
	local DATE_PART="${LATEST_DIR//:/-}"
	local TEMPLATE_NAME="kali-current-amd64-default-${DATE_PART}.tar.xz"
	local TEMPLATE_PATH="${TEMPLATE_DIR}/${TEMPLATE_NAME}"

	if [[ -f "$TEMPLATE_PATH" ]]; then
		local FILE_SIZE
		FILE_SIZE=$(stat -c%s "$TEMPLATE_PATH" 2>/dev/null || echo 0)
		if [[ $FILE_SIZE -gt 50000000 ]]; then
			msg_ok "Kali template already downloaded: ${TEMPLATE_NAME}"
			echo "${TEMPLATE_NAME}"
			return 0
		else
			msg_warn "Existing template file too small (${FILE_SIZE} bytes), re-downloading"
			rm -f "$TEMPLATE_PATH"
		fi
	fi

	msg_info "Downloading Kali template: ${TEMPLATE_NAME}"
	msg_info "URL: ${TEMPLATE_URL}"
	msg_info "Target: ${TEMPLATE_PATH}"

	local DOWNLOAD_STATUS=0
	if command -v wget &>/dev/null; then
		if wget --progress=bar:force -O "${TEMPLATE_PATH}" "${TEMPLATE_URL}" 2>&1; then
			DOWNLOAD_STATUS=1
		fi
	elif command -v curl &>/dev/null; then
		if curl -L --progress-bar -o "${TEMPLATE_PATH}" "${TEMPLATE_URL}" 2>&1; then
			DOWNLOAD_STATUS=1
		fi
	else
		msg_error "Neither wget nor curl available for download"
		exit 222
	fi

	if [[ $DOWNLOAD_STATUS -eq 0 ]]; then
		msg_error "Failed to download Kali template"
		rm -f "${TEMPLATE_PATH}"
		exit 222
	fi

	local DOWNLOADED_SIZE
	DOWNLOADED_SIZE=$(stat -c%s "${TEMPLATE_PATH}" 2>/dev/null || echo 0)
	if [[ $DOWNLOADED_SIZE -lt 50000000 ]]; then
		msg_error "Downloaded template is too small (${DOWNLOADED_SIZE} bytes)"
		msg_error "Expected at least 50MB for a valid Kali template"
		rm -f "${TEMPLATE_PATH}"
		exit 222
	fi

	msg_ok "Successfully downloaded Kali template: ${TEMPLATE_NAME} ($(numfmt --to=iec --from-unit=1024 --format %.1f "${DOWNLOADED_SIZE}" 2>/dev/null || echo "${DOWNLOADED_SIZE}")B)"

	echo "${TEMPLATE_NAME}"
}

function build_openvas_container() {
	local KALI_TEMPLATE
	KALI_TEMPLATE=$(fetch_kali_template)

	export TEMPLATE="${KALI_TEMPLATE}"
	export TEMPLATE_SOURCE="local"

	build_container
}

start
build_openvas_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:9392${CL}"
echo -e "${INFO}${YW} The generated admin password is in /opt/openvas/credentials.txt inside the container.${CL}"
