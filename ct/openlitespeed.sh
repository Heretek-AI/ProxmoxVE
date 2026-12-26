#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openlitespeed.org | Github: https://github.com/litespeedtech/openlitespeed

APP="OpenLiteSpeed"
var_tags="${var_tags:-webserver;proxy}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-5}"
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

  if [[ ! -x /usr/local/lsws/bin/lshttpd ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "openlitespeed" "litespeedtech/openlitespeed"; then
    # Validate the release before stopping anything (core sets
    # CHECK_UPDATE_RELEASE; the version file is $HOME/.openlitespeed).
    OLS_RELEASE="${CHECK_UPDATE_RELEASE#v}"
    if [[ -z "${OLS_RELEASE}" ]]; then
      msg_error "No release version returned for ${APP}; aborting update."
      exit 1
    fi
    OLS_ARCH="x86_64"
    [[ "$(arch)" == "aarch64" ]] && OLS_ARCH="aarch64"

    # A backup retained by an earlier failed update must be reconciled
    # explicitly before another update runs: the backup helper would skip
    # paths already recorded in its manifest (keeping that older
    # snapshot), and the restore step after a successful install would
    # then replace the current configuration with the older snapshot and
    # delete it, discarding edits made since the failure. Refuse to
    # proceed (service untouched) until the operator has reviewed the
    # live configuration against the retained store and either restored
    # the snapshot manually or removed the store as superseded.
    local ols_backup_store="${BACKUP_DIR:-/opt/openlitespeed.backup}"
    if [[ -s "${ols_backup_store}/.manifest" ]]; then
      msg_error "Unresolved backup from a previous failed update retained at ${ols_backup_store}; refusing to update over it. Review the live configuration against that snapshot, restore it manually if needed, or remove ${ols_backup_store} if the live configuration is the one to keep, then re-run the update."
      exit 1
    fi

    msg_info "Stopping Service"
    # The upstream installer may leave no systemd unit behind; create
    # one in /etc/systemd/system when systemctl cannot find lshttpd,
    # mirroring install/openlitespeed-install.sh, so stop/start below
    # keep working on containers installed before that fix.
    if ! systemctl cat lshttpd >/dev/null 2>&1; then
      ols_service_file="/etc/systemd/system/lshttpd.service"
      if [[ -s /lib/systemd/system/lshttpd.service && ! -s "${ols_service_file}" ]]; then
        install -m 0644 /lib/systemd/system/lshttpd.service "${ols_service_file}"
      fi
      if [[ ! -s "${ols_service_file}" ]]; then
        cat >"${ols_service_file}" <<'EOF'
[Unit]
Description=OpenLiteSpeed HTTP Server
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=/tmp/lshttpd/lshttpd.pid
ExecStart=/usr/local/lsws/bin/lswsctrl start
ExecReload=/usr/local/lsws/bin/lswsctrl restart
ExecStop=/usr/local/lsws/bin/lswsctrl stop
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
        chmod 0644 "${ols_service_file}"
      fi
      sed -i 's|^ExecStart=.*|ExecStart=/usr/local/lsws/bin/lswsctrl start|' "${ols_service_file}"
      sed -i 's|^ExecReload=.*|ExecReload=/usr/local/lsws/bin/lswsctrl restart|' "${ols_service_file}"
      sed -i 's|^ExecStop=.*|ExecStop=/usr/local/lsws/bin/lswsctrl stop|' "${ols_service_file}"
      sed -i 's|^PIDFile=.*|PIDFile=/tmp/lshttpd/lshttpd.pid|' "${ols_service_file}"
      systemctl daemon-reload
    fi
    systemctl stop lshttpd 2>/dev/null || true
    msg_ok "Stopped Service"

    # Run backup + download + install in a background subshell and collect
    # its status with wait (same pattern as XBackBone): the subshell drops
    # the inherited ERR trap so a failure cannot exit before the service is
    # restarted, and catch_errors stays the sole trap owner in the parent.
    # The archive wraps everything in a top-level openlitespeed/ directory,
    # so strip it; the tarball's install.sh takes no positional arguments
    # (it ignores them and uses its built-in defaults, ports 7080/8088).
    local update_status=0
    (
      trap - ERR
      set -e
      create_backup /usr/local/lsws/conf /usr/local/lsws/admin/conf /usr/local/lsws/Example
      update_tmpdir="$(mktemp -d)"
      curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://github.com/litespeedtech/openlitespeed/releases/download/v${OLS_RELEASE}/openlitespeed-${OLS_RELEASE}-${OLS_ARCH}-linux.tgz" -o "${update_tmpdir}/openlitespeed.tgz"
      tar -xzf "${update_tmpdir}/openlitespeed.tgz" -C "${update_tmpdir}" --strip-components=1
      "$STD" bash "${update_tmpdir}/install.sh"
      rm -rf "${update_tmpdir}"
    ) &
    local update_pid=$!
    wait "${update_pid}" || update_status=$?
    if ((update_status != 0)); then
      msg_error "Update failed (exit code ${update_status}); restarting Service. Any backup created is retained in the default backup store for manual recovery."
      systemctl start lshttpd
      exit "${update_status}"
    fi
    msg_ok "Updated ${APP}"

    msg_info "Restoring Data"
    restore_backup
    msg_ok "Restored Data"

    msg_info "Starting Service"
    systemctl start lshttpd
    msg_ok "Started Service"
    # Record the installed version where check_for_gh_release reads it, so
    # the next run does not repeat the whole update cycle.
    printf '%s\n' "${OLS_RELEASE}" >"$HOME/.openlitespeed"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8088${CL}"
echo -e "${INFO}${YW} Administration interface:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:7080${CL}"
