#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/odysseus-dev/odysseus

APP="Odysseus"
var_tags="${var_tags:-ai;workspace;llm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_odysseus_branch selects the upstream git branch to clone/track
# (default: main, upstream's curated branch; dev is upstream's rolling
# development branch).
export var_odysseus_branch="${var_odysseus_branch:-}"

header_info "$APP"
variables
# Pin the slug after variables(): variables() derives NSAPP/var_install
# from APP, and the explicit value guarantees var_install resolves to
# install/odysseus-install.sh regardless of derivation details.
NSAPP="odysseus"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/odysseus/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local app_home="/opt/odysseus"
  # Track the branch checked out at creation unless explicitly
  # overridden, so a 'dev' install is not silently updated from main.
  local branch="${var_odysseus_branch:-$(runuser -u odysseus -- git -C "${app_home}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)}"
  # rev-parse prints "HEAD" for a detached checkout, which is not a
  # branch to fetch; fall back to main like any other invalid name.
  [[ "${branch}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "${branch}" != *".."* && "${branch}" != "HEAD" ]] || branch="main"
  # An explicit override is user intent, not inference: reject an
  # invalid name (e.g. dev..oops) before stopping the service instead
  # of silently updating main, matching the installer's validation.
  if [[ -n "${var_odysseus_branch:-}" ]] &&
    [[ ! "${var_odysseus_branch}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ||
      "${var_odysseus_branch}" == *".."* || "${var_odysseus_branch}" == "HEAD" ]]; then
    msg_error "Invalid var_odysseus_branch value: ${var_odysseus_branch}"
    exit 1
  fi

  msg_info "Stopping Service"
  systemctl stop odysseus
  msg_ok "Stopped Service"

  # Fast-forward only: a failed fetch or merge (e.g. local commits in
  # the app tree) leaves the installed code untouched, and the service
  # is restarted on the previous version below. The untracked .env
  # (mode 600, holds the generated admin password) and data/ directory
  # are never touched by git.
  msg_info "Updating ${APP} (${branch})"
  if ! runuser -u odysseus -- env HOME="${app_home}" \
    git -C "${app_home}" fetch --quiet origin "${branch}" ||
    ! runuser -u odysseus -- env HOME="${app_home}" \
      git -C "${app_home}" merge --ff-only --quiet FETCH_HEAD; then
    msg_error "Git update failed - restarting the previous version"
    systemctl start odysseus || true
    exit 1
  fi
  msg_ok "Updated ${APP} sources"

  # Persist the tracked branch: fetch + ff-merge above leaves the local
  # branch named whatever it was (e.g. main), so a later bare update
  # would infer main and miss the selected branch's commits. HEAD is
  # unchanged, so switching (creating the local branch if needed) is
  # safe; dirty-tree conflicts fail here with the service still stopped
  # on the previous code, which the next update retries.
  if ! runuser -u odysseus -- env HOME="${app_home}" \
    git -C "${app_home}" switch -C "${branch}" FETCH_HEAD; then
    msg_error "Failed to switch local checkout to ${branch} - restarting the previous version"
    systemctl start odysseus || true
    exit 1
  fi

  msg_info "Installing Dependencies"
  UV_PYTHON_INSTALL_DIR="/usr/local/lib/uv/python" PYTHON_VERSION="3.12" setup_uv || {
    msg_error "uv setup failed - restarting the previous version"
    systemctl start odysseus || true
    exit 1
  }
  if [[ ! -x "${app_home}/venv/bin/python" ]]; then
    runuser -u odysseus -- env HOME="${app_home}" UV_CACHE_DIR="${app_home}/.cache/uv" \
      UV_PYTHON_INSTALL_DIR="/usr/local/lib/uv/python" \
      uv venv --clear --python 3.12 "${app_home}/venv" || {
        msg_error "Failed to create the Odysseus virtual environment"
        systemctl start odysseus || true
        exit 1
      }
  fi
  runuser -u odysseus -- env HOME="${app_home}" UV_CACHE_DIR="${app_home}/.cache/uv" \
    UV_PYTHON_INSTALL_DIR="/usr/local/lib/uv/python" \
    uv pip install --python "${app_home}/venv/bin/python" \
    -r "${app_home}/requirements.txt" || {
      msg_error "Failed to install Odysseus dependencies"
      systemctl start odysseus || true
      exit 1
    }
  msg_ok "Installed Dependencies"

  # setup.py is safe to re-run (upstream): it creates any missing data
  # directories, initializes the database schema, and leaves the
  # existing admin account untouched.
  msg_info "Running Odysseus Setup"
  (cd "${app_home}" && runuser -u odysseus -- env HOME="${app_home}" \
    ./venv/bin/python setup.py </dev/null) || {
      msg_error "Odysseus setup failed"
      systemctl start odysseus || true
      exit 1
    }
  msg_ok "Ran Odysseus Setup"

  msg_info "Starting Service"
  systemctl start odysseus
  msg_ok "Started Service"

  msg_info "Waiting for Odysseus HTTP server"
  local api_ready=0
  local attempt
  for attempt in $(seq 1 60); do
    if curl -fsS --max-time 5 http://127.0.0.1:7000/api/auth/status >/dev/null 2>&1; then
      api_ready=1
      break
    fi
    sleep 2
  done
  if [[ "${api_ready}" != "1" ]]; then
    msg_error "Odysseus HTTP server did not become ready on port 7000 (check: journalctl -u odysseus -n 50)"
    exit 1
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:7000${CL}"
echo -e "${INFO}${YW} The generated admin password is in the container:${CL}"
echo -e "${TAB}pct exec ${CTID} -- cat /opt/odysseus/.env${CL}"
echo -e "${INFO}${YW} Workspace data: /opt/odysseus/data${CL}"
