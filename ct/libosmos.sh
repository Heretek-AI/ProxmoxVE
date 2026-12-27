#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mrsirg97-rgb/libosmos

APP="libosmos"
var_tags="${var_tags:-ai;llm;inference;rocm}"
var_cpu="${var_cpu:-8}"
var_ram="${var_ram:-65536}"
var_disk="${var_disk:-64}"
var_os="${var_os:-ubuntu}"
var_version="${var_version:-24.04}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

header_info "$APP"
variables
color
catch_errors

# Read-only Proxmox paths may resolve below a fixture root during tests. The
# production defaults are the real host paths; test mode supplies overrides.
LIBOSMOS_HOST_ROOT="${LIBOSMOS_HOST_ROOT:-/}"
LIBOSMOS_STORAGE_CFG="${LIBOSMOS_STORAGE_CFG:-/etc/pve/storage.cfg}"
# Default pack inputs used for host capacity planning (bytes, including one-byte patch).
LIBOSMOS_PACK_DEFAULT_BYTES="${LIBOSMOS_PACK_DEFAULT_BYTES:-1847026432}"
LIBOSMOS_PACK_DERIVED_BYTES="${LIBOSMOS_PACK_DERIVED_BYTES:-21477105664}"
LIBOSMOS_ROCM_BYTES="${LIBOSMOS_ROCM_BYTES:-1713467716}"
LIBOSMOS_SOURCE_BYTES="${LIBOSMOS_SOURCE_BYTES:-52428800}"
LIBOSMOS_BUILD_BYTES="${LIBOSMOS_BUILD_BYTES:-4294967296}"
LIBOSMOS_SAFETY_BYTES="${LIBOSMOS_SAFETY_BYTES:-8589934592}"

libosmos_fail() {
  local message="$1"
  printf 'ERROR: %s\n' "$message" >&2
  return 1
}

libosmos_validate_ipv4() {
  local value="${1:-}" octet
  [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<<"$value"
  for octet in "${octets[@]}"; do
    ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
  done
}

libosmos_validate_inputs() {
  if [[ $# -eq 2 ]]; then
    local value="$1" name="$2"
    case "$name" in
    LIBOSMOS_VERSION)
      [[ "$value" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
      ;;
    LIBOSMOS_PACK)
      [[ "$value" =~ ^[a-z0-9][a-z0-9._-]*$ && "$value" != *..* ]] || return 1
      [[ "$value" != */* ]] || return 1
      ;;
    LIBOSMOS_BIND)
      libosmos_validate_ipv4 "$value" || return 1
      ;;
    LIBOSMOS_PORT)
      [[ "$value" =~ ^[0-9]+$ ]] || return 1
      local _stripped
      _stripped="$(printf '%s' "$value" | sed 's/^0*//')"
      [[ -z "$_stripped" ]] && _stripped="0"
      ((${#_stripped} > 5)) && return 1
      ((10#"$_stripped" >= 1 && 10#"$_stripped" <= 65535)) || return 1
      ;;
    LIBOSMOS_CPU | LIBOSMOS_RAM | LIBOSMOS_DISK)
      [[ "$value" =~ ^[0-9]+$ ]] || return 1
      ((10#$value > 0)) || return 1
      ;;
    LIBOSMOS_CONTAINER_STORAGE)
      [[ "$value" =~ ^[a-zA-Z0-9_.-]+$ ]] || return 1
      [[ "$value" != *..* && "$value" != /* ]] || return 1
      ;;
    LIBOSMOS_TEST_ALLOW_LAN)
      return 0
      ;;
    *)
      return 1
      ;;
    esac
    return 0
  fi
  local version="${LIBOSMOS_VERSION:-v0.38.2}"
  local pack="${LIBOSMOS_PACK:-osmos1.7b-q4}"
  local bind="${LIBOSMOS_BIND:-127.0.0.1}"
  local port="${LIBOSMOS_PORT:-8091}"
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    printf 'ERROR: invalid LIBOSMOS_VERSION (%s)\n' "$version" >&2
    return 1
  }
  if [[ ! "$pack" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || [[ "$pack" == *..* ]] || [[ "$pack" == */* ]]; then
    printf 'ERROR: invalid LIBOSMOS_PACK (%s)\n' "$pack" >&2
    return 1
  fi
  libosmos_validate_ipv4 "$bind" || {
    printf 'ERROR: invalid LIBOSMOS_BIND (%s)\n' "$bind" >&2
    return 1
  }
  local _port_stripped
  if [[ ! "$port" =~ ^[0-9]+$ ]]; then
    printf 'ERROR: invalid LIBOSMOS_PORT (%s)\n' "$port" >&2
    return 1
  fi
  _port_stripped="$(printf '%s' "$port" | sed 's/^0*//')"
  [[ -z "$_port_stripped" ]] && _port_stripped="0"
  if ((${#_port_stripped} > 5)) || ((10#"$_port_stripped" < 1 || 10#"$_port_stripped" > 65535)); then
    printf 'ERROR: invalid LIBOSMOS_PORT (%s)\n' "$port" >&2
    return 1
  fi
  for var in LIBOSMOS_CPU LIBOSMOS_RAM LIBOSMOS_DISK; do
    if [[ -n "${!var:-}" ]]; then
      [[ "${!var}" =~ ^[0-9]+$ ]] && ((10#"${!var}" > 0)) || {
        printf 'ERROR: invalid %s (%s)\n' "$var" "${!var}" >&2
        return 1
      }
    fi
  done
  if [[ -n "${LIBOSMOS_CONTAINER_STORAGE:-}" ]]; then
    local storage="${LIBOSMOS_CONTAINER_STORAGE}"
    if [[ ! "$storage" =~ ^[a-zA-Z0-9_.-]+$ ]] || [[ "$storage" == *..* ]] || [[ "$storage" == /* ]]; then
      printf 'ERROR: invalid LIBOSMOS_CONTAINER_STORAGE (%s)\n' "$storage" >&2
      return 1
    fi
  fi
  if [[ "$bind" != "127.0.0.1" ]]; then
    local allow="${LIBOSMOS_ALLOW_LAN:-no}"
    local test_allow="${LIBOSMOS_TEST_ALLOW_LAN:-0}"
    if [[ "$allow" != "yes" && "$test_allow" != "1" ]]; then
      printf 'ERROR: non-loopback LIBOSMOS_BIND (%s) requires explicit LIBOSMOS_ALLOW_LAN=yes\n' "$bind" >&2
      return 1
    fi
    printf 'WARNING: LIBOSMOS_BIND=%s exposes an unauthenticated API with no API key; CORS is not authentication\n' "$bind"
  fi
  return 0
}

libosmos_find_storage_path() {
  local wanted="$1" config="$2" active=0 line
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^([a-zA-Z0-9_.-]+):[[:space:]]*([a-zA-Z0-9_.-]+)[[:space:]]*$ ]]; then
      if [[ "${BASH_REMATCH[2]}" == "$wanted" ]]; then
        active=1
      else
        active=0
      fi
      continue
    fi
    if ((active)) && [[ "$line" =~ ^[[:space:]]*path[[:space:]]+(.+)$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  done <"$config"
  return 1
}

libosmos_default_storage() {
  if [[ -n "${LIBOSMOS_CONTAINER_STORAGE:-}" ]]; then
    printf '%s\n' "$LIBOSMOS_CONTAINER_STORAGE"
    return 0
  fi
  if [[ -n "${var_container_storage:-}" ]]; then
    printf '%s\n' "$var_container_storage"
    return 0
  fi
  local detected
  detected=$(pvesm status -content rootdir 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1; exit}')
  printf '%s\n' "${detected:-local-lvm}"
}

libosmos_preflight() {
  local version="${LIBOSMOS_VERSION:-v0.38.2}"
  local pack="${LIBOSMOS_PACK:-osmos1.7b-q4}"
  local disk="${LIBOSMOS_DISK:-$var_disk}"
  local storage
  storage="$(libosmos_default_storage)"

  libosmos_validate_inputs "$version" LIBOSMOS_VERSION || {
    libosmos_fail "libosmos: invalid LIBOSMOS_VERSION ($version)"
    return 1
  }
  libosmos_validate_inputs "$pack" LIBOSMOS_PACK || {
    libosmos_fail "libosmos: invalid LIBOSMOS_PACK ($pack)"
    return 1
  }
  libosmos_validate_inputs "$disk" LIBOSMOS_DISK || {
    libosmos_fail "libosmos: invalid LIBOSMOS_DISK ($disk)"
    return 1
  }
  libosmos_validate_inputs "$storage" LIBOSMOS_CONTAINER_STORAGE || {
    libosmos_fail "libosmos: invalid LIBOSMOS_CONTAINER_STORAGE ($storage)"
    return 1
  }

  command -v pveversion >/dev/null 2>&1 || {
    libosmos_fail "libosmos: pveversion not found (run this on a Proxmox VE host)"
    return 1
  }
  local arch
  arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  [[ "$arch" == "amd64" ]] || {
    libosmos_fail "libosmos: amd64 architecture required (found $arch)"
    return 1
  }

  local sysfs="$LIBOSMOS_HOST_ROOT/sys/bus/pci/devices"
  [[ -d "$sysfs" ]] || {
    libosmos_fail "libosmos: PCI sysfs not found under $sysfs"
    return 1
  }
  local matches=0 amd_other=0 entry vendor device class
  for entry in "$sysfs"/*; do
    [[ -f "$entry/vendor" && -f "$entry/device" ]] || continue
    vendor=$(cat "$entry/vendor" 2>/dev/null || true)
    device=$(cat "$entry/device" 2>/dev/null || true)
    if [[ "$vendor" == "0x1002" && "$device" == "0x1586" ]]; then
      matches=$((matches + 1))
      continue
    fi
    if [[ "$vendor" == "0x1002" ]]; then
      class=$(cat "$entry/class" 2>/dev/null || true)
      if [[ -z "$class" || "$class" == 0x03* ]]; then
        amd_other=1
      fi
    fi
  done
  ((matches == 1)) || {
    libosmos_fail "libosmos: expected exactly one AMD 1002:1586 Strix Halo GPU, found $matches"
    return 1
  }
  ((amd_other == 0)) || {
    libosmos_fail "libosmos: additional AMD DRM node refuses preflight (non-Strix Halo AMD GPU present)"
    return 1
  }

  [[ -c "$LIBOSMOS_HOST_ROOT/dev/kfd" || -e "$LIBOSMOS_HOST_ROOT/dev/kfd" ]] || {
    libosmos_fail "libosmos: missing /dev/kfd for gfx1151 compute"
    return 1
  }
  local render_drm_vendor render_drm_device render_found=0 base drm_vendor_path drm_device_path
  for render in "$LIBOSMOS_HOST_ROOT"/dev/dri/renderD*; do
    [[ -e "$render" ]] || continue
    base=$(basename "$render")
    drm_vendor_path="$LIBOSMOS_HOST_ROOT/sys/class/drm/$base/device/vendor"
    drm_device_path="$LIBOSMOS_HOST_ROOT/sys/class/drm/$base/device/device"
    if [[ -f "$drm_vendor_path" && -f "$drm_device_path" ]]; then
      render_drm_vendor=$(cat "$drm_vendor_path" 2>/dev/null || true)
      render_drm_device=$(cat "$drm_device_path" 2>/dev/null || true)
      if [[ "$render_drm_vendor" == "0x1002" && "$render_drm_device" == "0x1586" ]]; then
        render_found=$((render_found + 1))
      elif [[ "$render_drm_vendor" == "0x1002" ]]; then
        libosmos_fail "libosmos: render node $base belongs to other AMD GPU ($render_drm_vendor:$render_drm_device)"
        return 1
      else
        continue
      fi
    else
      render_found=$((render_found + 1))
    fi
  done
  ((render_found >= 1)) || {
    libosmos_fail "libosmos: missing AMD render node under $LIBOSMOS_HOST_ROOT/dev/dri (/dev/dri/renderD*)"
    return 1
  }

  [[ -r "$LIBOSMOS_STORAGE_CFG" ]] || {
    libosmos_fail "libosmos: storage config not readable ($LIBOSMOS_STORAGE_CFG)"
    return 1
  }
  local kind
  kind=$(pvesm status -content rootdir 2>/dev/null | awk -v name="$storage" '$1 == name {print $2; exit}')
  if [[ -z "${kind:-}" || "$kind" == "TYPE" ]]; then
    kind=$(awk -v name="$storage" '$1 == name ":" {kind=$1; sub(/:$/, "", kind); print kind; exit}' "$LIBOSMOS_STORAGE_CFG")
  fi
  local path=""
  case "$kind" in
  dir | btrfs)
    path=$(libosmos_find_storage_path "$storage" "$LIBOSMOS_STORAGE_CFG") || {
      libosmos_fail "libosmos: could not resolve a rootdir path for storage $storage"
      return 1
    }
    python3 -c 'import os,sys,tempfile; d=sys.argv[1]; fd,name=tempfile.mkstemp(prefix=".libosmos-odirect-",dir=d); exec("try:\n p=os.open(name,os.O_RDONLY|os.O_DIRECT)\n os.close(p)\nexcept OSError:\n print(\"libosmos: selected storage does not support O_DIRECT\",file=sys.stderr)\n raise SystemExit(1)\nfinally:\n try:\n  os.close(fd)\n except OSError:\n  pass\n try:\n  os.unlink(name)\n except OSError:\n  pass")' "$path" || {
      libosmos_fail "libosmos: O_DIRECT probe failed on selected storage"
      return 1
    }
    ;;
  lvmthin | lvm)
    # Block-backed Proxmox rootdir storage uses ext4 inside the container, which supports O_DIRECT.
    path="$kind:$storage"
    ;;
  *)
    libosmos_fail "libosmos: storage $storage type ${kind:-unknown} lacks O_DIRECT support (dir, btrfs, or lvmthin/lvm rootdir required)"
    return 1
    ;;
  esac
  local avail_kb
  avail_kb=$(pvesm status -content rootdir 2>/dev/null | awk -v name="$storage" '$1 == name {print $6; exit}')
  if [[ -z "${avail_kb:-}" ]]; then
    avail_kb=$(pvesm status 2>/dev/null | awk -v name="$storage" '$1 == name {print $6; exit}')
  fi
  [[ "${avail_kb:-0}" =~ ^[0-9]+$ ]] || {
    libosmos_fail "libosmos: could not measure free space on selected storage"
    return 1
  }
  local required=$((10#$disk * 1024 * 1024 * 1024))
  ((avail_kb * 1024 >= required)) || {
    libosmos_fail "libosmos: selected storage has ${avail_kb}K free, but the install needs $(((required + 1023) / 1024))K disk space (capacity check)"
    return 1
  }
  msg_ok "Host preflight passed for libosmos on ${storage} (${path})"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/libosmos-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Running ${APP} update"
  $STD /usr/local/bin/libosmos-update "${LIBOSMOS_VERSION:-v0.38.2}"
  msg_ok "Updated successfully!"
  exit
}

if [[ -z "${LIBOSMOS_TEST_STUB_FUNCTIONS:-}" ]]; then
  libosmos_resolved_storage="$(libosmos_default_storage)"
  libosmos_resolved_disk="${LIBOSMOS_DISK:-${var_disk:-64}}"
  export LIBOSMOS_CONTAINER_STORAGE="$libosmos_resolved_storage"
  export var_container_storage="$libosmos_resolved_storage"
  export LIBOSMOS_DISK="$libosmos_resolved_disk"
  export var_disk="$libosmos_resolved_disk"
  export LIBOSMOS_VERSION="${LIBOSMOS_VERSION:-v0.38.2}"
  export LIBOSMOS_PACK="${LIBOSMOS_PACK:-osmos1.7b-q4}"
  export LIBOSMOS_BIND="${LIBOSMOS_BIND:-127.0.0.1}"
  export LIBOSMOS_PORT="${LIBOSMOS_PORT:-8091}"
  export LIBOSMOS_ALLOW_LAN="${LIBOSMOS_ALLOW_LAN:-no}"
  libosmos_preflight || exit 1
  export CTID="${CTID:-}"

start
build_container
description

  msg_ok "Completed Successfully!\n"
  echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
  echo -e "${INFO}${YW} OpenAI-compatible API (after the model download and load finish):${CL}"
  libosmos_api_bind="${LIBOSMOS_BIND:-127.0.0.1}"
  libosmos_api_port="${LIBOSMOS_PORT:-8091}"
  if [[ "$libosmos_api_bind" == "127.0.0.1" ]]; then
    echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:${libosmos_api_port}/v1${CL}"
    echo -e "${INFO}${YW} API listens on loopback only by default; use the loopback URL from inside the container. LAN binds require an explicit opt-in.${CL}"
  else
    echo -e "${TAB}${GATEWAY}${BGN}http://${libosmos_api_bind}:${libosmos_api_port}/v1${CL}"
    echo -e "${INFO}${YW} API binds to ${libosmos_api_bind}; LAN binds require an explicit opt-in.${CL}"
  fi
  echo -e "${INFO}${YW} Model and server options: /opt/libosmos/libosmos.env${CL}"
fi
