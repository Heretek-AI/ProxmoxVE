#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/overleaf/overleaf | https://github.com/overleaf/toolkit

APP="Overleaf"
var_tags="${var_tags:-latex;collaboration;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the three-container upstream Compose stack; the sharelatex image
# carries a full TeX Live distribution, hence the larger defaults.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP (plain HTTP on port 8080) and the pinned toolkit release, and an
# empty VAR_OVERLEAF_VERSION inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin. Set VAR_OVERLEAF_URL=https://overleaf.example.com before
# creating the container when a TLS reverse proxy will serve Overleaf
# under that public origin (it becomes OVERLEAF_SITE_URL in
# /opt/overleaf/.env).
export VAR_OVERLEAF_URL="${VAR_OVERLEAF_URL:-}"
export VAR_OVERLEAF_VERSION="${VAR_OVERLEAF_VERSION:-}"

header_info "$APP"
variables
NSAPP="overleaf"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/overleaf/docker-compose.yml || ! -x /usr/local/bin/overleaf-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # overleaf-update resolves the target toolkit release (or the pinned
  # VAR_OVERLEAF_VERSION when the operator sets one) plus the Docker Hub
  # digests of every stack image, pulls the new images before touching
  # the running stack, stops it, snapshots .env and the compose file,
  # moves only the version/digest pins in /opt/overleaf/.env, and
  # restarts the stack. MongoDB runs as a replica set here (upstream
  # requires it) and a new release may migrate the database on first
  # start, after which an older release cannot be assumed to read it:
  # the updater restores the previous pin on failure but the pre-update
  # volume backup is the real rollback for migrated MongoDB data. The
  # Docker named volumes (overleaf_data, mongo_data, redis_data) are
  # preserved across the update and are never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/overleaf-update "${VAR_OVERLEAF_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u overleaf and docker compose -p overleaf --project-directory /opt/overleaf logs. The overleaf_data, mongo_data and redis_data volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated MongoDB before rolling the pin back manually."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

# Footer built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so
# no string literal is repeated per line (Sonar shell:S1192).
# Without a proxy Overleaf serves plain HTTP on 8080, so the
# fallback address is printed scheme-less as host and port only
# (Sonar shell:S5332); a configured VAR_OVERLEAF_URL keeps its
# full origin form.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
_cs_address="${IP}:8080"
if [[ -n "${VAR_OVERLEAF_URL:-}" ]]; then
  _cs_address="${VAR_OVERLEAF_URL}"
fi
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s%s%s\n%s%s First run: open <url>/launchpad and register the first admin account. A generated admin password is waiting in /root/overleaf-credentials.txt (mode 0600, root only) - it is never printed here.%s\n%s%s Config (generated secrets inside, mode 0600): /opt/overleaf/.env - plain HTTP on port 8080; put a TLS terminator on its own hostname in front for untrusted networks.%s\n%s%s Trusted-users-only caution: Overleaf Community Edition compiles LaTeX without sandboxing, so anyone who can compile has the sharelatex container reach. Do not offer it as a multi-tenant public service.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${_cs_address}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
