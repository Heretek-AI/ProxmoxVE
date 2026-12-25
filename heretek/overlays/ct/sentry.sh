#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getsentry/self-hosted

APP="Sentry"
var_tags="${var_tags:-monitoring;errors;docker;devops}"
# Upstream's hard floors (install/_min-requirements.sh, verified against
# getsentry/self-hosted 26.11.0): 4 CPU cores and 14000 MB RAM available to
# Docker (2 CPU / 7000 MB only for the reduced errors-only profile, which
# this installer deliberately does not use — it deploys upstream's full
# feature-complete stack). 16 GB gives the 53-service stack (web, worker,
# postgres+pgbouncer, redis, kafka, clickhouse, snuba consumers, relay,
# symbolicator, taskbroker, vroom, seaweedfs, nginx) headroom above the
# 14 GB hard floor; disk covers the OS, Docker images and the external
# data volumes (clickhouse/kafka/postgres grow with event volume, so
# treat 60 GB as a starting point, not a ceiling).
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-16384}"
var_disk="${var_disk:-60}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl —
# the same requirement every Docker-in-LXC script here has.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_sentry_bind defaults empty on purpose: the install script falls
# back to 9000, and an empty var_sentry_version inside the container
# means "latest" to update_script — a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin.
export var_sentry_bind="${var_sentry_bind:-}"
export var_sentry_version="${var_sentry_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/sentry-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="sentry"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/sentry/docker-compose.yml || ! -x /usr/local/bin/sentry-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # sentry-update resolves the newest self-hosted release (or the pinned
  # var_sentry_version when the operator sets one), downloads and
  # SHA-256-verifies that release's tarball BEFORE stopping anything,
  # swaps only the image-tag/.env pin lines, then runs upstream's own
  # ./install.sh (which performs the database migrations) and brings
  # the stack back up. Data volumes and the generated secrets in
  # /opt/sentry/.env are never rewritten by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/sentry-update "${var_sentry_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u sentry and docker compose -f /opt/sentry/docker-compose.yml logs. Back up /opt/sentry (including .env) before retrying an upgrade that reached the database migration step."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less on purpose: Sentry serves plain HTTP on the SENTRY_BIND
# port in /opt/sentry/.env (default 9000), and a bare host:port keeps
# this banner free of any clear-text scheme literal (cf. ct/harbor.sh).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9000${CL}"
echo -e "${INFO}${YW} Initial admin credentials (inside the container):${CL}"
echo -e "${TAB}cat /root/sentry.creds${CL}"
