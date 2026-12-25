#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/dockertest

APP="Ory Dockertest"
var_tags="${var_tags:-development;docker;go;testing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_ory_dockertest_version="${var_ory_dockertest_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ory-dockertest-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ory-dockertest"
var_install="${NSAPP}-install"
color
catch_errors

readonly ORY_DOCKERTEST_DIR="/opt/ory-dockertest"
readonly ORY_DOCKERTEST_MODULE_DIR="/opt/ory-dockertest/module"
readonly ORY_DOCKERTEST_BIN="/usr/local/bin/ory-dockertest"
readonly ORY_DOCKERTEST_CACHE_DIR="/var/cache/ory-dockertest/gocache"

ory_dockertest_docker_ready() {
  command -v docker >/dev/null 2>&1 || return 1
  timeout 15 docker info >/dev/null 2>&1 || return 1
  return 0
}

ory_dockertest_verify_package() {
  local module_dir
  [[ -x "$ORY_DOCKERTEST_BIN" ]] || return 1
  module_dir="$("$ORY_DOCKERTEST_BIN" path 2>/dev/null || true)"
  if [[ -z "$module_dir" || ! -f "$module_dir/go.mod" || ! -f "$module_dir/vendor/modules.txt" ]]; then
    return 1
  fi
  command -v go >/dev/null 2>&1 || return 1
  command -v docker >/dev/null 2>&1 || return 1
  mkdir -p "$ORY_DOCKERTEST_CACHE_DIR" || return 1
  ORY_DOCKERTEST_GOCACHE="$ORY_DOCKERTEST_CACHE_DIR" timeout 300 \
    "$ORY_DOCKERTEST_BIN" verify >/dev/null 2>&1
}

ory_dockertest_wait_for_ready() {
  local deadline
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if ory_dockertest_docker_ready; then
      break
    fi
    sleep 3
  done
  ory_dockertest_docker_ready || return 1
  ory_dockertest_verify_package
}

ory_dockertest_restore_marker() {
  local backup_dir="$1" marker="${HOME:-/root}/.ory-dockertest"
  if [[ -f "${backup_dir}/version" ]]; then
    cp -a "${backup_dir}/version" "$marker"
  elif [[ -f "${backup_dir}/version.absent" ]]; then
    rm -f "$marker"
  fi
}

ory_dockertest_rollback_and_probe() {
  local backup_dir="$1" rc=0
  if [[ -d "${backup_dir}/module" ]]; then
    if ! rm -rf "$ORY_DOCKERTEST_MODULE_DIR"; then
      msg_error "Failed to remove current ${APP} module before restore; backup retained at ${backup_dir}"
      return 1
    fi
    cp -a "${backup_dir}/module" "$ORY_DOCKERTEST_MODULE_DIR" || rc=1
  fi
  ory_dockertest_restore_marker "$backup_dir" || rc=1
  if ((rc != 0)); then
    msg_error "Failed to restore ${APP} module from backup; backup retained at ${backup_dir}"
    return 1
  fi
  if ory_dockertest_wait_for_ready; then
    msg_error "Rolled back to the previous ${APP} version (verified again); the update itself failed"
    return 0
  fi
  msg_error "Rollback version also failed the probe; check Docker/Go and ${ORY_DOCKERTEST_MODULE_DIR}"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "${ORY_DOCKERTEST_MODULE_DIR}/go.mod" || ! -x "$ORY_DOCKERTEST_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "ory-dockertest" "ory/dockertest"; then
    local stage_dir backup_dir go_ver go_backup_created=0
    stage_dir="$(mktemp -d /opt/ory-dockertest/.stage.XXXXXX)"
    backup_dir="$(mktemp -d /opt/ory-dockertest/.backup.XXXXXX)"
    if [[ -f "${HOME:-/root}/.ory-dockertest" ]]; then
      cp -a "${HOME:-/root}/.ory-dockertest" "${backup_dir}/version"
    else
      touch "${backup_dir}/version.absent"
    fi

    msg_info "Downloading ${APP} update"
    if ! fetch_and_deploy_gh_release "ory-dockertest" "ory/dockertest" "tarball" "latest" "$stage_dir"; then
      if ! ory_dockertest_restore_marker "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} release marker; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Failed to download ${APP} release; running installation untouched"
      exit 1
    fi
    if [[ ! -s "${stage_dir}/go.mod" ]]; then
      if ! ory_dockertest_restore_marker "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} release marker; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Downloaded ${APP} release is missing go.mod; running installation untouched"
      exit 1
    fi

    go_ver="$(grep -m1 '^go ' "${stage_dir}/go.mod" | awk '{print $2}')"
    if [[ "$go_ver" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
      if [[ -d /usr/local/go ]]; then
        if ! cp -a /usr/local/go "${backup_dir}/go"; then
          if ! ory_dockertest_restore_marker "$backup_dir"; then
            rm -rf "$stage_dir"
            msg_error "Failed to back up the Go toolchain and restore ${APP} release marker; backup retained at ${backup_dir}"
            exit 1
          fi
          rm -rf "$stage_dir" "$backup_dir"
          msg_error "Failed to back up the installed Go toolchain before upgrading to Go ${go_ver}; running installation untouched"
          exit 1
        fi
        go_backup_created=1
      fi
      if ! GO_VERSION="$go_ver" setup_go; then
        if ((go_backup_created == 1)); then
          rm -rf /usr/local/go
          if ! cp -a "${backup_dir}/go" /usr/local/go; then
            rm -rf "$stage_dir"
            msg_error "Failed to provision Go ${go_ver} and restore the previous Go toolchain; backup retained at ${backup_dir}"
            exit 1
          fi
          ln -sf /usr/local/go/bin/go /usr/local/bin/go
          ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt
        fi
        if ! ory_dockertest_restore_marker "$backup_dir"; then
          rm -rf "$stage_dir"
          msg_error "Failed to provision Go ${go_ver} and restore ${APP} release marker; backup retained at ${backup_dir}"
          exit 1
        fi
        rm -rf "$stage_dir" "$backup_dir"
        msg_error "Failed to provision Go ${go_ver}; running installation untouched"
        exit 1
      fi
      rm -rf "${backup_dir}/go"
    fi
    if ! (cd "$stage_dir" && $STD go mod vendor) || [[ ! -f "${stage_dir}/vendor/modules.txt" ]]; then
      if ! ory_dockertest_restore_marker "$backup_dir"; then
        rm -rf "$stage_dir"
        msg_error "Failed to restore ${APP} release marker; backup retained at ${backup_dir}"
        exit 1
      fi
      rm -rf "$stage_dir" "$backup_dir"
      msg_error "Failed to vendor Go dependencies for updated ${APP}; running installation untouched"
      exit 1
    fi

    msg_info "Creating Backup"
    [[ -d "$ORY_DOCKERTEST_MODULE_DIR" ]] && cp -a "$ORY_DOCKERTEST_MODULE_DIR" "${backup_dir}/module"
    msg_ok "Backup Created"

    rm -rf "$ORY_DOCKERTEST_MODULE_DIR"
    chmod 0755 "$stage_dir"
    mv "$stage_dir" "$ORY_DOCKERTEST_MODULE_DIR"
    msg_ok "Updated ${APP} module"

    msg_info "Verifying updated module (Docker daemon, Go toolchain, offline compile)"
    if ory_dockertest_wait_for_ready; then
      rm -rf "$backup_dir"
      msg_ok "Updated successfully!"
      exit 0
    fi
    msg_error "${APP} did not pass the post-update probe; rolling back"
    if ! ory_dockertest_rollback_and_probe "$backup_dir"; then
      msg_error "Backup retained at ${backup_dir} for recovery"
      exit 1
    fi
    rm -rf "$backup_dir"
    exit 1
  fi
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Ory Dockertest is a Go integration-test library, not a server or CLI: there is no web interface and no listening port. Docker Engine and the Go toolchain from go.mod are installed, Docker is running, and the module source with vendored dependencies is installed under /opt/ory-dockertest/module.%s\n%s%s Helper commands: ory-dockertest --version | --help | path | doctor | verify. Run tests as root or a user in the docker group; docker socket access is root-equivalent inside this container, so treat the LXC as trusted-only and never expose the Docker socket or add a public TCP listener.%s\n%s%s Using it in a project: create a Go module, add github.com/ory/dockertest/v4 or a local replace pointing at $(ory-dockertest path), and run tests with a reachable Docker daemon; upstream examples pull container images at test time and need network access. No secrets, config file or default credentials are generated.%s\n%s%s Updates via /usr/bin/update check ory/dockertest GitHub releases natively, vendor dependencies, verify offline compilation, and roll back to the previous module backup if verification fails.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
