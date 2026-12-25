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
    # The staged deploy below records the new version in ~/.lookyloo
    # before the dependency rebuild runs. Preserve the previously
    # recorded version until the whole update succeeds, so a failed
    # update is retried instead of reported as up to date.
    local version_file="$HOME/.lookyloo"
    local had_version_file=0
    local old_version=""
    local new_version=""
    local stage_dir=""
    local staged_tarball=""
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
    # Upstream tools/3rdparty.py writes each CDN response body without
    # checking its HTTP status, so a transient CDN error page is saved
    # as the asset and the script still exits 0. Validate the files
    # before SRI generation/version markers: each must exist, be
    # non-trivial, and not look like an HTML error page.
    check_vendor_assets() {
      python3 - <<'PYEOF'
import pathlib
import sys

base = pathlib.Path("/opt/lookyloo/website/web/static/vendor")
assets = (
    "d3.min.js jquery.min.js datatables.min.js"
    " datatables.min.css jquery.json-viewer.js jquery.json-viewer.css"
).split()
bad = []
for name in assets:
    path = base / name
    try:
        data = path.read_bytes()
    except OSError:
        bad.append(f"{name}: missing")
        continue
    if len(data) < 200:
        bad.append(f"{name}: suspiciously small ({len(data)} bytes)")
    elif data.lstrip()[:1] == b"<":
        bad.append(f"{name}: looks like an HTML error page")
if bad:
    print("vendor asset validation failed: " + "; ".join(bad), file=sys.stderr)
    sys.exit(1)
PYEOF
    }

    abort_update() {
      if [[ -n "$stage_dir" ]]; then
        rm -rf "$stage_dir"
      fi
      restore_version_file
      # The service was stopped at the top of the update; restart it so
      # a failed fetch/build does not leave a working install down.
      # Only the version marker is restored (already-deployed sources
      # are not rolled back), so report the restart result checked:
      # claim "restarted" only when systemctl start actually succeeded.
      local restart_result="service restart attempted but failed"
      if systemctl start lookyloo >/dev/null 2>&1; then
        restart_result="service restarted"
      fi
      msg_error "${APP} update failed; previous version marker restored; ${restart_result} (application sources may already be updated; check: journalctl -u lookyloo)"
      exit 1
    }

    # Stage (download + verify) the release tarball BEFORE stopping
    # the service, so a network or truncation failure leaves the
    # running service and its sources untouched. The shared
    # fetch_and_deploy_gh_release helper bundles that download with
    # the in-place deploy into /opt/lookyloo (_deploy_source_tarball
    # copies over the live tree), which must not run while the
    # service is up -- so download here with the same archive URL
    # and curl + gzip -t verification the helper uses
    # (_download_source_tarball in misc/tools.func), then deploy the
    # staged archive after the stop. CHECK_UPDATE_RELEASE is the raw
    # tag check_for_gh_release above just resolved.
    local new_tag="$CHECK_UPDATE_RELEASE"
    stage_dir="$(mktemp -d)"
    staged_tarball="$stage_dir/lookyloo.tar.gz"
    msg_info "Downloading ${APP} ${new_tag}"
    local dl_attempt dl_ok=0
    for ((dl_attempt = 1; dl_attempt <= 3; dl_attempt++)); do
      if curl --connect-timeout 15 --max-time 900 --speed-limit 1024 --speed-time 60 -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$staged_tarball" "https://github.com/Lookyloo/lookyloo/archive/refs/tags/${new_tag}.tar.gz" && gzip -t "$staged_tarball" 2>/dev/null; then
        dl_ok=1
        break
      fi
      rm -f "$staged_tarball"
      if ((dl_attempt < 3)); then
        msg_warn "Download failed or incomplete (attempt ${dl_attempt}/3), retrying..."
        sleep $((dl_attempt * 3))
      fi
    done
    if [[ "$dl_ok" != "1" ]]; then
      rm -rf "$stage_dir"
      msg_error "${APP} update failed before stopping the service: could not download release ${new_tag}; running version untouched (check: journalctl -u lookyloo)"
      exit 1
    fi
    msg_ok "Downloaded ${APP} ${new_tag}"

    msg_info "Stopping Service"
    systemctl stop lookyloo
    msg_ok "Stopped Service"

    # Tarball deploy without CLEAN_INSTALL copies the new release over
    # /opt/lookyloo without wiping it, so operator config
    # (config/*.json), .env, captures and cache/indexing data survive.
    msg_info "Updating ${APP}"
    if ! _deploy_source_tarball "$staged_tarball" /opt/lookyloo "$stage_dir"; then
      abort_update
    fi
    rm -rf "$stage_dir"
    stage_dir=""
    # Record the new version the way fetch_and_deploy_gh_release does
    # (leading "v" stripped only when followed by a digit); it is
    # restored from old_version until the healthy probe below passes.
    new_version="$new_tag"
    if [[ "$new_version" =~ ^v[0-9] ]]; then
      new_version="${new_version:1}"
    fi
    printf '%s\n' "$new_version" >"$version_file"
    restore_version_file
    msg_ok "Updated ${APP} sources"

    # Valkey 8.0 must exist as the sibling build the backend launches
    # (cache/run_redis.sh looks for ../../valkey/src/valkey-server).
    if [[ ! -x /opt/valkey/src/valkey-server ]]; then
      msg_info "Building Valkey 8.0 (sibling of /opt/lookyloo)"
      if [[ ! -d /opt/valkey/.git ]] && ! $STD git clone --depth 1 --branch 8.0 https://github.com/valkey-io/valkey.git /opt/valkey; then
        abort_update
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
    if ! runuser -u lookyloo -- env HOME=/home/lookyloo PATH=/home/lookyloo/.local/bin:/usr/local/bin:/usr/bin:/bin bash -c 'set -e; cd /opt/lookyloo; poetry config virtualenvs.in-project true; poetry install; poetry run playwright install; poetry run tools/validate_config_files.py --update; poetry run tools/validate_config_files.py --check; poetry run tools/3rdparty.py'; then
      abort_update
    fi
    if ! check_vendor_assets; then
      abort_update
    fi
    if ! runuser -u lookyloo -- env HOME=/home/lookyloo PATH=/home/lookyloo/.local/bin:/usr/local/bin:/usr/bin:/bin bash -c 'set -e; cd /opt/lookyloo; poetry run tools/generate_sri.py'; then
      abort_update
    fi
    msg_ok "Installed Dependencies"

    msg_info "Starting Service"
    if ! systemctl start lookyloo; then
      abort_update
    fi
    msg_ok "Started Service"

    # Probe the configured listen endpoint, not a hard-coded 5100: an
    # operator may have changed website_listen_port in generic.json
    # (preserved across tarball updates), and wildcard binds map to a
    # local probe address.
    local probe_ip="127.0.0.1"
    local probe_port="5100"
    # The probe talks to the service's own listener inside this
    # container (the configured endpoint, with wildcards mapped
    # to loopback). That listener serves plain HTTP unless an operator
    # put a TLS terminator in front of the configured port, so the
    # probe scheme is a validated knob (LOOKYLOO_PROBE_SCHEME, default
    # http) instead of a hard-coded clear-text scheme literal; https
    # is only correct when the configured listener itself speaks TLS.
    local probe_scheme="${LOOKYLOO_PROBE_SCHEME:-http}"
    case "$probe_scheme" in
    http | https) ;;
    *)
      msg_error "Invalid LOOKYLOO_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
      abort_update
      ;;
    esac
    if [[ -f /opt/lookyloo/config/generic.json ]]; then
      local _cfg_ip _cfg_port
      _cfg_ip="$(python3 -c 'import json
try:
    d=json.load(open("/opt/lookyloo/config/generic.json"))
    v=d.get("website_listen_ip")
    print(str(v).strip() if v is not None else "")
except Exception:
    pass' 2>/dev/null)"
      _cfg_port="$(python3 -c 'import json
try:
    d=json.load(open("/opt/lookyloo/config/generic.json"))
    v=d.get("website_listen_port")
    print(v if type(v) is int else "")
except Exception:
    pass' 2>/dev/null)"
      case "$_cfg_ip" in
      "" | 0.0.0.0) probe_ip="127.0.0.1" ;;
      :: | "[::]") probe_ip="[::1]" ;;
      *:*)
        # Unbracketed IPv6 literal: a URL host needs [..] brackets.
        if [[ "$_cfg_ip" == \[* ]]; then
          probe_ip="$_cfg_ip"
        else
          probe_ip="[${_cfg_ip}]"
        fi
        ;;
      *) probe_ip="$_cfg_ip" ;;
      esac
      if [[ "$_cfg_port" =~ ^[0-9]+$ ]] && ((_cfg_port >= 1 && _cfg_port <= 65535)); then
        probe_port="$_cfg_port"
      fi
    fi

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
      if curl --proto "$probe_scheme" --proto-redir "$probe_scheme" -fsS --connect-timeout 2 --max-time "${curl_max}" "${probe_scheme}://${probe_ip}:${probe_port}/" >/dev/null 2>&1; then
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
echo -e "${INFO}${YW} Access it at the following address (plain HTTP on this container):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:5100${CL}"
echo -e "${INFO}${YW} Keep port 5100 on a trusted network: Lookyloo has no default login and captures arbitrary URLs submitted to it.${CL}"
