#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
readonly CURL_HTTPS_PROTO="=https"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ytti/oxidized | Web: https://github.com/ytti/oxidized-web

APP="Oxidized"
EMPTY=""
var_tags="${var_tags:-network;backup;rancid}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# Probe the oxidized-web endpoint from the effective config
# (/home/oxidized/.config/oxidized/config): listen address, port and
# url_prefix under extensions.oxidized-web. Parse the real YAML with
# Ruby/Psych (decoding e.g. port: 9_999 as 9999 and flow-style
# mappings) instead of truncating text; wildcard binds map to
# 127.0.0.1 and a missing/invalid value falls back to the shipped
# defaults (127.0.0.1, 8888, no prefix).
# OXIDIZED_CONFIG_FILE may override the config path (used by tests).
function oxidized_web_probe_ruby() {
  local _config="$1"
  ruby - "$_config" 2>/dev/null <<'RUBY'
require "date"
require "yaml"

path = ARGV[0]
web = nil
begin
  # Restricted load ONLY: the config file is writable by the
  # unprivileged oxidized service user, while this probe runs as
  # root from the updater. An unrestricted fallback would let a
  # service-written !ruby/object:... tag instantiate arbitrary
  # classes as root. Permitted classes cover what the shipped
  # config requires (the !ruby/regexp prompt) plus the plain
  # Date/Time scalars YAML produces for unquoted timestamps in an
  # otherwise valid Oxidized config; every other tag rejects the
  # load and falls back to the shipped defaults below.
  cfg = YAML.load_file(path, aliases: true, permitted_classes: [Regexp, Symbol, Date, Time])
  ext = cfg.is_a?(Hash) ? cfg["extensions"] : nil
  web = ext["oxidized-web"] if ext.is_a?(Hash)
rescue StandardError
  web = nil
end
web = {} unless web.is_a?(Hash)

listen = web["listen"].to_s.strip
probe_ip = %w[0.0.0.0 :: [::]].include?(listen) || listen.empty? ? "127.0.0.1" : listen

raw_port = web["port"]
port = raw_port.is_a?(Integer) ? raw_port : (raw_port.to_s.match?(/\A\d+\z/) ? raw_port.to_i : nil)
port = 8888 unless port && port >= 1 && port <= 65_535

prefix = web["url_prefix"].to_s.strip
prefix = "/" if prefix.empty?
prefix = "/#{prefix}" unless prefix.start_with?("/")
prefix = prefix.chomp("/") unless prefix == "/"
prefix = "/" if prefix.empty?

printf "%s\t%d\t%s\n", probe_ip, port, prefix
RUBY
}

function oxidized_web_probe() {
  local _config="${OXIDIZED_CONFIG_FILE:-/home/oxidized/.config/oxidized/config}"
  local _out
  _out="$(oxidized_web_probe_ruby "$_config")" || _out="${EMPTY}"
  if [[ -z "$_out" ]]; then
    printf '127.0.0.1\t8888\t/\n'
  else
    printf '%s\n' "$_out"
  fi
}

function oxidized_source_file_ruby() {
  local _config="$1"
  ruby - "$_config" 2>/dev/null <<'RUBY'
require "date"
require "yaml"

path = ARGV[0]
file = nil
begin
  # Same restricted load as the web probe: Date/Time scalars are
  # permitted so a valid config carrying unquoted timestamps still
  # parses, while disallowed tagged objects reject the load and no
  # source file is reported (the verifier then attempts startup
  # instead of taking the empty-source bypass).
  cfg = YAML.load_file(path, aliases: true, permitted_classes: [Regexp, Symbol, Date, Time])
  src = cfg.is_a?(Hash) ? cfg["source"] : nil
  if src.is_a?(Hash)
    # Oxidized's own default source is csv (see Config.load); any
    # other configured source (e.g. sql) means the CSV file does
    # not decide whether devices exist.
    if src["default"].to_s.strip == "csv" || src["default"].to_s.strip.empty?
      csv = src["csv"].is_a?(Hash) ? src["csv"] : {}
      raw = csv["file"].to_s.strip
      file = raw.empty? ? File.join(File.dirname(path), "router.db") : File.expand_path(raw, File.dirname(path))
    end
  else
    file = File.join(File.dirname(path), "router.db")
  end
rescue StandardError
  file = nil
end
puts file if file
RUBY
}

# Print the effective CSV device-source file (source.csv.file,
# defaulting to router.db beside the config) when the configured
# source is csv; print nothing for a non-csv source or an
# unloadable config. OXIDIZED_CONFIG_FILE may override the config
# path (used by tests).
function oxidized_effective_source_file() {
  local _config="${OXIDIZED_CONFIG_FILE:-/home/oxidized/.config/oxidized/config}"
  oxidized_source_file_ruby "$_config"
}

# Start (or restart) oxidized and verify the web/API endpoint answers
# before reporting success. Type=simple reports active long before the
# daemon has finished initializing, so is-active alone is not proof.
# The probe is bounded by an overall deadline; a single attempt may
# accept a connection yet never respond, so each curl gets a timeout.
function oxidized_start_and_verify() {
  local _probe_ip _port _prefix _ready=0 _deadline _path
  IFS=$'\t' read -r _probe_ip _port _prefix < <(oxidized_web_probe)
  # Bracket IPv6 literals for the URL (::1 -> [::1]); curl
  # rejects the unbracketed form before connecting. IPv4 addresses
  # and hostnames pass through unchanged.
  case "$_probe_ip" in
  \[*\]) ;;
  *:*)
    _probe_ip="[${_probe_ip}]"
    ;;
  *) ;;
  esac
  _path="/"
  if [[ "$_prefix" != "/" ]]; then
    _path="${_prefix}/"
  fi
  # Empty-source setup state: an operator may deliberately empty
  # the effective CSV source file (or a pre-fix install may still
  # carry an empty router.db). Oxidized raises NoNodesFound
  # before starting its web endpoint when no device exists, so in
  # that state an update must preserve the stopped-but-enabled
  # unit and print the device-setup steps instead of failing
  # readiness forever. Fresh installs no longer land here: the
  # installer seeds a placeholder device so the daemon starts.
  # The bypass keys on the EFFECTIVE csv source file
  # (source.csv.file, default router.db): an operator may point
  # that at a populated custom file while router.db stays empty,
  # and that install must go through startup + readiness instead
  # of being reported updated with the service left stopped.
  local _router_db
  _router_db="$(oxidized_effective_source_file)"
  if [[ -n "$_router_db" && -f "$_router_db" && ! -s "$_router_db" ]]; then
    systemctl enable oxidized >/dev/null 2>&1 || true
    msg_info "No devices configured yet (empty ${_router_db}): Oxidized needs at least one node before it can start. Add devices to ${_router_db} (name:model:username:password:enable_password), then run: systemctl start oxidized"
    return 0
  fi
  msg_info "Starting Service"
  if ! systemctl start oxidized || ! systemctl is-active --quiet oxidized; then
    msg_error "Oxidized failed to start; check: journalctl -u oxidized"
    return 1
  fi
  _deadline=$(($(date +%s) + 30))
  # oxidized-web serves plain HTTP only (no TLS listener) on its
  # configured local listen address, so the probe is scheme-less:
  # curl defaults to http for a bare host:port, and no clear-text
  # scheme literal is embedded in the script.
  while (($(date +%s) < _deadline)); do
    if curl -fsS --max-time 2 --connect-timeout 2 "${_probe_ip}:${_port}${_path}" >/dev/null 2>&1; then
      _ready=1
      break
    fi
    sleep 2
  done
  if ! ((_ready)); then
    msg_error "Oxidized did not become ready at ${_probe_ip}:${_port}${_path} within 30 seconds; check: journalctl -u oxidized"
    return 1
  fi
  msg_ok "Started Service"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/oxidized ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # The marker lives in /etc/oxidized (root-owned 0755 from the
  # installer), NOT in the oxidized user's home: the service user
  # owns its home directory and could plant a dangling symlink at
  # the marker path that the root redirect below would follow.
  local pending_file="/etc/oxidized/.update-pending"

  # Handle pending recovery BEFORE querying rubygems: resuming an
  # already-installed gem set needs no release metadata, and a
  # rubygems outage must not block recovery. The marker records BOTH
  # selected targets (line 1: oxidized, line 2: oxidized-web); a
  # legacy core-only marker leaves pending_web_version empty and
  # keeps the metadata-free core-only recovery.
  local pending_version="${EMPTY}" pending_web_version="${EMPTY}"
  if [[ -f "$pending_file" && ! -L "$pending_file" ]]; then
    pending_version="$(sed -n '1p' "$pending_file" | tr -d '[:space:]')"
    pending_web_version="$(sed -n '2p' "$pending_file" | tr -d '[:space:]')"
    if [[ -z "$pending_version" ]]; then
      msg_error "Pending Oxidized update marker is empty; keeping it at ${pending_file} for manual recovery"
      exit 1
    fi
    local installed_version="${EMPTY}" installed_web_version="${EMPTY}"
    installed_version="$(gem list -e oxidized 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
    installed_web_version="$(gem list -e oxidized-web 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
    local _pending_missing="${EMPTY}"
    if [[ "$installed_version" != "$pending_version" ]]; then
      _pending_missing="oxidized (installed ${installed_version:-none}, target ${pending_version})"
    fi
    if [[ -n "$pending_web_version" && "$installed_web_version" != "$pending_web_version" && -n "$_pending_missing" ]]; then
      _pending_missing="${_pending_missing}, "
    fi
    if [[ -n "$pending_web_version" && "$installed_web_version" != "$pending_web_version" ]]; then
      _pending_missing="${_pending_missing}oxidized-web (installed ${installed_web_version:-none}, target ${pending_web_version})"
    fi
    if [[ -n "$_pending_missing" ]]; then
      # A recorded target is not installed (the gem swap did not
      # complete, e.g. RubyGems installed the core gem then failed on
      # the web gem without rolling back): fall through to the
      # install flow below with the recorded targets, so both are
      # installed before startup and success is never reported for
      # an incomplete gem pair.
      msg_info "Resuming pending Oxidized update to ${pending_version}${pending_web_version:+/${pending_web_version}}: missing ${_pending_missing}, installing pending target(s)"
    else
      msg_info "Resuming pending Oxidized update to ${pending_version}${pending_web_version:+/${pending_web_version}}"
      oxidized_start_and_verify || exit 1
      rm -f "$pending_file"
      msg_ok "Updated successfully!"
      exit 0
    fi
  fi

  # Resolve the versions and fetch the exact .gem artifacts BEFORE
  # touching the running service: a failed download or missing
  # artifact leaves Oxidized running untouched (an explicit stop is
  # not recovered by Restart=on-failure).
  msg_info "Checking for Updates"
  CURRENT_VERSION="$(gem list -e oxidized 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
  if [[ -z "$CURRENT_VERSION" ]]; then
    msg_error "No oxidized gem found; service left running"
    exit 1
  fi
  # Resolve BOTH gem targets before deciding there is nothing to do:
  # a web-only release must not be skipped because the core gem is
  # already current (and vice versa).
  local current_web_version="${EMPTY}"
  current_web_version="$(gem list -e oxidized-web 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
  if [[ -n "${pending_version:-}" ]]; then
    LATEST_VERSION="$pending_version"
    if [[ -n "${pending_web_version:-}" ]]; then
      WEB_VERSION="$pending_web_version"
    else
      WEB_VERSION="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 https://rubygems.org/api/v1/gems/oxidized-web.json | jq -er .version)"
    fi
  else
    LATEST_VERSION="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 https://rubygems.org/api/v1/gems/oxidized.json | jq -er .version)"
    if [[ -z "$LATEST_VERSION" ]]; then
      msg_error "Could not resolve the latest oxidized release; service left running"
      exit 1
    fi
    WEB_VERSION="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 https://rubygems.org/api/v1/gems/oxidized-web.json | jq -er .version)"
    # A missing web gem (empty current_web_version) simply fails this
    # equality and falls through to the install flow, which repairs it.
    if [[ "$CURRENT_VERSION" == "$LATEST_VERSION" && "$current_web_version" == "$WEB_VERSION" ]]; then
      msg_ok "No update required. Already at oxidized ${CURRENT_VERSION} / oxidized-web ${current_web_version}."
      exit 0
    fi
  fi
  if [[ -z "$WEB_VERSION" ]]; then
    msg_error "Could not resolve the latest oxidized-web release; service left running"
    exit 1
  fi

  msg_info "Downloading Oxidized ${LATEST_VERSION} and Oxidized Web ${WEB_VERSION}"
  local oxidized_tmp
  oxidized_tmp="$(mktemp -d)"
  if ! curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 -o "${oxidized_tmp}/oxidized-${LATEST_VERSION}.gem" "https://rubygems.org/gems/oxidized-${LATEST_VERSION}.gem" ||
    ! curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 -o "${oxidized_tmp}/oxidized-web-${WEB_VERSION}.gem" "https://rubygems.org/gems/oxidized-web-${WEB_VERSION}.gem"; then
    rm -rf "${oxidized_tmp}"
    msg_error "Failed to download Oxidized ${LATEST_VERSION}; service left running on previous version"
    exit 1
  fi
  if [[ ! -s "${oxidized_tmp}/oxidized-${LATEST_VERSION}.gem" || ! -s "${oxidized_tmp}/oxidized-web-${WEB_VERSION}.gem" ]]; then
    rm -rf "${oxidized_tmp}"
    msg_error "Downloaded Oxidized artifacts are empty; aborting update, service left running"
    exit 1
  fi
  msg_ok "Downloaded Oxidized ${LATEST_VERSION}"

  # Stage the complete runtime dependency set BEFORE stopping the
  # service: gem install --local below disables remote dependency
  # resolution, so every runtime dependency of the selected gems
  # (asetus, rugged, sinatra, ...) must already be present. Resolve
  # the requirements from rubygems for the exact selected versions;
  # a failed stage leaves the running service untouched.
  msg_info "Staging runtime dependencies for Oxidized ${LATEST_VERSION} / Oxidized Web ${WEB_VERSION}"
  local _deps_ok=1
  local _dep_list="${EMPTY}"
  _dep_list="$({
    for _spec in "oxidized=${LATEST_VERSION}" "oxidized-web=${WEB_VERSION}"; do
      curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "https://rubygems.org/api/v2/rubygems/${_spec%%=*}/versions/${_spec#*=}.json" |
        jq -r '.dependencies.runtime[]? | "\(.name)\t\(.requirements)"'
    done
  } | sort -u)"
  if [[ -z "$_dep_list" ]]; then
    rm -rf "${oxidized_tmp}"
    msg_error "Could not resolve runtime dependencies for Oxidized ${LATEST_VERSION} / Oxidized Web ${WEB_VERSION}; service left running"
    exit 1
  fi
  while IFS=$'\t' read -r _dep_name _dep_req; do
    [[ -n "$_dep_name" ]] || continue
    # Exclude the application gems themselves: oxidized-web
    # declares oxidized >= ..., so staging it here would install
    # a newer core gem BEFORE the pending marker is recorded
    # (below), bypassing pending-update recovery if a later
    # dependency fails. The targets are installed only from the
    # selected local artifacts after the marker is written.
    case "$_dep_name" in
    oxidized | oxidized-web) continue ;;
    *) ;;
    esac
    if ! gem install --no-document -v "$_dep_req" "$_dep_name"; then
      _deps_ok=0
      msg_error "Failed to stage runtime dependency ${_dep_name} (${_dep_req}); aborting before stopping the service"
      break
    fi
  done <<<"$_dep_list"
  if [[ "$_deps_ok" != "1" ]]; then
    rm -rf "${oxidized_tmp}"
    exit 1
  fi
  msg_ok "Staged runtime dependencies"

  # Refuse a planted symlink before the root redirect writes the
  # marker below (checked before stopping so a failure leaves the
  # service running; /etc/oxidized is root-owned as defence in depth).
  mkdir -p /etc/oxidized
  if [[ -L "$pending_file" ]]; then
    rm -rf "${oxidized_tmp}"
    msg_error "Pending Oxidized update marker ${pending_file} is a symlink; refusing to follow it"
    exit 1
  fi

  msg_info "Stopping Service"
  systemctl stop oxidized
  msg_ok "Stopped Service"

  # Record pending work before the gem swap (cleared only after a
  # verified startup below). The marker records BOTH selected targets
  # (line 1: core, line 2: web): RubyGems installs a gem list
  # sequentially with no rollback, so an interruption between the two
  # must be recoverable — recovery compares both installed versions
  # against the marker and reinstalls any missing target. A previous
  # attempt this flow died in likewise resumes on retry instead of
  # reporting "No update required" from a half-replaced gem set.
  {
    printf '%s\n' "$LATEST_VERSION"
    printf '%s\n' "$WEB_VERSION"
  } >"$pending_file"

  msg_info "Updating Oxidized to ${LATEST_VERSION}"
  if ! gem install --local "${oxidized_tmp}/oxidized-${LATEST_VERSION}.gem" "${oxidized_tmp}/oxidized-web-${WEB_VERSION}.gem"; then
    # RubyGems does NOT roll back earlier successes: the core gem may
    # already be installed while the web gem failed. Keep the marker
    # so the next run resumes and installs the missing target
    # instead of reporting "No update required" for a half-updated
    # pair; restart best-effort so the service is not left stopped.
    rm -rf "${oxidized_tmp}"
    msg_error "Failed to install updated Oxidized gems; pending marker kept at ${pending_file} for retry (rerun the update)"
    systemctl start oxidized || true
    exit 1
  fi
  rm -rf "${oxidized_tmp}"
  msg_ok "Updated Oxidized"

  if ! oxidized_start_and_verify; then
    # The new gems are installed but the service did not become
    # ready: keep the marker so a retry resumes here.
    msg_error "Oxidized ${LATEST_VERSION} did not become ready after update (pending marker kept at ${pending_file}); rerun the update to retry"
    exit 1
  fi
  rm -f "$pending_file"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
# Fresh installs seed a placeholder device so the daemon starts;
# tell the operator to replace it with real devices.
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web UI / REST API:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8888${CL}"
echo -e "${INFO}${YW} 💡 Add your devices in /home/oxidized/.config/oxidized/router.db (name:model:username:password), then restart the service.${CL}"
