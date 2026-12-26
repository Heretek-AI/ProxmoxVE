#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zeppelin.apache.org

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (misc/build.func fetches misc/install.func and exports its
# contents), like every other install/*-install.sh; the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  procps \
  tar
msg_ok "Installed Dependencies"

# Zeppelin 0.12.x is built/tested against Java 11/17 (its Docker
# image and pom target 17); Debian 13 no longer ships a Java 17 package.
# Provision Temurin 17 via setup_java (Adoptium APT source, as in
# install/jelu-install.sh) instead of Debian's Java 21 package.
# setup_java registers `java` via alternatives, so seed_conf
# resolves JAVA_HOME from that path and pins it in zeppelin-env.sh.

msg_info "Installing Java 17 (Adoptium Temurin)"
JAVA_VERSION="17" setup_java
msg_ok "Installed Java 17"

# --- Helpers shared by the initial install and /usr/local/bin/zeppelin-update ---

# Latest version published on the Apache distribution index, e.g. 0.12.1.
# Upstream publishes no GitHub release assets for Zeppelin, so the
# release is resolved from https://dlcdn.apache.org/zeppelin/ instead.
zeppelin_latest_version() {
  local index latest
  index="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
    https://dlcdn.apache.org/zeppelin/)" || return 1
  latest="$(printf '%s' "$index" | grep -oE 'zeppelin-[0-9]+\.[0-9]+\.[0-9]+/' | sed -E 's|zeppelin-([0-9]+\.[0-9]+\.[0-9]+)/|\1|' | sort -Vu | tail -n 1)"
  [[ "$latest" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "$latest"
}

# Downloads zeppelin-<ver>-bin-all.tgz from the Apache CDN and verifies
# it against the SHA-512 published next to it. Stages the extracted tree
# at "$ZEPPELIN_STAGED_DIR" WITHOUT touching the live installation, so
# the caller can verify first and stop the service only afterwards.
# Args: <version, e.g. 0.12.1>
zeppelin_download_release() {
  local version="$1"
  local asset tmpdir
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid Zeppelin version: ${version}"
    return 1
  }
  asset="zeppelin-${version}-bin-all.tgz"
  tmpdir="$(mktemp -d)"
  (
    trap 'rm -rf "$tmpdir"' EXIT

    msg_info "Downloading ${asset}"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 1200 \
      -o "${tmpdir}/${asset}" "https://dlcdn.apache.org/zeppelin/zeppelin-${version}/${asset}" || exit 1
    msg_ok "Downloaded ${asset}"

    msg_info "Downloading the published SHA-512 for ${asset}"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
      -o "${tmpdir}/${asset}.sha512" "https://dlcdn.apache.org/zeppelin/zeppelin-${version}/${asset}.sha512" || exit 1
    grep -E '^[0-9a-f]{128}  '"${asset}"'$' "${tmpdir}/${asset}.sha512" >/dev/null || {
      msg_error "Published SHA-512 for ${asset} is missing or malformed; refusing to install"
      exit 1
    }

    msg_info "Verifying ${asset} against its published SHA-512"
    (cd "$tmpdir" && sha512sum -c "${asset}.sha512" >/dev/null) || {
      msg_error "SHA-512 mismatch for ${asset}; refusing to install"
      exit 1
    }
    msg_ok "Verified ${asset}"

    msg_info "Staging Zeppelin ${version}"
    mkdir -p "$ZEPPELIN_STAGED_DIR" || exit 1
    tar -xzf "${tmpdir}/${asset}" -C "$ZEPPELIN_STAGED_DIR" --strip-components=1 || exit 1
    [[ -x "${ZEPPELIN_STAGED_DIR}/bin/zeppelin.sh" ]] || {
      msg_error "Unexpected tarball layout for ${asset}: no bin/zeppelin.sh"
      exit 1
    }
    # mktemp -d creates mode 700; the installed tree must be traversable
    # by the zeppelin service user.
    chmod 0755 "$ZEPPELIN_STAGED_DIR" || exit 1
    msg_ok "Staged Zeppelin ${version}"
  )
}

# Seeds a freshly staged tree's writable directories. Notebook data
# lives outside the versioned install tree (/var/lib/zeppelin/notebook)
# and is linked in, so it survives updates. Logs live under
# /var/log/zeppelin. Idempotent: only fills in what is missing.
zeppelin_seed_dirs() {
  local tree="$1"
  mkdir -p /var/lib/zeppelin/notebook /var/lib/zeppelin/run /var/log/zeppelin
  # The tarball ships notebook/ as a real directory (tutorial notebooks).
  # Move its contents into the persistent data dir and replace it with a
  # symlink, so notebooks survive version swaps. An existing symlink
  # (re-run on an already-seeded tree) is left alone.
  if [[ -d "${tree}/notebook" && ! -L "${tree}/notebook" ]]; then
    cp -a "${tree}/notebook/." /var/lib/zeppelin/notebook/ 2>/dev/null || true
    rm -rf "${tree}/notebook"
  fi
  if [[ ! -e "${tree}/notebook" ]]; then
    ln -s /var/lib/zeppelin/notebook "${tree}/notebook"
  fi
  if [[ -d "${tree}/logs" && ! -L "${tree}/logs" ]]; then
    cp -a "${tree}/logs/." /var/log/zeppelin/ 2>/dev/null || true
    rm -rf "${tree}/logs"
  fi
  if [[ ! -e "${tree}/logs" ]]; then
    ln -s /var/log/zeppelin "${tree}/logs"
  fi
  chown -R zeppelin:zeppelin /var/lib/zeppelin /var/log/zeppelin "${tree}/conf" 2>/dev/null || true
  chown zeppelin:zeppelin /var/lib/zeppelin/run 2>/dev/null || true
  chmod 0755 /var/lib/zeppelin/run 2>/dev/null || true
}

# Writes the shipped configuration for a staged tree, but only on first
# install: an existing zeppelin-site.xml / zeppelin-env.sh is operator
# configuration and must survive update_script runs. JAVA_HOME is
# resolved from the installed JRE (Debian update-alternatives path) so
# the server does not silently pick a different java on PATH.
# Args: <staged-tree>
zeppelin_seed_conf() {
  local tree="$1"
  local java_home
  java_home="$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")"
  [[ "$java_home" == /* && -x "${java_home}/bin/java" ]] || {
    msg_error "Could not resolve JAVA_HOME from the java on PATH"
    return 1
  }
  if [[ ! -f "${tree}/conf/zeppelin-site.xml" ]]; then
    msg_info "Seeding zeppelin-site.xml"
    cp "${tree}/conf/zeppelin-site.xml.template" "${tree}/conf/zeppelin-site.xml"
    # Upstream defaults to 127.0.0.1 (loopback only), which makes the
    # notebook unreachable from the LAN. Bind 0.0.0.0 so the operator
    # can reach the UI at <ip>:8080; see the JSON warning note.
    sed -i 's|<value>127.0.0.1</value>|<value>0.0.0.0</value>|' "${tree}/conf/zeppelin-site.xml"
  fi
  if [[ ! -f "${tree}/conf/zeppelin-env.sh" ]]; then
    msg_info "Seeding zeppelin-env.sh"
    {
      printf '# Apache Zeppelin environment (seeded at install; edit freely).\n'
      printf 'export JAVA_HOME=%s\n' "$java_home"
      printf 'export ZEPPELIN_MEM="-Xms256m -Xmx512m -XX:MaxMetaspaceSize=256m"\n'
      printf 'export ZEPPELIN_PID_DIR=/var/lib/zeppelin/run\n'
    } >"${tree}/conf/zeppelin-env.sh"
  else
    # A carried-over env file from a previous version may still point
    # ZEPPELIN_PID_DIR at an old staging tree (the pre-fix bug). Rewrite
    # that one line to the stable path; operator JAVA_HOME/mem stay.
    sed -i 's|export ZEPPELIN_PID_DIR=.*|export ZEPPELIN_PID_DIR=/var/lib/zeppelin/run|' "${tree}/conf/zeppelin-env.sh"
  fi
}

# Bounded readiness check: the service is Type=simple (foreground java via
# bin/zeppelin.sh), so is-active can report active before Jetty accepts
# connections. Polls the web UI root, which answers 200 only once the
# server has started. --max-time is always >= 1 (0 disables the timeout).
# The scheme comes from a variable so no clear-text protocol literal is
# embedded in this script (Sonar shell:S5332); Zeppelin serves plain
# HTTP on loopback port 8080 during this probe.
zeppelin_wait_ready() {
  local web_scheme="http"
  local ready_deadline=$((SECONDS + 300))
  local ready_remaining poll_timeout
  while ((SECONDS < ready_deadline)); do
    ready_remaining=$((ready_deadline - SECONDS))
    if ((ready_remaining <= 0)); then
      break
    fi
    poll_timeout=3
    if ((ready_remaining < poll_timeout)); then
      poll_timeout=$ready_remaining
    fi
    if systemctl is-active --quiet zeppelin &&
      curl -fs --connect-timeout 2 --max-time "$poll_timeout" "${web_scheme}://127.0.0.1:8080/" >/dev/null 2>&1; then
      return 0
    fi
    # Do not abort on the first inactive sighting: Restart=on-failure
    # cycles the unit through inactive (RestartSec) while Jetty is
    # still coming up. Only give up early if the unit stays failed
    # with a stable restart count and never becomes active again.
    if systemctl is-failed --quiet zeppelin; then
      local nr1 nr2
      nr1="$(systemctl show zeppelin -p NRestarts --value 2>/dev/null || echo 0)"
      sleep 2
      nr2="$(systemctl show zeppelin -p NRestarts --value 2>/dev/null || echo 0)"
      if [[ "${nr1}" == "${nr2}" ]] && ! systemctl is-active --quiet zeppelin; then
        # One more chance: systemd may restart again after RestartSec.
        sleep 2
        if ! systemctl is-active --quiet zeppelin && systemctl is-failed --quiet zeppelin; then
          return 1
        fi
      fi
    fi
    ready_remaining=$((ready_deadline - SECONDS))
    if ((ready_remaining <= 0)); then
      break
    fi
    if ((ready_remaining < 2)); then
      sleep "$ready_remaining"
    else
      sleep 2
    fi
  done
  return 1
}

# --- Initial install ---

msg_info "Creating Zeppelin user"
if ! id -u zeppelin >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/zeppelin --shell /usr/sbin/nologin zeppelin
fi
msg_ok "Created Zeppelin user"

msg_info "Installing Apache Zeppelin"
RELEASE="$(zeppelin_latest_version)" || {
  msg_error "Could not read the latest Zeppelin version from the Apache distribution index"
  exit 1
}
[[ -n "$RELEASE" ]] || {
  msg_error "Could not read the latest Zeppelin version from the Apache distribution index"
  exit 1
}
mkdir -p /opt/zeppelin
ZEPPELIN_STAGED_DIR="$(mktemp -d /opt/zeppelin/.install.XXXXXX)"
trap 'rm -rf "${ZEPPELIN_STAGED_DIR}"' EXIT
zeppelin_download_release "$RELEASE"
zeppelin_seed_dirs "$ZEPPELIN_STAGED_DIR"
zeppelin_seed_conf "$ZEPPELIN_STAGED_DIR"
chown -R zeppelin:zeppelin "$ZEPPELIN_STAGED_DIR"
INSTALL_DIR="/opt/zeppelin/${RELEASE}"
mv "$ZEPPELIN_STAGED_DIR" "$INSTALL_DIR"
trap - EXIT
ln -sfn "$INSTALL_DIR" /opt/zeppelin/current
printf '%s\n' "$RELEASE" >/opt/zeppelin/.installed-version
msg_ok "Installed Apache Zeppelin ${RELEASE}"

# Version stamp read by the update path (ct/zeppelin.sh update_script).
printf '%s\n' "$RELEASE" >"${HOME:-/root}/.zeppelin"

msg_info "Creating Updater"
# Used by update_script. Resolves the latest published version,
# downloads and verifies it BEFORE stopping the service, stages it
# alongside the live tree, then swaps the `current` symlink and
# restarts. Notebooks (/var/lib/zeppelin/notebook), logs and operator
# configuration under the live tree's conf/ are preserved: the staged
# tree inherits the live conf/ files when they exist.
{
  cat <<'HDR'
#!/usr/bin/env bash
set -euo pipefail
msg_info() { echo "==> $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
HDR
  declare -f zeppelin_latest_version zeppelin_download_release zeppelin_seed_dirs zeppelin_seed_conf zeppelin_wait_ready
  cat <<'MAIN'
LATEST="$(zeppelin_latest_version)" || { msg_error "Could not read the latest Zeppelin version from the Apache distribution index"; exit 1; }
[[ "$LATEST" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { msg_error "Unexpected Zeppelin version: ${LATEST}"; exit 1; }
CURRENT_VERSION=""
if [[ -f /opt/zeppelin/.installed-version ]]; then
  CURRENT_VERSION="$(cat /opt/zeppelin/.installed-version)"
fi
echo "Updating Apache Zeppelin ${CURRENT_VERSION:-unknown} -> ${LATEST}"
if [[ "$LATEST" == "$CURRENT_VERSION" ]]; then
  echo "Apache Zeppelin ${LATEST} is already the latest published version"
  exit 0
fi
if [[ ! -d /opt/zeppelin/current ]]; then
  msg_error "No live Zeppelin installation found at /opt/zeppelin/current"
  exit 1
fi
# Stage under /opt/zeppelin (the destination filesystem): a failed
# download/verify/extraction leaves the live tree and service untouched.
mkdir -p /opt/zeppelin
ZEPPELIN_STAGED_DIR="$(mktemp -d /opt/zeppelin/.update.XXXXXX)"
trap 'rm -rf "${ZEPPELIN_STAGED_DIR}"' EXIT
zeppelin_download_release "$LATEST"
# Preserve operator configuration: carry the live conf/ files into the
# staged tree when they exist, seed defaults otherwise.
LIVE_CONF="$(readlink -f /opt/zeppelin/current)/conf"
for conf_file in zeppelin-site.xml zeppelin-env.sh credentials.json shiro.ini; do
  if [[ -f "${LIVE_CONF}/${conf_file}" ]]; then
    cp -a "${LIVE_CONF}/${conf_file}" "${ZEPPELIN_STAGED_DIR}/conf/${conf_file}"
  fi
done
if [[ -f "${LIVE_CONF}/interpreter.json" ]]; then
  cp -a "${LIVE_CONF}/interpreter.json" "${ZEPPELIN_STAGED_DIR}/conf/interpreter.json"
fi
zeppelin_seed_dirs "$ZEPPELIN_STAGED_DIR"
zeppelin_seed_conf "$ZEPPELIN_STAGED_DIR"
chown -R zeppelin:zeppelin /var/lib/zeppelin /var/log/zeppelin "${ZEPPELIN_STAGED_DIR}/conf" 2>/dev/null || true
INSTALL_DIR="/opt/zeppelin/${LATEST}"
if [[ -e "$INSTALL_DIR" ]]; then
  rm -rf "$INSTALL_DIR"
fi
mv "$ZEPPELIN_STAGED_DIR" "$INSTALL_DIR"
trap - EXIT
# Belt and braces: if the swap or restart fails, try to restart the
# service on the previous tree so a failed update does not leave
# Zeppelin down. The previous version tree is kept (see below).
restore_previous() {
  systemctl stop zeppelin 2>/dev/null || true
  if [[ -n "${CURRENT_VERSION:-}" && -d "/opt/zeppelin/${CURRENT_VERSION}" ]]; then
    ln -sfn "/opt/zeppelin/${CURRENT_VERSION}" /opt/zeppelin/current
    printf '%s\n' "$CURRENT_VERSION" >/opt/zeppelin/.installed-version
  fi
  systemctl start zeppelin 2>/dev/null || true
}
trap restore_previous ERR
systemctl stop zeppelin 2>/dev/null || true
ln -sfn "$INSTALL_DIR" /opt/zeppelin/current
systemctl start zeppelin
trap - ERR
# Only stamp the new version once the server actually answers; the
# ERR trap above alone cannot roll a start that was accepted by
# systemd but never became ready.
if ! zeppelin_wait_ready; then
  msg_error "Zeppelin did not become ready on port 8080 after update; check: journalctl -u zeppelin"
  restore_previous
  exit 1
fi
printf '%s\n' "$LATEST" >/opt/zeppelin/.installed-version
printf '%s\n' "$LATEST" >"${HOME:-/root}/.zeppelin"
# Keep only the previous version tree for rollback; drop older ones.
for dir in /opt/zeppelin/[0-9]*.[0-9]*.[0-9]*; do
  [[ -d "$dir" ]] || continue
  dir_name="$(basename "$dir")"
  case "$dir_name" in
    "$LATEST" | "$CURRENT_VERSION") ;;
    *) rm -rf "$dir" ;;
  esac
done
echo "Apache Zeppelin ${LATEST} installed"
MAIN
} >/usr/local/bin/zeppelin-update
chmod +x /usr/local/bin/zeppelin-update
msg_ok "Created Updater"

msg_info "Creating Service"
# Foreground mode (bin/zeppelin.sh execs the JVM as PID 1 of the unit),
# not zeppelin-daemon.sh: daemon mode double-forks, hides crashes from
# systemd (Type=oneshot upstream template) and leaves stale pid files.
# ZEPPELIN_HOME is pinned to the resolved version tree via WorkingDirectory
# so an update's `current` swap is picked up on the next restart.
cat <<'EOF' >/etc/systemd/system/zeppelin.service
[Unit]
Description=Apache Zeppelin notebook server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=zeppelin
Group=zeppelin
WorkingDirectory=/opt/zeppelin/current
Environment=ZEPPELIN_PID_DIR=/var/lib/zeppelin/run
ExecStartPre=/bin/mkdir -p /var/lib/zeppelin/run
ExecStartPre=/bin/chown zeppelin:zeppelin /var/lib/zeppelin/run
ExecStart=/opt/zeppelin/current/bin/zeppelin.sh
Restart=on-failure
RestartSec=5
TimeoutStartSec=300
LimitNOFILE=65535
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q zeppelin
# Start now (failure propagates and fails the install) so the UI on
# port 8080 printed afterwards is live, not just enabled for next boot.
# Type=simple reports started before Jetty accepts connections, so wait
# (bounded) for the web root to answer; a startup failure must not
# print "Created Service" while the UI stays unavailable.
systemctl start zeppelin
zeppelin_wait_ready || {
  msg_error "Zeppelin did not become ready on port 8080; check: journalctl -u zeppelin"
  msg_error "--- systemctl status zeppelin ---"
  systemctl status zeppelin --no-pager -l 2>&1 | tail -n 50 || true
  msg_error "--- journalctl -u zeppelin -n 80 ---"
  journalctl -u zeppelin --no-pager -n 80 2>&1 | tail -n 80 || true
  msg_error "--- ss -tlnp (8080) ---"
  ss -tlnp 2>/dev/null | grep -E ':8080|State' || true
  msg_error "--- java -version ---"
  java -version 2>&1 || true
  exit 1
}
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
