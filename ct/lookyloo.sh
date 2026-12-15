#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Lookyloo/lookyloo

APP="Lookyloo"
var_tags="${var_tags:-security;phishing;capture}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/lookyloo ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "lookyloo" "Lookyloo/lookyloo"; then
    # fetch_and_deploy_gh_release records the new version in
    # ~/.lookyloo before the dependency rebuild below runs. Preserve
    # the previously recorded version until the whole update succeeds,
    # so a failed update is retried instead of reported as up to date.
    local version_file="$HOME/.lookyloo"
    local had_version_file=0
    local old_version=""
    local new_version=""
    if [[ -f "$version_file" ]]; then
      had_version_file=1
      old_version="$(cat "$version_file")"
    fi
    restore_version_file() {
      if [[ "$had_version_file" == "1" ]]; then
        printf '%s\n' "$old_version" >"$version_file"
      else
        rm -f "$version_file"
      fi
    }
    abort_update() {
      restore_version_file
      msg_error "${APP} update failed; previous version marker restored for retry (check: journalctl -u lookyloo)"
      exit 1
    }

    msg_info "Stopping Service"
    systemctl stop lookyloo
    msg_ok "Stopped Service"

    # Tarball deploy without CLEAN_INSTALL copies the new release over
    # /opt/lookyloo without wiping it, so operator config
    # (config/*.json), .env, captures and cache/indexing data survive.
    msg_info "Updating ${APP}"
    if ! fetch_and_deploy_gh_release "lookyloo" "Lookyloo/lookyloo" "tarball"; then
      abort_update
    fi
    if [[ -f "$version_file" ]]; then
      new_version="$(cat "$version_file")"
    fi
    restore_version_file
    msg_ok "Updated ${APP} sources"

    # Valkey 8.0 must exist as the sibling build the backend launches
    # (cache/run_redis.sh looks for ../../valkey/src/valkey-server).
    if [[ ! -x /opt/valkey/src/valkey-server ]]; then
      msg_info "Building Valkey 8.0 (sibling of /opt/lookyloo)"
      if [[ ! -d /opt/valkey/.git ]]; then
        if ! $STD git clone --depth 1 --branch 8.0 https://github.com/valkey-io/valkey.git /opt/valkey; then
          abort_update
        fi
      fi
      if ! $STD make -C /opt/valkey -j"$(nproc)"; then
        abort_update
      fi
      msg_ok "Built Valkey"
    fi

    # Restore the runtime layout the tarball may not carry and keep
    # operator config: samples are only copied when no config exists.
    mkdir -p /opt/lookyloo/cache /opt/lookyloo/indexing /opt/lookyloo/scraped \
      /opt/lookyloo/logs /opt/lookyloo/user_agents /opt/lookyloo/known_content_user \
      /opt/lookyloo/archived_captures /opt/lookyloo/discarded_captures
    if [[ ! -f /opt/lookyloo/.env ]]; then
      printf "%s\n" "LOOKYLOO_HOME='/opt/lookyloo'" >/opt/lookyloo/.env
    fi
    if [[ ! -f /opt/lookyloo/config/generic.json && -f /opt/lookyloo/config/generic.json.sample ]]; then
      cp /opt/lookyloo/config/generic.json.sample /opt/lookyloo/config/generic.json
    fi
    if [[ ! -f /opt/lookyloo/config/modules.json && -f /opt/lookyloo/config/modules.json.sample ]]; then
      cp /opt/lookyloo/config/modules.json.sample /opt/lookyloo/config/modules.json
    fi
    chown -R lookyloo:lookyloo /opt/lookyloo

    if [[ ! -x /home/lookyloo/.local/bin/poetry ]]; then
      msg_info "Installing Poetry"
      if ! runuser -u lookyloo -- bash -c 'curl -fsSL --proto "=https" --proto-redir "=https" --tlsv1.2 https://install.python-poetry.org | python3 -'; then
        abort_update
      fi
      msg_ok "Installed Poetry"
    fi

    # Mirrors upstream bin/update.py minus the git-pull step (this
    # installer deploys release tarballs, not a git clone): dependencies,
    # Playwright browsers, config validate/update, 3rd-party and SRI.
    msg_info "Installing Dependencies (Patience)"
    if ! runuser -u lookyloo -- env HOME=/home/lookyloo PATH=/home/lookyloo/.local/bin:/usr/local/bin:/usr/bin:/bin bash -c 'set -e; cd /opt/lookyloo; poetry config virtualenvs.in-project true; poetry install; poetry run playwright install; poetry run tools/validate_config_files.py --update; poetry run tools/validate_config_files.py --check; poetry run tools/3rdparty.py; poetry run tools/generate_sri.py'; then
      abort_update
    fi
    msg_ok "Installed Dependencies"

    msg_info "Starting Service"
    if ! systemctl start lookyloo; then
      abort_update
    fi
    msg_ok "Started Service"

    msg_info "Waiting for ${APP} to become healthy"
    local healthy=""
    local deadline=$((SECONDS + 90))
    local time_left curl_max
    while ((SECONDS < deadline)); do
      time_left=$((deadline - SECONDS))
      if ((time_left <= 0)); then
        break
      fi
      curl_max=5
      if ((time_left < curl_max)); then
        curl_max=$time_left
      fi
      if curl -fsS --connect-timeout 2 --max-time "${curl_max}" "http://127.0.0.1:5100/" >/dev/null 2>&1; then
        healthy="yes"
        break
      fi
      if ((time_left > 1)); then
        sleep 1
      fi
    done
    if [[ -z "$healthy" ]]; then
      systemctl stop lookyloo >/dev/null 2>&1 || true
      abort_update
    fi
    msg_ok "${APP} is healthy"

    # Dependencies and first start succeeded: record the new version.
    if [[ -n "$new_version" ]]; then
      printf '%s\n' "$new_version" >"$version_file"
    fi

    msg_ok "Updated successfully!"
    exit
  fi
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5100${CL}"
echo -e "${INFO}${YW} Keep port 5100 on a trusted network: Lookyloo has no default login and captures arbitrary URLs submitted to it.${CL}"
