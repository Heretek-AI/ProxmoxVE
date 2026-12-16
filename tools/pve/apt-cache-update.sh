#!/usr/bin/env bash

# apt-cache-update.sh -- manage APT proxy settings in existing Proxmox VE LXC
# containers from the Proxmox host (request: Heretek-AI/ProxmoxVE#565,
# community-scripts/ProxmoxVE discussion 14749).
#
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Heretek-AI/ProxmoxVE/issues/565

set -euo pipefail

APP_NAME="apt-cache-update"
APT_PROXY_CONFIG_FILE="/etc/apt/apt.conf.d/00aptproxy.conf"
APT_PROXY_DEFAULT_PORT="3142"
APT_PROXY_REMOTE_TMP_PREFIX="/tmp/.apt-cache-update"

YW="\033[33m"
BL="\033[36m"
RD="\033[01;31m"
GN="\033[1;92m"
CL="\033[m"

usage() {
  cat <<'EOF'
Usage: apt-cache-update.sh [OPTIONS]

Manage APT HTTP proxy settings in existing Proxmox VE LXC containers. Run this
script on the Proxmox VE host (it uses pct); it never creates or starts a
container.

With no options an interactive whiptail dialog lists the containers, lets you
select one or more, and offers add/edit, remove or status.

Options:
  --set URL            Add or update the APT proxy in the selected containers.
                       URL may be http://HOST[:PORT], HOST:PORT or HOST. The
                       default port is 3142 (apt-cacher-ng). Only http:// is
                       accepted; paths, queries and credentials are rejected.
  --remove             Remove /etc/apt/apt.conf.d/00aptproxy.conf from the
                       selected containers.
  --status             Show the managed APT proxy config in the selected
                       containers.
  --containers LIST    Comma-separated container IDs (for example 100,101) or
                       "all" for every LXC container on the host. Required
                       with --set, --remove and --status.
  -h, --help           Show this help.

Examples:
  apt-cache-update.sh
  apt-cache-update.sh --set http://192.168.1.10:3142 --containers 100,101
  apt-cache-update.sh --set apt-cache.local --containers all
  apt-cache-update.sh --status --containers 100
  apt-cache-update.sh --remove --containers 100,101

The managed file contains an Acquire::http::Proxy line matching the one the
apt-cacher-ng installer writes. Stopped containers are skipped with a warning:
start them first, then re-run. Other files under /etc/apt/apt.conf.d are never
modified.
EOF
}

info() {
  printf '%b[INFO]%b %s\n' "$BL" "$CL" "$*"
}

ok() {
  printf '%b[OK]%b %s\n' "$GN" "$CL" "$*"
}

warn() {
  printf '%b[WARN]%b %s\n' "$YW" "$CL" "$*" >&2
}

error() {
  printf '%b[ERROR]%b %s\n' "$RD" "$CL" "$*" >&2
}

# Normalize and validate an APT proxy value:
#   http://HOST[:PORT], HOST:PORT or HOST -> http://HOST:PORT (default 3142).
# Prints the normalized URL on stdout and returns non-zero on any invalid
# value (wrong scheme, credentials, path/query/fragment, whitespace, quotes,
# shell metacharacters, invalid host or port). Only http:// is accepted
# because apt-cacher-ng serves plain HTTP.
apt_proxy_normalize_url() {
  local raw="${1:-}" scheme rest host port v6
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  [[ -n "$raw" ]] || return 1
  case "$raw" in
  *://*)
    scheme="${raw%%://*}"
    rest="${raw#*://}"
    ;;
  *)
    scheme="http"
    rest="$raw"
    ;;
  esac
  scheme="${scheme,,}"
  [[ "$scheme" == "http" ]] || return 1
  if [[ "$rest" == */ ]]; then
    rest="${rest%/}"
  fi
  [[ -n "$rest" ]] || return 1

  if [[ "$rest" =~ ^\[([0-9A-Fa-f:.]+)\](:([0-9]+))?$ ]]; then
    v6="${BASH_REMATCH[1]}"
    host="[${v6}]"
    port="${BASH_REMATCH[3]:-$APT_PROXY_DEFAULT_PORT}"
    [[ "$v6" == *:* && "$v6" != *:::* ]] || return 1
  elif [[ "$rest" =~ ^([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)(:([0-9]+))?$ ]]; then
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[4]:-$APT_PROXY_DEFAULT_PORT}"
    case "$host" in
    *..* | *.-* | *-.*) return 1 ;;
    *) ;;
    esac
    if [[ "$host" =~ ^[0-9.]+$ ]]; then
      local IFS='.'
      local -a octets=()
      local octet
      read -r -a octets <<<"$host"
      [[ ${#octets[@]} -eq 4 ]] || return 1
      for octet in "${octets[@]}"; do
        [[ "$octet" =~ ^[0-9]{1,3}$ ]] || return 1
        ((10#$octet <= 255)) || return 1
      done
    fi
  else
    return 1
  fi

  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  ((10#$port <= 65535)) || return 1
  printf 'http://%s:%s\n' "$host" "$port"
}

# Print the managed apt.conf.d fragment for a normalized proxy URL.
apt_proxy_config_content() {
  local url="$1"
  printf '// Managed by %s (Proxmox VE host utility); edit with %s or remove it.\n' \
    "$APP_NAME" "$APP_NAME"
  printf 'Acquire::http::Proxy "%s";\n' "$url"
}

# Print one "VMID<TAB>Status<TAB>Name" row per LXC container.
apt_proxy_list_containers() {
  pct list 2>/dev/null |
    awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1 "\t" $2 "\t" $NF }'
}

apt_proxy_container_exists() {
  local id="$1"
  apt_proxy_list_containers |
    awk -F '\t' -v id="$id" '$1 == id { found = 1 } END { exit !found }'
}

apt_proxy_container_running() {
  local id="$1" status
  status="$(pct status "$id" 2>/dev/null || true)"
  [[ "$status" == "status: running" ]]
}

apt_proxy_read_container() {
  local id="$1"
  pct exec "$id" -- cat "$APT_PROXY_CONFIG_FILE" 2>/dev/null
}

# Write the config atomically inside a running container: pct push into a
# container /tmp staging file, then mv over the managed path (same root
# filesystem). The host temp file is always removed.
apt_proxy_write_container() {
  local id="$1" url="$2" tmp remote_tmp rc=0
  tmp="$(mktemp)" || return 1
  if ! apt_proxy_config_content "$url" >"$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  remote_tmp="${APT_PROXY_REMOTE_TMP_PREFIX}.$$.conf"
  if ! pct push "$id" "$tmp" "$remote_tmp" --perms 0644; then
    rm -f -- "$tmp"
    pct exec "$id" -- rm -f "$remote_tmp" 2>/dev/null || true
    return 1
  fi
  if ! pct exec "$id" -- mv -f "$remote_tmp" "$APT_PROXY_CONFIG_FILE"; then
    pct exec "$id" -- rm -f "$remote_tmp" 2>/dev/null || true
    rc=1
  fi
  rm -f -- "$tmp"
  return "$rc"
}

apt_proxy_remove_container() {
  local id="$1"
  pct exec "$id" -- rm -f "$APT_PROXY_CONFIG_FILE"
}

# Apply one action to one running container. Returns non-zero only when the
# operation itself failed; status on an unconfigured container succeeds.
apt_proxy_apply_container() {
  local id="$1" action="$2" url="${3:-}" content
  case "$action" in
  set)
    if apt_proxy_write_container "$id" "$url"; then
      ok "Container ${id}: configured APT proxy ${url}"
      return 0
    fi
    error "Container ${id}: failed to write ${APT_PROXY_CONFIG_FILE}"
    return 1
    ;;
  remove)
    if apt_proxy_remove_container "$id"; then
      ok "Container ${id}: removed ${APT_PROXY_CONFIG_FILE}"
      return 0
    fi
    error "Container ${id}: failed to remove ${APT_PROXY_CONFIG_FILE}"
    return 1
    ;;
  status)
    if content="$(apt_proxy_read_container "$id")" && [[ -n "$content" ]]; then
      ok "Container ${id}: APT proxy configured in ${APT_PROXY_CONFIG_FILE}"
      printf '%s\n' "$content"
    else
      info "Container ${id}: no APT proxy configured in ${APT_PROXY_CONFIG_FILE}"
    fi
    return 0
    ;;
  *)
    error "Unknown action: ${action}"
    return 2
    ;;
  esac
}

# Resolve "all" or a comma-separated ID list to one validated VMID per line.
# Unknown or malformed IDs fail before any container is touched.
apt_proxy_resolve_containers() {
  local raw="$1" entry id
  local -A seen=()
  local -a ids=()
  if [[ "$raw" == "all" ]]; then
    while IFS=$'\t' read -r id _ _; do
      [[ -n "$id" ]] || continue
      ids+=("$id")
    done < <(apt_proxy_list_containers)
  else
    local -a entries=()
    IFS=',' read -r -a entries <<<"$raw"
    for entry in "${entries[@]}"; do
      entry="${entry//[[:space:]]/}"
      [[ -n "$entry" ]] || {
        error "Invalid empty container ID in list: ${raw}"
        return 1
      }
      [[ "$entry" =~ ^[0-9]{1,9}$ ]] || {
        error "Invalid container ID: ${entry}"
        return 1
      }
      if ! apt_proxy_container_exists "$entry"; then
        error "Container ${entry} not found"
        return 1
      fi
      ids+=("$entry")
    done
  fi
  ((${#ids[@]} > 0)) || {
    error "No LXC containers selected"
    return 1
  }
  for id in "${ids[@]}"; do
    [[ -n "${seen[$id]:-}" ]] && continue
    seen[$id]=1
    printf '%s\n' "$id"
  done
}

# Apply action to each container in a raw selection ("all" or comma list).
# Stopped containers are skipped with a warning (never auto-started) and make
# the run exit non-zero so automation notices the incomplete selection.
apt_proxy_apply_selection() {
  local action="$1" url="$2" raw="$3" id resolved rc=0
  if ! resolved="$(apt_proxy_resolve_containers "$raw")"; then
    return 1
  fi
  local -a ids=()
  mapfile -t ids <<<"$resolved"
  for id in "${ids[@]}"; do
    [[ -n "$id" ]] || continue
    if ! apt_proxy_container_running "$id"; then
      warn "Container ${id}: skipped (not running; start it and re-run)"
      rc=1
      continue
    fi
    if ! apt_proxy_apply_container "$id" "$action" "$url"; then
      rc=1
    fi
  done
  return "$rc"
}

apt_proxy_require_host() {
  if ! command -v pct >/dev/null 2>&1; then
    error "pct not found; run this script on a Proxmox VE host"
    return 1
  fi
}

apt_proxy_interactive() {
  if ! command -v whiptail >/dev/null 2>&1; then
    error "whiptail is required for interactive mode; use --set/--remove/--status with --containers"
    return 1
  fi
  apt_proxy_require_host || return 1

  local -a menu=()
  local id status name
  while IFS=$'\t' read -r id status name; do
    [[ -n "$id" ]] || continue
    menu+=("$id" "${name:-<no-name>} [${status}]" "OFF")
  done < <(apt_proxy_list_containers)
  if ((${#menu[@]} == 0)); then
    error "No LXC containers found on this host"
    return 1
  fi

  local selection
  if ! selection="$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "APT proxy settings" \
    --checklist "Select LXC containers to configure:" 22 78 12 "${menu[@]}" 3>&1 1>&2 2>&3 | tr -d '"')"; then
    return 0
  fi
  selection="$(printf '%s' "$selection" | tr -s '[:space:]' ' ')"
  selection="${selection# }"
  selection="${selection% }"
  if [[ -z "$selection" ]]; then
    info "No containers selected"
    return 0
  fi
  local selected_raw="${selection// /,}"

  local action
  if ! action="$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "APT proxy action" \
    --menu "Choose an action for the selected containers:" 16 68 4 \
    "set" "Add or update the APT proxy URL" \
    "remove" "Remove the managed APT proxy config" \
    "status" "Show the configured APT proxy" \
    3>&1 1>&2 2>&3)"; then
    return 0
  fi

  local url=""
  case "$action" in
  set)
    if ! url="$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "APT proxy URL" \
      --inputbox "APT proxy URL (HOST or HOST:PORT defaults to http://HOST:${APT_PROXY_DEFAULT_PORT}):" \
      12 72 "http://192.168.1.10:${APT_PROXY_DEFAULT_PORT}" 3>&1 1>&2 2>&3)"; then
      return 0
    fi
    if ! url="$(apt_proxy_normalize_url "$url")"; then
      error "Invalid APT proxy URL"
      return 1
    fi
    ;;
  remove | status)
    # No URL input needed.
    ;;
  *)
    error "Unknown action: ${action}"
    return 1
    ;;
  esac

  apt_proxy_apply_selection "$action" "$url" "$selected_raw"
}

main() {
  local action="" url="" raw_url="" containers=""
  if (($# == 0)); then
    apt_proxy_interactive
    return $?
  fi

  while (($#)); do
    case "$1" in
    -h | --help)
      usage
      return 0
      ;;
    --set)
      (($# >= 2)) || {
        error "--set requires a URL"
        return 2
      }
      [[ -z "$action" ]] || {
        error "Specify only one of --set, --remove or --status"
        return 2
      }
      action="set"
      raw_url="$2"
      shift 2
      ;;
    --remove)
      [[ -z "$action" ]] || {
        error "Specify only one of --set, --remove or --status"
        return 2
      }
      action="remove"
      shift
      ;;
    --status)
      [[ -z "$action" ]] || {
        error "Specify only one of --set, --remove or --status"
        return 2
      }
      action="status"
      shift
      ;;
    --containers)
      (($# >= 2)) || {
        error "--containers requires a value"
        return 2
      }
      containers="$2"
      shift 2
      ;;
    *)
      error "Unknown option: $1"
      usage >&2
      return 2
      ;;
    esac
  done

  [[ -n "$action" ]] || {
    error "Specify one of --set, --remove or --status"
    usage >&2
    return 2
  }
  [[ -n "$containers" ]] || {
    error "--containers is required with --set, --remove and --status"
    usage >&2
    return 2
  }
  if [[ "$action" == "set" ]]; then
    if ! url="$(apt_proxy_normalize_url "$raw_url")"; then
      error "Invalid APT proxy URL: ${raw_url}"
      return 2
    fi
  fi
  apt_proxy_require_host || return 1
  apt_proxy_apply_selection "$action" "$url" "$containers"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
