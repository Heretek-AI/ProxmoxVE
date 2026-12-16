#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
if ! declare -F catch_errors >/dev/null || ! declare -F build_container >/dev/null; then
  echo "Failed to load the community-scripts core build.func." >&2
  exit 1
fi
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Shuffle/Shuffle

APP="Shuffle"
var_tags="${var_tags:-security;soar;automation;docker}"
# Upstream documents a 4 GB RAM minimum (8 GB+ recommended); OpenSearch
# alone runs with a 3 GB JVM heap, so 8192 MB is the sane default here.
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# PRIVILEGED LXC by default (loud warning on purpose): upstream's stack
# runs Docker inside this container, OpenSearch demands memlock
# ulimits and vm.max_map_count >= 262144 that an unprivileged LXC
# cannot grant, the backend mounts the Docker socket to build app
# images, and Orborus mounts the socket with seccomp=unconfined to
# deploy a worker container per workflow execution. That is root-
# equivalent access by design, never sandboxed - only run it where
# that trust level is acceptable; a privileged LXC breakout is a host
# compromise (same precedent as ct/greenbone.sh). vm.max_map_count is
# a host kernel setting: the installer tries to raise it from inside
# and fails loudly with the host command if the Proxmox host value is
# too low. A VM is the alternative if this trust level is not.
var_unprivileged="${var_unprivileged:-0}"
# Docker inside an LXC needs nesting (overlay2) and keyctl regardless
# of privilege; the installer deploys the stack with Docker Compose
# inside this container's own network namespace.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# It defaults empty on purpose: the install script falls back to the
# pinned Shuffle release, and an empty var_shuffle_version inside the
# container means update_script first reads the pending target the
# install script recorded at creation
# (/opt/shuffle/pending-version) and only then falls back to
# "latest" - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never
# move past the pin. Set var_shuffle_version=X.Y.Z before creating
# the container only to record that pending target; after install it
# can also be applied directly with
# /usr/local/bin/shuffle-update X.Y.Z. The recorded target is cleared
# only after that update succeeds.
export var_shuffle_version="${var_shuffle_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/shuffle-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="shuffle"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/shuffle/docker-compose.yml || ! -x /usr/local/bin/shuffle-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # shuffle-update resolves the target Shuffle release (an explicit
  # var_shuffle_version in this shell, else the pending target recorded
  # at creation in /opt/shuffle/pending-version, else the newest
  # release) plus the GHCR digests of every versioned image, pulls the
  # new images before touching the running stack, stops it, snapshots
  # .env and the compose file, moves only the version/digest pins in
  # /opt/shuffle/.env, and restarts the stack. A recorded pending
  # target is cleared by shuffle-update only after it installs or
  # verifies that version or a newer one, so a failed update keeps it for a
  # retry instead of the next run silently substituting "latest".
  # OpenSearch indices are written by the new release on first start,
  # so once that has happened an older release cannot be assumed to
  # read them: the updater restores the previous pin on failure but
  # your backup of the shuffle-database bind directory (together with
  # shuffle-apps and shuffle-files) is the real rollback for the data.
  # For one explicit release, run /usr/local/bin/shuffle-update X.Y.Z.
  local shuffle_target="${var_shuffle_version:-}"
  if [[ -z "${shuffle_target}" && -f /opt/shuffle/pending-version ]]; then
    shuffle_target="$(tr -d '[:space:]' </opt/shuffle/pending-version)"
    if [[ ! "${shuffle_target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Invalid recorded pending Shuffle version in /opt/shuffle/pending-version: ${shuffle_target} (expected X.Y.Z); fix or remove that file, or run /usr/local/bin/shuffle-update X.Y.Z"
      exit 1
    fi
  fi
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/shuffle-update "${shuffle_target:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u shuffle and docker compose -p shuffle --project-directory /opt/shuffle logs. The shuffle-database, shuffle-apps and shuffle-files directories were preserved (never deleted); restore them from your own backup if the new release wrote indices the old release cannot read."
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
# no string literal is repeated per line. Shuffle serves plain
# HTTP on 5001, so the address is printed scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s%s:5001%s\n%s%s First run: open the URL and complete initial setup to create the first admin account (no default credentials are created).%s\n%s%s Config (generated secrets inside, mode 0600): /opt/shuffle/.env - plain HTTP on port 5001; put a TLS terminator in front for untrusted networks. WARNING: PRIVILEGED LXC - Shuffle mounts the Docker socket and Orborus runs with seccomp=unconfined (upstream-required privileged operation, never sandboxed).%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
