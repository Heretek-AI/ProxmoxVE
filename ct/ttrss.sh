#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tt-rss/tt-rss

APP="Tiny Tiny RSS"
var_tags="${var_tags:-rss;feeds;reader}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/ttrss-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ttrss"
var_install="${NSAPP}-install"
color
catch_errors

TTRSS_STAMP="${HOME:-/root}/.ttrss"
TTRSS_REPO="https://github.com/tt-rss/tt-rss.git"

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/tt-rss/update.php ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/ttrss-update ]]; then
    msg_error "Updater not found at /usr/local/bin/ttrss-update"
    exit 1
  fi

  local current_commit=""
  if [[ -r "${TTRSS_STAMP}" ]]; then
    IFS= read -r current_commit <"${TTRSS_STAMP}" || true
  fi
  if [[ ! "${current_commit}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Cannot read the installed ${APP} commit from ${TTRSS_STAMP}; refusing to update blind."
    exit 1
  fi

  # Upstream publishes no releases — only commits — so "latest" is
  # the current HEAD of the main branch. Resolve it BEFORE the
  # updater stops any service; an unparseable answer fails closed
  # and leaves the installed commit running.
  local latest_commit=""
  latest_commit=$(git ls-remote "${TTRSS_REPO}" HEAD 2>/dev/null | awk 'NR==1 {print $1}')
  if [[ ! "${latest_commit}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Could not resolve the latest ${APP} commit from ${TTRSS_REPO}; leaving ${current_commit} unchanged."
    exit 1
  fi

  if [[ "${latest_commit}" == "${current_commit}" ]]; then
    msg_ok "${APP} ${latest_commit} already installed; nothing to do."
    exit 0
  fi

  # ttrss-update clones and verifies the target commit and stages
  # the new tree before stopping the daemon/PHP-FPM; on failure it
  # restores the previous tree and restarts the services. The
  # version stamp is left untouched on any failure.
  msg_info "Updating ${APP} ${current_commit} -> ${latest_commit}"
  if ! $STD /usr/local/bin/ttrss-update "${latest_commit}"; then
    msg_error "${APP} update failed; the previous installation was restored."
    exit 1
  fi
  msg_ok "Updated ${APP}"

  # Bounded readiness probe: healthcheck must answer with body OK.
  # A bare HTTP 200 proves little — upstream prints PHP exceptions
  # (e.g. database connection failures) with status 200.
  msg_info "Waiting for ${APP} to become healthy"
  local ready=0 deadline health_body=""
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    health_body=$(curl -fsS --connect-timeout 2 --max-time 5 \
      http://127.0.0.1/public.php?op=healthcheck 2>/dev/null || true)
    if [[ "${health_body}" == "OK" ]]; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "${ready}" != "1" ]]; then
    msg_error "${APP} did not become ready on port 80 (check: journalctl -u ttrss -n 50). The new commit is deployed but the version stamp was not updated; fix the service, verify http://127.0.0.1/public.php?op=healthcheck answers OK, then re-run the updater."
    exit 1
  fi

  # Version stamp: written only after the verified start above.
  printf '%s\n' "${latest_commit}" >"${TTRSS_STAMP}"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} Log in as admin; the generated admin and database passwords are in /root/ttrss-credentials inside the container.${CL}"
