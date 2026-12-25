#!/usr/bin/env bash
# noninteractive_shim.sh — source this before running a community-scripts
# ct/*.sh on a Proxmox host to make installs/updates deterministic and
# non-interactive (prevents #1404 stdin/whiptail hangs, suppresses telemetry,
# wires apt-cacher-ng, and configures CT-side GitHub API / Docker caching).

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
export PHS_SILENT=1
export mode="${mode:-default}"
export MODE="${MODE:-default}"

export DIAGNOSTICS=no
export var_diagnostics=no
export TELEMETRY_URL="http://127.0.0.1:0/disabled"
export COMMUNITY_SCRIPTS_NO_TELEMETRY=1
export _API_TELEMETRY_LOADED=1
export _CS_HANGUP=1

export APT_CACHER="${APT_CACHER:-yes}"
export APT_CACHER_IP="${APT_CACHER_IP:-10.99.0.1}"
export var_apt_cacher="${var_apt_cacher:-yes}"

export var_unprivileged="${var_unprivileged:-1}"
export var_verbose="${var_verbose:-yes}"
export var_brg="${var_brg:-vmbr0}"
export var_net="${var_net:-dhcp}"
export var_timezone="${var_timezone:-UTC}"
export var_cpu="${var_cpu:-1}"
export var_ram="${var_ram:-1024}"
export var_disk="${var_disk:-4}"
export var_caddy_xcaddy="${var_caddy_xcaddy:-N}"
export var_template_storage="${var_template_storage:-local}"
export var_container_storage="${var_container_storage:-local-lvm}"

# No-op telemetry stubs: sourcing telemetry.func is bypassed via
# _API_TELEMETRY_LOADED=1 and any direct call succeeds silently with rc 0.
post_to_api() { return 0; }
post_update_to_api() { return 0; }
post_progress_to_api() { return 0; }
post_to_api_vm() { return 0; }
_telemetry_report_exit() { return 0; }
telemetry_new_attempt() { return 0; }
start_install_timer() { return 0; }
get_install_duration() { echo 0; return 0; }
devscripts_telemetry() {
  DIAGNOSTICS=no
  export DIAGNOSTICS
  return 0
}
if [ -n "${BASH_VERSION:-}" ]; then
  export -f \
    post_to_api \
    post_update_to_api \
    post_progress_to_api \
    post_to_api_vm \
    _telemetry_report_exit \
    telemetry_new_attempt \
    start_install_timer \
    get_install_duration \
    devscripts_telemetry
fi

# Core state dir: seed default.vars + diagnostics=no so select_storage() and
# diagnostics_check() never need a terminal on the nested test nodes.
factory_core_state_dir() {
  local dir="${COMMUNITY_SCRIPTS_STATE_DIR:-/usr/local/community-scripts}"
  mkdir -p "$dir" 2>/dev/null || return 0

  local vars="$dir/default.vars"
  if [ ! -f "$vars" ]; then
    cat >"$vars" <<EOF
# Seeded by heretek/factory/harness/noninteractive_shim.sh
var_unprivileged=${var_unprivileged}
var_cpu=${var_cpu}
var_disk=${var_disk}
var_ram=${var_ram}
var_brg=${var_brg}
var_net=${var_net}
var_ipv6_method=none
var_timezone=${var_timezone}
var_template_storage=${var_template_storage}
var_container_storage=${var_container_storage}
var_verbose=${var_verbose}
var_apt_cacher=${var_apt_cacher}
EOF
  else
    if ! grep -qE '^var_template_storage=' "$vars"; then
      printf 'var_template_storage=%s\n' "$var_template_storage" >>"$vars"
    fi
    if ! grep -qE '^var_container_storage=' "$vars"; then
      printf 'var_container_storage=%s\n' "$var_container_storage" >>"$vars"
    fi
  fi

  printf 'DIAGNOSTICS=no\n' >"$dir/diagnostics"
}

factory_ensure_shim_dir() {
  if [ -z "${FACTORY_SHIM_DIR:-}" ] || [ ! -d "${FACTORY_SHIM_DIR}" ]; then
    FACTORY_SHIM_DIR="$(mktemp -d "${TMPDIR:-/tmp}/factory-shim.XXXXXX")" || return 1
    export FACTORY_SHIM_DIR
  fi
  case ":${PATH}:" in
  *":${FACTORY_SHIM_DIR}:"*) ;;
  *) export PATH="${FACTORY_SHIM_DIR}:${PATH}" ;;
  esac
}

# Create the whiptail/dialog shim once per shell.
factory_install_whiptail_shim() {
  factory_ensure_shim_dir || return 1

  cat >"${FACTORY_SHIM_DIR}/whiptail" <<'SHIM'
#!/usr/bin/env bash
# Non-interactive whiptail/dialog replacement installed by
# noninteractive_shim.sh. Logs every call and answers with the safe default:
#   --yesno            exit 1 (No)
#   --msgbox/--infobox exit 0
#   --menu/--radiolist choose --default-item or the first tag (stderr)
#   --inputbox/--passwordbox print the supplied default (stderr)
log="${FACTORY_SHIM_LOG:-/tmp/factory-whiptail-shim.log}"
printf '%s\n' "whiptail $*" >>"$log" 2>/dev/null || true

mode=""
default_item=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
  --yesno)
    mode="yesno"
    break
    ;;
  --msgbox | --infobox)
    mode="msgbox"
    break
    ;;
  --menu | --radiolist | --checklist)
    mode="menu"
    break
    ;;
  --inputbox | --passwordbox)
    mode="input"
    break
    ;;
  --default-item)
    default_item="${args[$((i + 1))]:-}"
    ;;
  esac
done

case "$mode" in
yesno)
  exit 1
  ;;
msgbox)
  exit 0
  ;;
input)
  for ((i = 0; i < ${#args[@]}; i++)); do
    if [ "${args[$i]}" = "--inputbox" ] || [ "${args[$i]}" = "--passwordbox" ]; then
      printf '%s\n' "${args[$((i + 4))]:-}" >&2
      exit 0
    fi
  done
  printf '\n' >&2
  exit 0
  ;;
menu)
  for ((i = 0; i < ${#args[@]}; i++)); do
    if [ "${args[$i]}" = "--menu" ] || [ "${args[$i]}" = "--radiolist" ] || [ "${args[$i]}" = "--checklist" ]; then
      j=$((i + 5))
      first_tag="${args[$j]:-}"
      if [ -n "$default_item" ]; then
        while [ "$j" -lt "${#args[@]}" ]; do
          if [ "${args[$j]}" = "$default_item" ]; then
            printf '%s\n' "$default_item" >&2
            exit 0
          fi
          j=$((j + 2))
        done
      fi
      if [ -n "$first_tag" ]; then
        printf '%s\n' "$first_tag" >&2
        exit 0
      fi
      exit 1
    fi
  done
  exit 1
  ;;
*)
  exit 1
  ;;
esac
SHIM
  chmod 0755 "${FACTORY_SHIM_DIR}/whiptail"
  ln -sfn whiptail "${FACTORY_SHIM_DIR}/dialog"
}

# Host curl shim:
#  1) Block community-scripts telemetry URLs silently (return 0 with {})
#  2) Resolve /headers/* locally when available or silence 404 stderr
#  3) Rewrite read-only GET/HEAD api.github.com requests to FACTORY_GH_API_PROXY
#     with fail-open fallback to /usr/bin/curl on transport/5xx errors.
factory_install_curl_shim() {
  factory_ensure_shim_dir || return 1

  cat >"${FACTORY_SHIM_DIR}/curl" <<'CURL_SHIM'
#!/usr/bin/env bash
set -uo pipefail

REAL_CURL="${FACTORY_REAL_CURL:-/usr/bin/curl}"
if [ ! -x "$REAL_CURL" ]; then
  REAL_CURL="$(command -v -p curl 2>/dev/null || true)"
fi
[ -x "$REAL_CURL" ] || { printf 'curl shim: real curl not found\n' >&2; exit 127; }

method="GET"
has_write=0
has_headers_url=0
headers_url=""
has_gh_api=0
is_telemetry=0
has_o=0
out_dest=""
has_D=0
hdr_dest=""
has_head_flag=0
has_remote_name=0

args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
  -X | --request)
    next="${args[$((i + 1))]:-}"
    method="${next^^}"
    case "$method" in
    GET | HEAD) ;;
    *) has_write=1 ;;
    esac
    i=$((i + 2))
    continue
    ;;
  --request=*)
    method="${a#--request=}"
    method="${method^^}"
    case "$method" in
    GET | HEAD) ;;
    *) has_write=1 ;;
    esac
    ;;
  -X*)
    method="${a#-X}"
    method="${method^^}"
    case "$method" in
    GET | HEAD) ;;
    *) has_write=1 ;;
    esac
    ;;
  -I | --head)
    has_head_flag=1
    method="HEAD"
    ;;
  -d | --data | --data-raw | --data-binary | --data-urlencode | --json | -F | --form | --form-string | -T | --upload-file)
    has_write=1
    i=$((i + 2))
    continue
    ;;
  --data=* | --data-raw=* | --data-binary=* | --data-urlencode=* | --json=* | --form=* | --upload-file=*)
    has_write=1
    ;;
  -o | --output)
    has_o=1
    out_dest="${args[$((i + 1))]:-}"
    i=$((i + 2))
    continue
    ;;
  --output=*)
    has_o=1
    out_dest="${a#--output=}"
    ;;
  -D | --dump-header)
    has_D=1
    hdr_dest="${args[$((i + 1))]:-}"
    i=$((i + 2))
    continue
    ;;
  --dump-header=*)
    has_D=1
    hdr_dest="${a#--dump-header=}"
    ;;
  -O | --remote-name)
    has_remote_name=1
    ;;
  -w | --write-out)
    i=$((i + 2))
    continue
    ;;
  --write-out=*)
    ;;
  --proto | --proto-redir | --connect-timeout | --max-time | -m | --retry | --retry-delay | --retry-max-time | -H | --header | -A | --user-agent | -u | --user | -e | --referer)
    i=$((i + 2))
    continue
    ;;
  *telemetry.community-scripts.org* | *api.community-scripts.org/telemetry*)
    is_telemetry=1
    ;;
  */headers/*)
    has_headers_url=1
    headers_url="$a"
    ;;
  https://api.github.com/* | https://api.github.com)
    has_gh_api=1
    ;;
  esac
  i=$((i + 1))
done

if [ "$is_telemetry" -eq 1 ]; then
  if [ "$has_o" -eq 1 ] && [ -n "$out_dest" ] && [ "$out_dest" != "/dev/null" ]; then
    printf '{}\n' >"$out_dest" 2>/dev/null || true
  else
    printf '{}\n'
  fi
  exit 0
fi

if [ "$has_headers_url" -eq 1 ]; then
  rel="${headers_url#*://*/headers/}"
  rel="${rel%%\?*}"
  rel="${rel#./}"
  slug="${rel##*/}"
  for cand in \
    "${COMMUNITY_SCRIPTS_ROOT:-}/ct/headers/${rel#ct/}" \
    "${COMMUNITY_SCRIPTS_ROOT:-}/ct/headers/${slug}" \
    "/usr/local/community-scripts/headers/${rel}" \
    "${COMMUNITY_SCRIPTS_CORE_DIR:-}/headers/${rel}"; do
    if [ -n "$cand" ] && [ -s "$cand" ]; then
      if [ "$has_o" -eq 1 ] && [ -n "$out_dest" ]; then
        cp -f "$cand" "$out_dest"
      else
        cat "$cand"
      fi
      exit 0
    fi
  done
  exec "$REAL_CURL" "$@" 2>/dev/null
fi

if [ -n "${FACTORY_GH_API_PROXY:-}" ] && [ "$has_gh_api" -eq 1 ] && [ "$has_write" -eq 0 ] && [ "$has_remote_name" -eq 0 ]; then
  proxy_base="${FACTORY_GH_API_PROXY%/}"
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/factory-curl.XXXXXX")" || exec "$REAL_CURL" "$@"
  trap 'rm -rf "$tmp_dir"' EXIT

  proxy_args=()
  skip_next=0
  for ((j = 0; j < ${#args[@]}; j++)); do
    if [ "$skip_next" -eq 1 ]; then
      skip_next=0
      continue
    fi
    cur="${args[$j]}"
    case "$cur" in
    --proto | --proto-redir)
      skip_next=1
      continue
      ;;
    --proto=* | --proto-redir=* | --tlsv1.2 | --tlsv1.3)
      continue
      ;;
    -o | --output)
      proxy_args+=(-o "$tmp_dir/body")
      skip_next=1
      continue
      ;;
    --output=*)
      proxy_args+=(-o "$tmp_dir/body")
      continue
      ;;
    -D | --dump-header)
      proxy_args+=(-D "$tmp_dir/hdr")
      skip_next=1
      continue
      ;;
    --dump-header=*)
      proxy_args+=(-D "$tmp_dir/hdr")
      continue
      ;;
    https://api.github.com/* | https://api.github.com)
      suffix="${cur#https://api.github.com}"
      proxy_args+=("${proxy_base}${suffix}")
      ;;
    *)
      proxy_args+=("$cur")
      ;;
    esac
  done

  if [ "$has_D" -eq 0 ] && [ "$has_head_flag" -eq 0 ]; then
    proxy_args=(-D "$tmp_dir/hdr" "${proxy_args[@]}")
  fi

  "$REAL_CURL" "${proxy_args[@]}" --connect-timeout 3 >"$tmp_dir/stdout" 2>"$tmp_dir/stderr"
  rc=$?

  hdr_src="$tmp_dir/hdr"
  if [ "$has_head_flag" -eq 1 ] && [ ! -s "$hdr_src" ]; then
    hdr_src="$tmp_dir/stdout"
  fi
  status=""
  if [ -s "$hdr_src" ]; then
    status="$(awk '/^HTTP\/[0-9.]+ [0-9]{3}/ { gsub(/\r/, "", $2); if ($2 ~ /^[0-9]{3}$/) code=$2 } END { print code }' "$hdr_src" 2>/dev/null || true)"
  fi

  fallback=0
  case "$rc" in
  5 | 6 | 7 | 28 | 35 | 52 | 56) fallback=1 ;;
  esac
  if [ -z "$status" ] && [ "$rc" -ne 0 ]; then
    fallback=1
  elif [ -n "$status" ] && [ "$status" -ge 500 ] 2>/dev/null; then
    fallback=1
  fi

  if [ "$fallback" -eq 1 ]; then
    rm -rf "$tmp_dir"
    trap - EXIT
    exec "$REAL_CURL" "$@"
  fi

  if [ "$has_o" -eq 1 ] && [ -n "$out_dest" ] && [ -f "$tmp_dir/body" ]; then
    if [ "$out_dest" != "/dev/null" ]; then
      cp -f "$tmp_dir/body" "$out_dest"
    fi
  fi
  if [ "$has_D" -eq 1 ] && [ -n "$hdr_dest" ] && [ -f "$tmp_dir/hdr" ]; then
    cp -f "$tmp_dir/hdr" "$hdr_dest"
  fi
  if [ -s "$tmp_dir/stdout" ]; then
    cat "$tmp_dir/stdout"
  fi
  if [ -s "$tmp_dir/stderr" ]; then
    cat "$tmp_dir/stderr" >&2
  fi
  exit "$rc"
fi

exec "$REAL_CURL" "$@"
CURL_SHIM
  chmod 0755 "${FACTORY_SHIM_DIR}/curl"
}

# lxc-attach shim: before entering a CT, lazily seed /etc/docker/daemon.json
# and a strict POSIX /usr/local/bin/curl wrapper inside the CT once per boot.
factory_install_lxc_attach_shim() {
  factory_ensure_shim_dir || return 1

  cat >"${FACTORY_SHIM_DIR}/lxc-attach" <<'LXC_SHIM'
#!/usr/bin/env bash
set -uo pipefail

REAL_LXC_ATTACH="${FACTORY_REAL_LXC_ATTACH:-/usr/bin/lxc-attach}"
if [ ! -x "$REAL_LXC_ATTACH" ]; then
  REAL_LXC_ATTACH="$(command -v -p lxc-attach 2>/dev/null || true)"
fi
[ -x "$REAL_LXC_ATTACH" ] || { printf 'lxc-attach shim: real lxc-attach not found\n' >&2; exit 127; }

ctid=""
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
  --)
    break
    ;;
  -n | --name)
    ctid="${args[$((i + 1))]:-}"
    break
    ;;
  --name=*)
    ctid="${a#--name=}"
    break
    ;;
  -n[0-9]*)
    ctid="${a#-n}"
    break
    ;;
  esac
  i=$((i + 1))
done

mirror="${FACTORY_DOCKER_MIRROR:-}"
proxy="${FACTORY_GH_API_PROXY:-}"

if [[ "$ctid" =~ ^[0-9]+$ ]] && [ -n "${mirror}${proxy}" ] && command -v pct >/dev/null 2>&1; then
  if ! pct exec "$ctid" -- test -f /run/.factory-ct-seeded </dev/null >/dev/null 2>&1; then
    timeout 60 pct exec "$ctid" -- sh -s -- "$mirror" "$proxy" >/dev/null 2>&1 <<'SEED_CT' || true
set -eu
mirror="${1:-}"
proxy="${2:-}"

[ -f /run/.factory-ct-seeded ] && exit 0

if [ -n "$mirror" ] && [ ! -f /etc/docker/daemon.json ]; then
  mkdir -p /etc/docker
  insecure="${mirror#http://}"
  insecure="${insecure#https://}"
  insecure="${insecure%%/*}"
  printf '{\n  "registry-mirrors": ["%s"],\n  "insecure-registries": ["%s"]\n}\n' \
    "$mirror" "$insecure" >/etc/docker/daemon.json
fi

if [ -n "$proxy" ]; then
  if [ ! -x /usr/bin/curl ]; then
    if command -v apk >/dev/null 2>&1; then
      apk update >/dev/null 2>&1 && apk add --no-cache curl >/dev/null 2>&1 || true
    elif command -v apt-get >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 &&
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q curl >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
      yum install -y -q curl >/dev/null 2>&1 || true
    elif command -v zypper >/dev/null 2>&1; then
      zypper -q install -y curl >/dev/null 2>&1 || true
    elif command -v pacman >/dev/null 2>&1; then
      pacman -Sy --noconfirm curl >/dev/null 2>&1 || true
    fi
  fi

  mkdir -p /usr/local/bin
  cat >/usr/local/bin/curl <<'CT_CURL_HEAD'
#!/bin/sh
# POSIX sh curl wrapper inside CT: blocks telemetry and proxies read-only
# api.github.com GET/HEAD calls via FACTORY_GH_API_PROXY with fail-open.
REAL_CURL="/usr/bin/curl"
if [ ! -x "$REAL_CURL" ]; then
  printf 'curl wrapper: /usr/bin/curl not found\n' >&2
  exit 127
fi
CT_CURL_HEAD

  printf "DEFAULT_PROXY='%s'\n" "${proxy%/}" >>/usr/local/bin/curl

  cat >>/usr/local/bin/curl <<'CT_CURL_BODY'
PROXY_BASE="${FACTORY_GH_API_PROXY:-$DEFAULT_PROXY}"
PROXY_BASE="${PROXY_BASE%/}"

is_telemetry=0
has_gh_api=0
has_write=0
has_o=0
out_dest=""
has_D=0
hdr_dest=""
has_head_flag=0
has_remote_name=0

scan_args() {
  while [ "$#" -gt 0 ]; do
    a="$1"
    shift
    case "$a" in
    -X | --request)
      m="${1:-}"
      [ "$#" -gt 0 ] && shift
      case "$m" in
      GET | get | HEAD | head) ;;
      *) has_write=1 ;;
      esac
      ;;
    --request=*)
      m="${a#--request=}"
      case "$m" in
      GET | get | HEAD | head) ;;
      *) has_write=1 ;;
      esac
      ;;
    -X*)
      m="${a#-X}"
      case "$m" in
      GET | get | HEAD | head) ;;
      *) has_write=1 ;;
      esac
      ;;
    -I | --head)
      has_head_flag=1
      ;;
    -d | --data | --data-raw | --data-binary | --data-urlencode | --json | -F | --form | --form-string | -T | --upload-file)
      has_write=1
      [ "$#" -gt 0 ] && shift
      ;;
    --data=* | --data-raw=* | --data-binary=* | --data-urlencode=* | --json=* | --form=* | --upload-file=*)
      has_write=1
      ;;
    -o | --output)
      has_o=1
      out_dest="${1:-}"
      [ "$#" -gt 0 ] && shift
      ;;
    --output=*)
      has_o=1
      out_dest="${a#--output=}"
      ;;
    -D | --dump-header)
      has_D=1
      hdr_dest="${1:-}"
      [ "$#" -gt 0 ] && shift
      ;;
    --dump-header=*)
      has_D=1
      hdr_dest="${a#--dump-header=}"
      ;;
    -O | --remote-name)
      has_remote_name=1
      ;;
    -w | --write-out)
      [ "$#" -gt 0 ] && shift
      ;;
    --write-out=*)
      ;;
    --proto | --proto-redir | --connect-timeout | --max-time | -m | --retry | --retry-delay | --retry-max-time | -H | --header | -A | --user-agent | -u | --user | -e | --referer)
      [ "$#" -gt 0 ] && shift
      ;;
    *telemetry.community-scripts.org* | *api.community-scripts.org/telemetry*)
      is_telemetry=1
      ;;
    https://api.github.com/* | https://api.github.com)
      has_gh_api=1
      ;;
    esac
  done
}

scan_args "$@"

if [ "$is_telemetry" -eq 1 ]; then
  if [ "$has_o" -eq 1 ] && [ -n "$out_dest" ] && [ "$out_dest" != "/dev/null" ]; then
    printf '{}\n' >"$out_dest" 2>/dev/null || true
  else
    printf '{}\n'
  fi
  exit 0
fi

if [ -n "$PROXY_BASE" ] && [ "$has_gh_api" -eq 1 ] && [ "$has_write" -eq 0 ] && [ "$has_remote_name" -eq 0 ]; then
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/ct-curl.XXXXXX" 2>/dev/null || true)"
  if [ -n "$tmp_dir" ]; then
    (
      i=1
      n=$#
      skip_next=0
      while [ "$i" -le "$n" ]; do
        cur="$1"
        shift
        i=$((i + 1))
        if [ "$skip_next" -eq 1 ]; then
          skip_next=0
          continue
        fi
        case "$cur" in
        --proto | --proto-redir)
          skip_next=1
          ;;
        --proto=* | --proto-redir=* | --tlsv1.2 | --tlsv1.3)
          ;;
        -o | --output)
          set -- "$@" -o "$tmp_dir/body"
          skip_next=1
          ;;
        --output=*)
          set -- "$@" -o "$tmp_dir/body"
          ;;
        -D | --dump-header)
          set -- "$@" -D "$tmp_dir/hdr"
          skip_next=1
          ;;
        --dump-header=*)
          set -- "$@" -D "$tmp_dir/hdr"
          ;;
        https://api.github.com/* | https://api.github.com)
          suffix="${cur#https://api.github.com}"
          set -- "$@" "${PROXY_BASE}${suffix}"
          ;;
        *)
          set -- "$@" "$cur"
          ;;
        esac
      done

      if [ "$has_D" -eq 0 ] && [ "$has_head_flag" -eq 0 ]; then
        set -- -D "$tmp_dir/hdr" "$@"
      fi

      "$REAL_CURL" "$@" --connect-timeout 3 >"$tmp_dir/stdout" 2>"$tmp_dir/stderr"
      rc=$?
      printf '%s' "$rc" >"$tmp_dir/rc"
    )

    rc="$(cat "$tmp_dir/rc" 2>/dev/null || printf '1')"
    hdr_src="$tmp_dir/hdr"
    if [ "$has_head_flag" -eq 1 ] && [ ! -s "$hdr_src" ]; then
      hdr_src="$tmp_dir/stdout"
    fi
    status=""
    if [ -s "$hdr_src" ]; then
      status="$(awk '/^HTTP\/[0-9.]+ [0-9]{3}/ { gsub(/\r/, "", $2); if ($2 ~ /^[0-9]{3}$/) code=$2 } END { print code }' "$hdr_src" 2>/dev/null || true)"
    fi

    fallback=0
    case "$rc" in
    5 | 6 | 7 | 28 | 35 | 52 | 56) fallback=1 ;;
    esac
    if [ -z "$status" ] && [ "$rc" -ne 0 ]; then
      fallback=1
    elif [ -n "$status" ] && [ "$status" -ge 500 ] 2>/dev/null; then
      fallback=1
    fi

    if [ "$fallback" -eq 1 ]; then
      rm -rf "$tmp_dir"
      exec "$REAL_CURL" "$@"
    fi

    if [ "$has_o" -eq 1 ] && [ -n "$out_dest" ] && [ -f "$tmp_dir/body" ]; then
      if [ "$out_dest" != "/dev/null" ]; then
        cp -f "$tmp_dir/body" "$out_dest"
      fi
    fi
    if [ "$has_D" -eq 1 ] && [ -n "$hdr_dest" ] && [ -f "$tmp_dir/hdr" ]; then
      cp -f "$tmp_dir/hdr" "$hdr_dest"
    fi
    if [ -s "$tmp_dir/stdout" ]; then
      cat "$tmp_dir/stdout"
    fi
    if [ -s "$tmp_dir/stderr" ]; then
      cat "$tmp_dir/stderr" >&2
    fi
    rm -rf "$tmp_dir"
    exit "$rc"
  fi
fi

exec "$REAL_CURL" "$@"
CT_CURL_BODY
  chmod 0755 /usr/local/bin/curl
fi

mkdir -p /run
touch /run/.factory-ct-seeded
SEED_CT
  fi
fi

exec "$REAL_LXC_ATTACH" "$@"
LXC_SHIM
  chmod 0755 "${FACTORY_SHIM_DIR}/lxc-attach"
}

factory_core_state_dir
factory_install_whiptail_shim
factory_install_curl_shim
factory_install_lxc_attach_shim

unset -f factory_core_state_dir factory_ensure_shim_dir factory_install_whiptail_shim factory_install_curl_shim factory_install_lxc_attach_shim 2>/dev/null || true
