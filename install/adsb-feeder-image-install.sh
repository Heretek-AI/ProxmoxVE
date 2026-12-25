#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dirkhh/adsb-feeder-image

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ADS-B Feeder Image settings. All values can be preset for unattended
# installs.
#   ADSB_FEEDER_IMAGE_VERSION  Upstream release tag or "latest" (default:
#                              var_adsb_feeder_image_version from the ct
#                              script, else latest from dirkhh/adsb-feeder-image)
#   ADSB_FEEDER_IMAGE_HOST     Service bind address written to the mode-0600
#                              env file (default: var_adsb_feeder_image_host
#                              from the ct script, else 127.0.0.1. Set 0.0.0.0
#                              or a LAN address only behind a TLS reverse
#                              proxy: the Flask setup UI speaks plain HTTP)
#   ADSB_FEEDER_IMAGE_PORT     Service bind port (default: var_adsb_feeder_image_port
#                              from the ct script, else 18103; upstream app
#                              mode hardcodes 1099)
# Installs dirkhh/adsb-feeder-image directly from upstream GitHub releases:
# the Debian app-install tree (Flask setup/management UI plus orchestration
# scripts and compose templates) runs inside a Python 3.12 virtualenv under
# /opt/adsb-feeder-image/venv provisioned via setup_uv. Docker Engine and
# the Compose plugin are provisioned with setup_docker for upstream's
# ghcr.io feeder containers. The runtime base is pinned to /opt/adsb because
# upstream helper scripts and compose templates hardcode it. Existing
# /opt/adsb/config/.env and /opt/adsb-feeder-image/adsb-feeder-image.env
# files are preserved across reinstalls and updates.
ADSB_FEEDER_IMAGE_VERSION="${ADSB_FEEDER_IMAGE_VERSION:-${var_adsb_feeder_image_version:-latest}}"
ADSB_FEEDER_IMAGE_HOST="${ADSB_FEEDER_IMAGE_HOST:-${var_adsb_feeder_image_host:-127.0.0.1}}"
ADSB_FEEDER_IMAGE_PORT="${ADSB_FEEDER_IMAGE_PORT:-${var_adsb_feeder_image_port:-18103}}"
ADSB_FEEDER_IMAGE_DIR="/opt/adsb-feeder-image"
ADSB_FEEDER_IMAGE_SRC_DIR="${ADSB_FEEDER_IMAGE_DIR}/src"
ADSB_FEEDER_IMAGE_VENV="${ADSB_FEEDER_IMAGE_DIR}/venv"
ADSB_FEEDER_IMAGE_ENV_FILE="${ADSB_FEEDER_IMAGE_DIR}/adsb-feeder-image.env"
ADSB_FEEDER_IMAGE_SAMPLE="${ADSB_FEEDER_IMAGE_DIR}/env.sample"
ADSB_FEEDER_IMAGE_SYNC="${ADSB_FEEDER_IMAGE_DIR}/adsb-feeder-image-sync.py"
ADSB_FEEDER_IMAGE_BASE="/opt/adsb"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file or the service unit.
adsb_feeder_image_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

adsb_feeder_image_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

adsb_feeder_image_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != *".."* ]] || return 1
  [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]
}

if ! adsb_feeder_image_port_valid ADSB_FEEDER_IMAGE_PORT "$ADSB_FEEDER_IMAGE_PORT"; then
  exit 1
fi
if ! adsb_feeder_image_host_valid "$ADSB_FEEDER_IMAGE_HOST"; then
  msg_error "Invalid ADSB_FEEDER_IMAGE_HOST value: $ADSB_FEEDER_IMAGE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! adsb_feeder_image_version_valid "$ADSB_FEEDER_IMAGE_VERSION"; then
  msg_error "Invalid ADSB_FEEDER_IMAGE_VERSION value: $ADSB_FEEDER_IMAGE_VERSION (expected latest or a release tag such as v3.0.16)"
  exit 1
fi

# Read one KEY from the per-service env file without printing values.
# Callers pass only the fixed ADSB_FEEDER_IMAGE_* key names below.
adsb_feeder_image_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ADSB_FEEDER_IMAGE_ENV_FILE" 2>/dev/null | tail -n 1
}

adsb_feeder_image_env_host() {
  local host=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    host="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$ADSB_FEEDER_IMAGE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

adsb_feeder_image_env_port() {
  local port=""
  if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
    port="$(adsb_feeder_image_env_value ADSB_FEEDER_IMAGE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ADSB_FEEDER_IMAGE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ADSB_FEEDER_IMAGE_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
adsb_feeder_image_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream liveness route. In upstream
# (adsb-setup/app.py route "running") GET /running answers HTTP 200 with
# plain body OK once the Flask setup UI is serving; with web auth enabled
# it redirects to /login (302), so a 302 also proves the UI is up.
adsb_feeder_image_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  if [[ "$code" == "302" ]]; then
    return 0
  fi
  [[ "$code" == "200" && "$body" == "OK" ]]
}

adsb_feeder_image_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(adsb_feeder_image_probe_host "$(adsb_feeder_image_env_host)")"
  port="$(adsb_feeder_image_env_port)"
  probe_url="http://${probe_host}:${port}/running"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if adsb_feeder_image_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3 \
  usbutils
msg_ok "Installed Dependencies"

# Docker Engine + Compose plugin are required by upstream's setup UI to pull
# and orchestrate the ghcr.io feeder containers (the containers themselves
# are NOT bundled; only the setup app/stack is installed natively).
msg_info "Installing Docker"
setup_docker
msg_ok "Installed Docker"

msg_info "Installing CPython 3.12 and Python dependencies via uv"
PYTHON_VERSION="3.12" setup_uv
adsb_feeder_image_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$adsb_feeder_image_python_bin" || ! -x "$adsb_feeder_image_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${adsb_feeder_image_python_bin:-empty})."
  exit 1
fi
ln -sf "$adsb_feeder_image_python_bin" /usr/local/bin/python3.12
unset adsb_feeder_image_python_bin
adsb_feeder_image_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$adsb_feeder_image_python_minor" != "3.12" ]]; then
  msg_error "ADS-B Feeder Image requires CPython 3.12.x (found: ${adsb_feeder_image_python_minor:-none})."
  exit 1
fi
unset adsb_feeder_image_python_minor

install -d -m 0755 "$ADSB_FEEDER_IMAGE_DIR"
$STD uv venv --python /usr/local/bin/python3.12 --clear "$ADSB_FEEDER_IMAGE_VENV"
$STD uv pip install --python "${ADSB_FEEDER_IMAGE_VENV}/bin/python" \
  "Flask>=3.1,<4" \
  "requests>=2.32,<3" \
  "cryptography>=44"
msg_ok "Installed CPython 3.12 and Python runtime"

adsb_feeder_image_release_tag="latest"
if [[ "$ADSB_FEEDER_IMAGE_VERSION" != "latest" ]]; then
  adsb_feeder_image_release_tag="v${ADSB_FEEDER_IMAGE_VERSION#v}"
fi
fetch_and_deploy_gh_release "adsb-feeder-image" "dirkhh/adsb-feeder-image" "tarball" "$adsb_feeder_image_release_tag" "$ADSB_FEEDER_IMAGE_SRC_DIR"
unset adsb_feeder_image_release_tag

adsb_feeder_image_resolved_version="$(cat "${HOME:-/root}/.adsb-feeder-image" 2>/dev/null || true)"
if [[ -z "$adsb_feeder_image_resolved_version" ]]; then
  adsb_feeder_image_resolved_version="${ADSB_FEEDER_IMAGE_VERSION#v}"
fi

adsb_feeder_image_app_src="${ADSB_FEEDER_IMAGE_SRC_DIR}/src/modules/adsb-feeder/filesystem/root/opt/adsb"
if [[ ! -f "${adsb_feeder_image_app_src}/adsb-setup/app.py" ]]; then
  msg_error "Upstream adsb-setup tree missing under ${adsb_feeder_image_app_src}."
  exit 1
fi

msg_info "Patching Flask bind and writing native sync/launcher helpers"
"${ADSB_FEEDER_IMAGE_VENV}/bin/python" - "${adsb_feeder_image_app_src}/adsb-setup/app.py" <<'PY'
import sys
from pathlib import Path

app_py = Path(sys.argv[1])
text = app_py.read_text(encoding="utf-8")
old_host = 'host="0.0.0.0",'
new_host = 'host=os.environ.get("ADSBIM_HOST", "127.0.0.1"),'
old_port = 'port=self._d.env_by_tags("webport").valueint,'
new_port = 'port=int(os.environ.get("ADSBIM_PORT") or self._d.env_by_tags("webport").valueint),'
if new_host not in text:
    if old_host not in text:
        raise RuntimeError("unexpected upstream app.py Flask bind shape")
    text = text.replace(old_host, new_host, 1)
if new_port not in text:
    if old_port not in text:
        raise RuntimeError("unexpected upstream app.py Flask bind shape")
    text = text.replace(old_port, new_port, 1)
app_py.write_text(text, encoding="utf-8")
PY

if [[ ! -s "${adsb_feeder_image_app_src}/docker.image.versions" ]]; then
  msg_error "Upstream docker.image.versions missing under ${adsb_feeder_image_app_src}."
  exit 1
fi
{
  cat <<'EOF'
# ADS-B Feeder Image setup app environment seed (mode 0600 once copied).
# Apply edits with: systemctl restart adsb-feeder-image
EOF
  cat "${adsb_feeder_image_app_src}/docker.image.versions"
  printf '\n_ADSBIM_BASE_VERSION=%s\n' "$adsb_feeder_image_resolved_version"
  printf '_ADSBIM_CONTAINER_VERSION=%s\n' "$adsb_feeder_image_resolved_version"
  printf 'AF_WEBPORT=%s\n' "$ADSB_FEEDER_IMAGE_PORT"
  printf 'AF_APP_INIT_DONE=True\n'
} >"$ADSB_FEEDER_IMAGE_SAMPLE"
chmod 0644 "$ADSB_FEEDER_IMAGE_SAMPLE"

cat <<'SYNC' >"$ADSB_FEEDER_IMAGE_SYNC"
#!/usr/bin/env python3
"""Sync the upstream ADS-B Feeder Image app tree into its runtime base."""

import argparse
import os
import shutil
from pathlib import Path

PRESERVED_TOP = {"config", "state", "logs", "data", "rb"}
PRESERVED_FILES = {
    "adsb.im.hotspot_disabled",
    "adsb.im.passwd.and.keys",
    "adsb.im.previous-version",
    "adsb.im.secure_image",
    "adsb.im.version",
    "app.adsb.feeder.image",
    "feeder-image.name",
    "finish-update.done",
    "verbose",
}
PRESERVED_NESTED = {
    "extras/adsb-temperature.default",
    "hfdlobserver/compose/settings.yaml",
    "hfdlobserver/compose/settings.yaml.bak",
    "radiosonde/station.cfg",
    "radiosonde/station.cfg.bak",
}
ENV_KEYS = (
    ("AF_WEBPORT", "port"),
    ("AF_APP_INIT_DONE", "True"),
    ("_ADSBIM_BASE_VERSION", "version"),
    ("_ADSBIM_CONTAINER_VERSION", "version"),
)


def copy_entry(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_symlink() or dst.exists():
        if dst.is_dir() and not dst.is_symlink():
            shutil.rmtree(dst)
        else:
            dst.unlink()
    if src.is_symlink():
        os.symlink(os.readlink(src), dst)
    else:
        shutil.copy2(src, dst)


def sync_tree(source: Path, dest: Path) -> None:
    for root, dirs, files in os.walk(source):
        rel_root = Path(root).relative_to(source)
        if rel_root == Path("."):
            dirs[:] = [d for d in dirs if d not in PRESERVED_TOP]
        dirs[:] = [d for d in dirs if d != "__pycache__"]
        for name in files:
            rel = rel_root / name if rel_root != Path(".") else Path(name)
            rel_str = rel.as_posix()
            if len(rel.parts) == 1 and rel_str in PRESERVED_FILES:
                continue
            if rel_str in PRESERVED_NESTED and (dest / rel).exists():
                continue
            if len(rel.parts) == 1 and name.endswith(".yml"):
                target = dest / "config" / name
                if not target.exists():
                    copy_entry(Path(root) / name, target)
                continue
            copy_entry(Path(root) / name, dest / rel)


def seed_env(dest: Path, sample: str, version: str, port: str) -> None:
    env_path = dest / "config" / ".env"
    if env_path.exists():
        return
    values = {}
    if sample and Path(sample).is_file():
        for raw in Path(sample).read_text(encoding="utf-8").splitlines():
            if "=" in raw and not raw.lstrip().startswith("#"):
                key, value = raw.split("=", 1)
                values[key.strip()] = value.strip()
    for key, value in (
        ("AF_WEBPORT", port),
        ("AF_APP_INIT_DONE", "True"),
        ("_ADSBIM_BASE_VERSION", version),
        ("_ADSBIM_CONTAINER_VERSION", version),
    ):
        if key in ("_ADSBIM_BASE_VERSION", "_ADSBIM_CONTAINER_VERSION"):
            values[key] = value
        elif key == "AF_APP_INIT_DONE":
            values.setdefault(key, value)
        else:
            values[key] = value
    if not values:
        raise RuntimeError("adsb-feeder-image-sync: env seed sample missing")
    lines = []
    emitted = set()
    if sample and Path(sample).is_file():
        for raw in Path(sample).read_text(encoding="utf-8").splitlines():
            if "=" in raw and not raw.lstrip().startswith("#"):
                key = raw.split("=", 1)[0].strip()
                if key in values:
                    if key in emitted:
                        continue
                    emitted.add(key)
                    lines.append(f"{key}={values[key]}")
                    continue
            lines.append(raw)
    else:
        versions = dest / "docker.image.versions"
        if versions.is_file():
            lines.extend(versions.read_text(encoding="utf-8").splitlines())
    for key, _value in ENV_KEYS:
        if key not in emitted:
            lines.append(f"{key}={values.get(key, '')}")
    tmp = env_path.with_name(".env.tmp")
    tmp.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, env_path)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True)
    parser.add_argument("--dest", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--port", required=True)
    parser.add_argument("--env-sample", default="")
    args = parser.parse_args()

    source = Path(args.source).resolve()
    dest = Path(args.dest).resolve()
    if not (source / "adsb-setup" / "app.py").is_file():
        raise RuntimeError(f"adsb-feeder-image-sync: source missing app tree: {source}")
    if dest == Path(dest.anchor) or dest == source or source in dest.parents:
        raise RuntimeError(f"adsb-feeder-image-sync: refusing unsafe dest: {dest}")
    dest.mkdir(parents=True, exist_ok=True)
    dest.chmod(0o755)
    config_dir = dest / "config"
    if not config_dir.exists():
        config_dir.mkdir(parents=True)
        config_dir.chmod(0o700)
    for name in ("state", "logs", "data", "rb"):
        (dest / name).mkdir(parents=True, exist_ok=True)
    sync_tree(source, dest)
    (dest / "adsb.im.version").write_text(f"{args.version}\n", encoding="utf-8")
    if not (dest / "adsb.im.previous-version").exists():
        (dest / "adsb.im.previous-version").write_text("app-install\n", encoding="utf-8")
    if not (dest / "feeder-image.name").exists():
        (dest / "feeder-image.name").write_text(
            "ADS-B Feeder app running on Debian GNU/Linux\n", encoding="utf-8"
        )
    (dest / "app.adsb.feeder.image").touch()
    seed_env(dest, args.env_sample, args.version, args.port)
    env_path = dest / "config" / ".env"
    if env_path.exists():
        env_path.chmod(0o600)
    return 0


if __name__ == "__main__":
    if main() != 0:
        raise RuntimeError("adsb-feeder-image-sync failed")
SYNC
chmod 0755 "$ADSB_FEEDER_IMAGE_SYNC"

cat <<'LAUNCHER' >/usr/local/bin/adsb-feeder-image
#!/usr/bin/env bash
set -euo pipefail

ADSB_FEEDER_IMAGE_DIR="/opt/adsb-feeder-image"
ADSB_FEEDER_IMAGE_PYTHON="${ADSB_FEEDER_IMAGE_DIR}/venv/bin/python"
ADSB_FEEDER_IMAGE_APP_ROOT="${ADSB_FEEDER_IMAGE_DIR}/src/src/modules/adsb-feeder/filesystem/root/opt/adsb"
ADSB_FEEDER_IMAGE_SYNC="${ADSB_FEEDER_IMAGE_DIR}/adsb-feeder-image-sync.py"
ADSB_FEEDER_IMAGE_SAMPLE="${ADSB_FEEDER_IMAGE_DIR}/env.sample"
ADSB_FEEDER_IMAGE_VERSION_FILE="/root/.adsb-feeder-image"
ADSB_FEEDER_IMAGE_PORT_DEFAULT=18103
ADSB_FEEDER_IMAGE_HOST_DEFAULT=127.0.0.1

usage() {
  cat <<'USAGE'
Usage: adsb-feeder-image [--version|--help|--check|--prepare]

  (no options)  sync the app tree and start the ADS-B/SDR Feeder setup web UI
  --version     print the installed upstream version
  --help        show this help
  --check       verify the Python runtime/imports only
  --prepare     sync the app tree and seed the runtime base, then exit

Environment:
  ADSB_FEEDER_IMAGE_HOST   Bind address (default 127.0.0.1)
  ADSB_FEEDER_IMAGE_PORT   Bind port (default 18103)
  ADSB_FEEDER_IMAGE_BASE   Editable runtime base (default /opt/adsb)
USAGE
}

die() {
  printf 'adsb-feeder-image: %s\n' "$*" >&2
  exit 1
}

validate_port() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*) return 1 ;;
  *) ;;
  esac
  ((port >= 1 && port <= 65535))
}

validate_host() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  [[ "$host" =~ ^[A-Za-z0-9.:-]+$ ]]
}

current_version() {
  if [[ -s "$ADSB_FEEDER_IMAGE_VERSION_FILE" ]]; then
    tr -d '[:space:]' <"$ADSB_FEEDER_IMAGE_VERSION_FILE"
  else
    printf 'unknown\n'
  fi
}

MODE="serve"
while (($#)); do
  case "$1" in
  -h | --help)
    usage
    exit 0
    ;;
  --version)
    printf 'adsb-feeder-image %s (upstream dirkhh/adsb-feeder-image)\n' "$(current_version)"
    exit 0
    ;;
  --check)
    MODE="check"
    shift
    ;;
  --prepare)
    MODE="prepare"
    shift
    ;;
  *) die "unknown option: $1 (try --help)" ;;
  esac
done

[[ -x "$ADSB_FEEDER_IMAGE_PYTHON" ]] || die "python runtime not found: $ADSB_FEEDER_IMAGE_PYTHON"
[[ -f "$ADSB_FEEDER_IMAGE_APP_ROOT/adsb-setup/app.py" ]] || die "app tree missing under $ADSB_FEEDER_IMAGE_APP_ROOT"

if [[ "$MODE" == "check" ]]; then
  "$ADSB_FEEDER_IMAGE_PYTHON" - <<'PY'
import flask
import requests
import cryptography
print("ok")
PY
  exit 0
fi

HOST="${ADSB_FEEDER_IMAGE_HOST:-$ADSB_FEEDER_IMAGE_HOST_DEFAULT}"
PORT="${ADSB_FEEDER_IMAGE_PORT:-$ADSB_FEEDER_IMAGE_PORT_DEFAULT}"
validate_host "$HOST" || die "invalid ADSB_FEEDER_IMAGE_HOST: $HOST"
validate_port "$PORT" || die "invalid ADSB_FEEDER_IMAGE_PORT: $PORT"
BASE="${ADSB_FEEDER_IMAGE_BASE:-${ADSB_BASE_DIR:-/opt/adsb}}"
case "$BASE" in
'' | '/') die "refusing unsafe runtime base: ${BASE:-<empty>}" ;;
*) ;;
esac

mkdir -p -- "$BASE"
"$ADSB_FEEDER_IMAGE_PYTHON" "$ADSB_FEEDER_IMAGE_SYNC" \
  --source "$ADSB_FEEDER_IMAGE_APP_ROOT" --dest "$BASE" --version "$(current_version)" \
  --port "$PORT" --env-sample "$ADSB_FEEDER_IMAGE_SAMPLE"

if [[ "$MODE" == "prepare" ]]; then
  printf '%s\n' "$BASE"
  exit 0
fi

export ADSB_BASE_DIR="$BASE"
export ADSBIM_HOST="$HOST"
export ADSBIM_PORT="$PORT"
cd -- "$BASE"
exec "$ADSB_FEEDER_IMAGE_PYTHON" "$BASE/adsb-setup/app.py"
LAUNCHER
chmod 0755 /usr/local/bin/adsb-feeder-image

if ! /usr/local/bin/adsb-feeder-image --check >/dev/null 2>&1; then
  msg_error "ADS-B Feeder Image runtime check failed (Flask/requests/cryptography imports)."
  exit 1
fi
msg_ok "Configured ADS-B Feeder Image launcher (${adsb_feeder_image_resolved_version})"

msg_info "Seeding ADS-B Feeder Image service environment"
if [[ -s "$ADSB_FEEDER_IMAGE_ENV_FILE" ]]; then
  msg_info "Existing ${ADSB_FEEDER_IMAGE_ENV_FILE} preserved; bind settings not regenerated"
else
  install -d -m 0700 "$ADSB_FEEDER_IMAGE_DIR"
  (
    umask 077
    cat >"$ADSB_FEEDER_IMAGE_ENV_FILE" <<EOF
# ADS-B Feeder Image service environment (systemd EnvironmentFile, mode 0600).
# Apply edits with: systemctl restart adsb-feeder-image
# The launcher passes ADSBIM_HOST/ADSBIM_PORT to the patched Flask setup app.
ADSB_FEEDER_IMAGE_HOST=${ADSB_FEEDER_IMAGE_HOST}
ADSB_FEEDER_IMAGE_PORT=${ADSB_FEEDER_IMAGE_PORT}
ADSB_FEEDER_IMAGE_BASE=${ADSB_FEEDER_IMAGE_BASE}
ADSB_BASE_DIR=${ADSB_FEEDER_IMAGE_BASE}
EOF
  )
  chmod 600 "$ADSB_FEEDER_IMAGE_ENV_FILE"
  msg_ok "Wrote ${ADSB_FEEDER_IMAGE_ENV_FILE} (mode 0600)"
fi
chmod 600 "$ADSB_FEEDER_IMAGE_ENV_FILE"

msg_info "Seeding ADS-B Feeder Image runtime base at ${ADSB_FEEDER_IMAGE_BASE}"
install -d -m 0755 "$ADSB_FEEDER_IMAGE_BASE"
if [[ ! -d "$ADSB_FEEDER_IMAGE_BASE/config" ]]; then
  install -d -m 0700 "$ADSB_FEEDER_IMAGE_BASE/config"
fi
if [[ -s "$ADSB_FEEDER_IMAGE_BASE/config/.env" ]]; then
  msg_info "Existing ${ADSB_FEEDER_IMAGE_BASE}/config/.env preserved; not overwritten"
else
  adsb_feeder_image_env_tmp="$(mktemp)"
  sed \
    -e "s/^AF_WEBPORT=.*/AF_WEBPORT=${ADSB_FEEDER_IMAGE_PORT}/" \
    -e "s/^_ADSBIM_BASE_VERSION=.*/_ADSBIM_BASE_VERSION=${adsb_feeder_image_resolved_version}/" \
    -e "s/^_ADSBIM_CONTAINER_VERSION=.*/_ADSBIM_CONTAINER_VERSION=${adsb_feeder_image_resolved_version}/" \
    "$ADSB_FEEDER_IMAGE_SAMPLE" >"$adsb_feeder_image_env_tmp"
  install -m 0600 "$adsb_feeder_image_env_tmp" "$ADSB_FEEDER_IMAGE_BASE/config/.env"
  rm -f "$adsb_feeder_image_env_tmp"
  unset adsb_feeder_image_env_tmp
  msg_ok "Seeded ${ADSB_FEEDER_IMAGE_BASE}/config/.env (mode 0600)"
fi
chmod 600 "$ADSB_FEEDER_IMAGE_BASE/config/.env"

if ! ADSB_FEEDER_IMAGE_HOST="$ADSB_FEEDER_IMAGE_HOST" ADSB_FEEDER_IMAGE_PORT="$ADSB_FEEDER_IMAGE_PORT" \
  ADSB_FEEDER_IMAGE_BASE="$ADSB_FEEDER_IMAGE_BASE" /usr/local/bin/adsb-feeder-image --prepare >/dev/null; then
  msg_error "Failed to prepare runtime base at ${ADSB_FEEDER_IMAGE_BASE}."
  exit 1
fi
msg_ok "Prepared runtime base markers (config/.env and app.adsb.feeder.image preserved across updates)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/adsb-feeder-image.service
[Unit]
Description=ADS-B Feeder Image setup web UI
Wants=network-online.target docker.service
After=network-online.target docker.service

[Service]
Type=simple
EnvironmentFile=${ADSB_FEEDER_IMAGE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/adsb-feeder-image
WorkingDirectory=/opt/adsb-feeder-image
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q adsb-feeder-image
systemctl restart adsb-feeder-image
msg_ok "Created Service"

msg_info "Waiting for ADS-B Feeder Image health probe"
if ! adsb_feeder_image_wait_for_health; then
  msg_error "ADS-B Feeder Image did not pass the /running probe within 180 seconds on $(adsb_feeder_image_env_host):$(adsb_feeder_image_env_port). Check: journalctl -u adsb-feeder-image"
  exit 1
fi
msg_ok "ADS-B Feeder Image health probe passed"

case "$(adsb_feeder_image_env_host)" in
127.* | localhost)
  msg_info "Note: ADS-B Feeder Image binds loopback ($(adsb_feeder_image_env_host):$(adsb_feeder_image_env_port)) in plain HTTP. For LAN or public use set ADSB_FEEDER_IMAGE_HOST/ADSB_FEEDER_IMAGE_PORT in ${ADSB_FEEDER_IMAGE_ENV_FILE}, put a TLS reverse proxy in front (the Flask setup UI has no TLS listener configured), and restart: systemctl restart adsb-feeder-image."
  ;;
*)
  msg_info "Warning: ADS-B Feeder Image binds $(adsb_feeder_image_env_host):$(adsb_feeder_image_env_port) in plain HTTP (the Flask setup UI has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: the Flask setup UI configures upstream Docker Compose feeder containers (ghcr.io images, not bundled); Docker is installed in this container, but actual ADS-B reception also needs USB/network SDR hardware passed through to the container (LXC USB passthrough is not standard in Proxmox VE). Configuration lives in ${ADSB_FEEDER_IMAGE_BASE}/config/.env and config.json (preserved across updates); the setup app generates its own web-auth secret/password on first use. No default login credentials are installed."

motd_ssh
customize
cleanup_lxc
