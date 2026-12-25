#!/usr/bin/env bash
# noninteractive_shim.sh — source this before running a community-scripts
# ct/*.sh on a Proxmox host to make installs/updates deterministic and
# non-interactive (prevents #1404 stdin/whiptail hangs).
#
# Exports the core unattended contract (DEBIAN_FRONTEND=noninteractive,
# var_unprivileged=1, var_verbose=yes, default var_* values, PHS_SILENT=1,
# mode=default), creates a non-blocking whiptail/dialog shim in a temp dir and
# prepends it to PATH, and seeds the core default.vars/diagnostics files with
# nested-PVE storage defaults so storage/telemetry dialogs never open.

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
export PHS_SILENT=1
export mode="${mode:-default}"
export MODE="${MODE:-default}"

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
EOF
  else
    # Ensure the storage keys exist (older generated files omit them) and
    # point at storages that exist on the nested test nodes.
    if ! grep -qE '^var_template_storage=' "$vars"; then
      printf 'var_template_storage=%s\n' "$var_template_storage" >>"$vars"
    fi
    if ! grep -qE '^var_container_storage=' "$vars"; then
      printf 'var_container_storage=%s\n' "$var_container_storage" >>"$vars"
    fi
  fi

  if [ ! -f "$dir/diagnostics" ]; then
    printf 'DIAGNOSTICS=no\n' >"$dir/diagnostics"
  fi
}

# Create the shim executable once per shell (FACTORY_SHIM_DIR can be reused and
# cleaned up by the caller; otherwise it is created under TMPDIR).
factory_install_whiptail_shim() {
  if [ -z "${FACTORY_SHIM_DIR:-}" ] || [ ! -x "${FACTORY_SHIM_DIR}/whiptail" ]; then
    FACTORY_SHIM_DIR="$(mktemp -d "${TMPDIR:-/tmp}/factory-shim.XXXXXX")" || return 1
    export FACTORY_SHIM_DIR
  fi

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
  # --inputbox text height width [default]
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
      # text height width list-height <tag> <item> [<tag> <item> ...]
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
  # Unknown/unsupported dialog mode: fail closed rather than block a terminal.
  exit 1
  ;;
esac
SHIM
  chmod 0755 "${FACTORY_SHIM_DIR}/whiptail"
  ln -sfn whiptail "${FACTORY_SHIM_DIR}/dialog"
  case ":${PATH}:" in
  *":${FACTORY_SHIM_DIR}:"*) ;;
  *) export PATH="${FACTORY_SHIM_DIR}:${PATH}" ;;
  esac
}

factory_core_state_dir
factory_install_whiptail_shim

unset -f factory_core_state_dir factory_install_whiptail_shim 2>/dev/null || true
