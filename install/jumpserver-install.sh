#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jumpserver/jumpserver

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Pinned upstream installer release (verified against the published
# release digest). Upstream's recommended deployment is Docker Compose:
# quick_start.sh downloads jumpserver-installer-${VERSION}.tar.gz from
# jumpserver/installer, runs ./jmsctl.sh install (which installs Docker,
# generates the config + secrets under /opt/jumpserver/config, pulls the
# component images, initialises the built-in PostgreSQL, and the CE stack
# runs core/celery/koko/chen/web + postgresql/redis on HTTP port 80 and the
# KoKo SSH/SFTP bastion on port 2222). The v4.10.22 LTS tarball is pinned
# and SHA-256-verified before anything from it is executed; the newer
# v5 line is left to /usr/bin/update.
#
# Nested-Docker rlimit adaptation (the reason this script differs from a
# bare-metal run): upstream's stack asks runc for an unlimited memlock
# rlimit (RLIMIT_MEMLOCK, type 8), which an unprivileged LXC cannot
# grant - container creation fails with "error setting rlimit type 8:
# operation not permitted" even though the same compose file works on a
# VM/host. None of the JumpServer components need locked memory
# (PostgreSQL/Redis included), so the helper installed below strips
# memlock ulimits from every compose file it can find (installer
# templates before they are rendered, the generated stack after
# install, and on every service start via ExecStartPre in case jmsctl
# re-renders), replaces any remaining unlimited (-1) ulimit values
# with a finite 65536 that nested runc can set, and drops memlock from
# the Docker daemon's default-ulimits when upstream's docker setup
# wrote one. Same precedent as install/bewcloud-install.sh adaptation 4.
JUMPSERVER_VERSION="v4.10.22"
JUMPSERVER_INSTALLER_TARBALL="jumpserver-installer-${JUMPSERVER_VERSION}.tar.gz"
JUMPSERVER_INSTALLER_SHA256="cbd3edd2847897d6916b6c4e9db18224fd53ca427541a6b38e13af873c2c4626"
JUMPSERVER_INSTALLER_URL="https://github.com/jumpserver/installer/releases/download/${JUMPSERVER_VERSION}/${JUMPSERVER_INSTALLER_TARBALL}"
JUMPSERVER_DIR="/opt/jumpserver-installer-${JUMPSERVER_VERSION}"
JUMPSERVER_CONFIG_DIR="/opt/jumpserver/config"
JUMPSERVER_CONFIG_FILE="${JUMPSERVER_CONFIG_DIR}/config.txt"
JUMPSERVER_VOLUME_DIR="/data/jumpserver"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  wget \
  tar \
  iptables \
  gettext \
  python3 \
  openssl \
  jq
msg_ok "Installed Dependencies"

# jumpserver-normalize-limits <dir>...: rewrite Compose ulimits for
# nested Docker (see the header note) and fix /etc/docker/daemon.json
# default-ulimits. Idempotent; exits 0 even when nothing matches, so
# it is safe as the service's ExecStartPre. Files are rewritten only
# when a change is actually needed.
msg_info "Installing JumpServer Limit Normalizer"
cat >/usr/local/bin/jumpserver-normalize-limits <<'PYEOF'
#!/usr/bin/env python3
"""Strip memlock/unlimited ulimits that nested runc cannot grant."""
import json
import os
import re
import sys

FINITE = "65536"
DAEMON_JSON = "/etc/docker/daemon.json"


def indent_of(line):
    return len(line) - len(line.lstrip(" "))


def normalize_flow_ulimits(line):
    # Flow style on one line, e.g. "ulimits: {memlock: -1, nofile: 65536}"
    # or "memlock: -1". Remove the memlock entry and any -1 values.
    if "memlock" not in line and "-1" not in line:
        return line
    new = re.sub(r"memlock\s*:\s*(?:soft|hard)?[^,}]*,\s*", "", line)
    new = re.sub(r",\s*memlock\s*:\s*(?:soft|hard)?[^,}]*", "", new)
    new = re.sub(r"\{\s*memlock\s*:\s*(?:soft|hard)?[^,}]*\}", "{}", new)
    new = re.sub(r"(\b(?:soft|hard|nofile|nproc|memlock)\s*:\s*)-1\b", r"\g<1>" + FINITE, new)
    new = re.sub(r"\{\s*,", "{", new)
    new = re.sub(r",\s*\}", "}", new)
    return new


def normalize_compose_text(text):
    lines = text.splitlines()
    out = []
    i = 0
    changed = False
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if re.match(r"ulimits\s*:", stripped) and "{" in stripped:
            new = normalize_flow_ulimits(line)
            if new != line:
                changed = True
            out.append(new)
            i += 1
            continue
        m_ulimits = re.match(r"(\s*)ulimits\s*:\s*$", line)
        if m_ulimits:
            base = len(m_ulimits.group(1))
            out.append(line)
            i += 1
            while i < len(lines):
                sub = lines[i]
                ssub = sub.strip()
                if ssub and not ssub.startswith("#") and indent_of(sub) <= base:
                    break
                m_mem = re.match(r"(\s*)memlock\s*:[^#]*$", sub)
                if m_mem:
                    mem_indent = len(m_mem.group(1))
                    changed = True
                    i += 1
                    # Drop the memlock block body (comment, soft: and
                    # hard: lines) until a line at or left of the
                    # memlock key appears.
                    while i < len(lines):
                        body = lines[i]
                        bstrip = body.strip()
                        if bstrip and not bstrip.startswith("#") and indent_of(body) <= mem_indent:
                            break
                        i += 1
                    continue
                m_inf = re.match(r"(\s*(?:nofile|nproc)\s*:\s*)-1\s*(?:#.*)?$", sub)
                m_soft = re.match(r"(\s*(?:soft|hard)\s*:\s*)-1\s*(?:#.*)?$", sub)
                if m_inf or m_soft:
                    m = m_inf or m_soft
                    out.append(sub[: m.end(1)] + FINITE + sub[m.end(1) + 2 :])
                    changed = True
                    i += 1
                    continue
                out.append(sub)
                i += 1
            continue
        m_flow_mem = re.match(r"(\s*)memlock\s*:\s*-?\d+\s*(?:#.*)?$", line)
        if m_flow_mem and "ulimits" not in line:
            # Standalone scalar memlock entry outside a block we tracked
            # (e.g. rendered by envsubst); drop the whole line.
            changed = True
            i += 1
            continue
        out.append(line)
        i += 1
    return "\n".join(out) + ("\n" if text.endswith("\n") else ""), changed


def normalize_file(path):
    try:
        with open(path, encoding="utf-8", errors="ignore") as fh:
            text = fh.read()
    except OSError:
        return False
    if "ulimit" not in text and "memlock" not in text:
        return False
    new_text, changed = normalize_compose_text(text)
    if not changed or new_text == text:
        return False
    try:
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(new_text)
    except OSError:
        return False
    return True


def normalize_daemon_json():
    try:
        with open(DAEMON_JSON, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return False
    if not isinstance(data, dict):
        return False
    defaults = data.get("default-ulimits")
    if not isinstance(defaults, dict) or not defaults:
        return False
    changed = False
    if "memlock" in defaults:
        del defaults["memlock"]
        changed = True
    for entry in defaults.values():
        if isinstance(entry, dict):
            for key in ("Hard", "Soft"):
                if entry.get(key) == -1:
                    entry[key] = 65536
                    changed = True
    if not changed:
        return False
    if not defaults:
        del data["default-ulimits"]
    try:
        with open(DAEMON_JSON, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
    except OSError:
        return False
    return True


def main():
    roots = sys.argv[1:] or ["/opt/jumpserver"]
    seen = set()
    for root in roots:
        if os.path.isfile(root):
            candidates = [root]
        elif os.path.isdir(root):
            candidates = []
            for dirpath, _dirnames, filenames in os.walk(root):
                for name in filenames:
                    if name.endswith((".yml", ".yaml")):
                        candidates.append(os.path.join(dirpath, name))
        else:
            continue
        for path in candidates:
            real = os.path.realpath(path)
            if real in seen:
                continue
            seen.add(real)
            if normalize_file(path):
                print("normalized ulimits: %s" % path)
    if normalize_daemon_json():
        print("normalized daemon default-ulimits: %s" % DAEMON_JSON)
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
chmod 0755 /usr/local/bin/jumpserver-normalize-limits
python3 -m py_compile /usr/local/bin/jumpserver-normalize-limits || {
  msg_error "JumpServer limit normalizer failed its syntax check!"
  exit 1
}
msg_ok "Installed JumpServer Limit Normalizer"

# Docker Engine + Compose plugin from the distribution repository (core
# helper). Upstream's 2_install_docker.sh then finds docker/compose
# already present and only writes the daemon config + enables the service.
msg_info "Installing Docker"
setup_docker || {
  msg_error "Docker installation failed!"
  exit 1
}
$STD systemctl enable --now docker || {
  msg_error "Failed to enable Docker!"
  exit 1
}
msg_ok "Installed Docker"

# Download, verify and extract the pinned installer before running any
# of it: a failed download or checksum mismatch aborts the install.
JUMPSERVER_TMP="$(mktemp -d)"
# Chain the temp cleanup with core's on_exit instead of replacing its
# trap: on_exit must run last, with $? primed to the captured code
# (cf. ct/humhub.sh).
jms_install_cleanup() {
  local ec=$?
  set +e
  rm -rf "$JUMPSERVER_TMP"
  (exit "$ec")
  on_exit
}
trap jms_install_cleanup EXIT
mkdir -p "$JUMPSERVER_TMP"
msg_info "Downloading JumpServer ${JUMPSERVER_VERSION} Installer"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 \
  -o "${JUMPSERVER_TMP}/${JUMPSERVER_INSTALLER_TARBALL}" "$JUMPSERVER_INSTALLER_URL"; then
  msg_error "Download of the JumpServer installer failed!"
  exit 1
fi
msg_ok "Downloaded JumpServer Installer"

msg_info "Verifying JumpServer Installer"
if ! echo "${JUMPSERVER_INSTALLER_SHA256}  ${JUMPSERVER_TMP}/${JUMPSERVER_INSTALLER_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum mismatch for ${JUMPSERVER_INSTALLER_TARBALL}!"
  exit 1
fi
if ! tar -xzf "${JUMPSERVER_TMP}/${JUMPSERVER_INSTALLER_TARBALL}" -C "$JUMPSERVER_TMP"; then
  msg_error "Failed to extract the JumpServer installer!"
  exit 1
fi
for script in jmsctl.sh scripts/1_config_jumpserver.sh scripts/2_install_docker.sh scripts/4_install_jumpserver.sh; do
  if ! bash -n "${JUMPSERVER_TMP}/jumpserver-installer-${JUMPSERVER_VERSION}/${script}"; then
    msg_error "JumpServer installer script ${script} failed its syntax check!"
    exit 1
  fi
done
msg_ok "Verified JumpServer Installer"

msg_info "Installing JumpServer ${JUMPSERVER_VERSION}"
$STD install -d -m 0755 "$JUMPSERVER_DIR" || {
  msg_error "Failed to create ${JUMPSERVER_DIR}!"
  exit 1
}
# Move (not copy) the verified tree into place; cp -a preserves the
# executable bits jmsctl.sh relies on.
cp -a "${JUMPSERVER_TMP}/jumpserver-installer-${JUMPSERVER_VERSION}/." "$JUMPSERVER_DIR/" || {
  msg_error "Failed to stage the JumpServer installer!"
  exit 1
}
msg_ok "Installed JumpServer ${JUMPSERVER_VERSION}"

# Normalize the installer templates BEFORE jmsctl renders them: any
# memlock/unlimited ulimits upstream ships must not reach nested runc
# (see the header note). The generated stack is normalized again
# after install, and on every service start.
msg_info "Normalizing JumpServer Compose Templates"
/usr/local/bin/jumpserver-normalize-limits "$JUMPSERVER_DIR" || true
msg_ok "Normalized JumpServer Compose Templates"

# Pre-seed the upstream config so ./jmsctl.sh install runs fully
# unattended (AUTO_INSTALL=1 makes upstream's read_from_input prompts
# take their defaults). Secrets are generated here, into the guest-only
# config.txt (mode 600), never committed and never printed: upstream
# would otherwise generate and echo them at install time.
msg_info "Configuring JumpServer"
mkdir -p "$JUMPSERVER_CONFIG_DIR" "$JUMPSERVER_VOLUME_DIR"
cp "${JUMPSERVER_DIR}/config-example.txt" "$JUMPSERVER_CONFIG_FILE"

jms_set_config() {
  local key="$1" value="$2"
  if grep -q "^${key}=" "$JUMPSERVER_CONFIG_FILE"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$JUMPSERVER_CONFIG_FILE"
  else
    echo "${key}=${value}" >>"$JUMPSERVER_CONFIG_FILE"
  fi
}

JMS_SECRET_KEY="$(openssl rand -hex 48)"
JMS_BOOTSTRAP_TOKEN="$(openssl rand -hex 24)"
JMS_DB_PASSWORD="$(openssl rand -hex 26)"
JMS_REDIS_PASSWORD="$(openssl rand -hex 26)"
for secret in "$JMS_SECRET_KEY" "$JMS_BOOTSTRAP_TOKEN" "$JMS_DB_PASSWORD" "$JMS_REDIS_PASSWORD"; do
  if [[ ! "$secret" =~ ^[0-9a-f]+$ ]]; then
    msg_error "Failed to generate JumpServer secrets!"
    exit 1
  fi
done
JMS_TZ="$(cat /etc/timezone 2>/dev/null || echo UTC)"
[[ "$JMS_TZ" =~ ^[A-Za-z0-9_+\-/]+$ ]] || JMS_TZ="UTC"

jms_set_config VOLUME_DIR "$JUMPSERVER_VOLUME_DIR"
jms_set_config SECRET_KEY "$JMS_SECRET_KEY"
jms_set_config BOOTSTRAP_TOKEN "$JMS_BOOTSTRAP_TOKEN"
jms_set_config DB_ENGINE postgresql
jms_set_config DB_HOST postgresql
jms_set_config DB_PORT 5432
jms_set_config DB_USER postgres
jms_set_config DB_PASSWORD "$JMS_DB_PASSWORD"
jms_set_config DB_NAME jumpserver
jms_set_config REDIS_HOST redis
jms_set_config REDIS_PORT 6379
jms_set_config REDIS_PASSWORD "$JMS_REDIS_PASSWORD"
jms_set_config HTTP_PORT 80
jms_set_config KOKO_SSH_PORT 2222
jms_set_config LANGUAGE_CODE en
jms_set_config TZ "$JMS_TZ"
jms_set_config SERVER_HOSTNAME "$(hostname)"
unset JMS_SECRET_KEY JMS_BOOTSTRAP_TOKEN JMS_DB_PASSWORD JMS_REDIS_PASSWORD
chmod 600 "$JUMPSERVER_CONFIG_FILE"
msg_ok "Configured JumpServer"

# Upstream install: installs/configures Docker, fills any missing
# config values, pulls the component images and initialises the
# built-in database. AUTO_INSTALL=1 keeps it non-interactive.
msg_info "Installing JumpServer Stack"
if ! (cd "$JUMPSERVER_DIR" && AUTO_INSTALL=1 ./jmsctl.sh install); then
  msg_error "JumpServer installation failed!"
  exit 1
fi
chmod 600 "$JUMPSERVER_CONFIG_FILE"
msg_ok "Installed JumpServer Stack"

# Normalize the generated stack and the Docker daemon config
# upstream's docker setup wrote (default-ulimits included), then
# restart Docker if its config changed so the daemon picks the
# normalized limits up before the first stack start below.
msg_info "Normalizing JumpServer Stack Limits"
JMS_DAEMON_BEFORE=""
if [[ -f /etc/docker/daemon.json ]]; then
  JMS_DAEMON_BEFORE="$(sha256sum /etc/docker/daemon.json | awk '{print $1}')"
fi
/usr/local/bin/jumpserver-normalize-limits "$JUMPSERVER_DIR" /opt/jumpserver || true
JMS_DAEMON_AFTER=""
if [[ -f /etc/docker/daemon.json ]]; then
  JMS_DAEMON_AFTER="$(sha256sum /etc/docker/daemon.json | awk '{print $1}')"
fi
if [[ -n "${JMS_DAEMON_BEFORE}" && "${JMS_DAEMON_BEFORE}" != "${JMS_DAEMON_AFTER}" ]]; then
  msg_info "Restarting Docker with normalized daemon limits"
  $STD systemctl restart docker || {
    msg_error "Failed to restart Docker after daemon limit normalization!"
    exit 1
  }
fi
chmod 600 "$JUMPSERVER_CONFIG_FILE"
msg_ok "Normalized JumpServer Stack Limits"

# Host-side updater used by /usr/bin/update (ct/jumpserver.sh). It
# resolves upstream's latest release, downloads and digest-verifies the
# installer tarball BEFORE stopping anything, then runs upstream's own
# upgrade (which backs up the database + config before migrating). The
# EXIT trap restarts the service on any failure after the stop, so a
# failed update never leaves JumpServer down.
msg_info "Installing JumpServer Updater"
cat >/usr/local/bin/jumpserver-update <<'EOF'
#!/usr/bin/env bash
# JumpServer updater: delegated to by ct/jumpserver.sh via /usr/bin/update.

JMS_CONFIG_FILE="/opt/jumpserver/config/config.txt"
JMS_CURRENT_LINK="/opt/current/installer"
JMS_CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3)

jms_update_on_exit() {
  local ec=$?
  set +e
  if [[ "$ec" -ne 0 && "${_jms_updater_stopped:-0}" == "1" ]]; then
    systemctl start jumpserver >/dev/null 2>&1 || true
  fi
  exit "$ec"
}
_jms_updater_stopped=0
trap jms_update_on_exit EXIT

if [[ ! -f "$JMS_CONFIG_FILE" ]] || ! compgen -G "/opt/jumpserver-installer-v*/jmsctl.sh" >/dev/null; then
  echo "No JumpServer installation found!" >&2
  exit 1
fi

# Current version from the preserved config (only the version tag is
# used; the file's secrets are never printed).
JMS_CURRENT="$(grep '^CURRENT_VERSION=' "$JMS_CONFIG_FILE" | tail -n 1 | cut -d= -f2 | sed -E 's/-ce$//')"
if [[ ! "$JMS_CURRENT" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Cannot determine the installed JumpServer version from ${JMS_CONFIG_FILE}!" >&2
  exit 1
fi

# Latest upstream tag, from the same repository upstream's own
# check_update uses. Nothing is stopped until the replacement release
# is downloaded and checksum-verified.
JMS_LATEST_JSON="$(curl -fsSL "${JMS_CURL_OPTS[@]}" "https://api.github.com/repos/jumpserver/jumpserver/releases/latest")" || {
  echo "Failed to query the latest JumpServer release; leaving the running stack untouched." >&2
  exit 1
}
JMS_LATEST="$(printf '%s' "$JMS_LATEST_JSON" | jq -r '.tag_name // empty')"
if [[ ! "$JMS_LATEST" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Unexpected latest-release tag '${JMS_LATEST}'; leaving the running stack untouched." >&2
  exit 1
fi
if [[ "$JMS_LATEST" == "$JMS_CURRENT" ]]; then
  echo "JumpServer ${JMS_CURRENT} is already up to date."
  exit 0
fi

JMS_TARBALL="jumpserver-installer-${JMS_LATEST}.tar.gz"
JMS_RELEASE_JSON="$(curl -fsSL "${JMS_CURL_OPTS[@]}" "https://api.github.com/repos/jumpserver/installer/releases/tags/${JMS_LATEST}")" || {
  echo "No installer release published for ${JMS_LATEST}; leaving the running stack untouched." >&2
  exit 1
}
JMS_DIGEST="$(printf '%s' "$JMS_RELEASE_JSON" | jq -r --arg asset "$JMS_TARBALL" '.assets[] | select(.name == $asset) | .digest // empty' | sed 's/^sha256://')"
if [[ ! "$JMS_DIGEST" =~ ^[0-9a-f]{64}$ ]]; then
  echo "No SHA-256 digest published for ${JMS_TARBALL}; leaving the running stack untouched." >&2
  exit 1
fi

JMS_UPDATE_TMP="$(mktemp -d)"
# Capture the exit code BEFORE removing the temp dir: chaining
# 'rm -rf ...; jms_update_on_exit' in a trap string would let rm's
# success status mask the real failure (no restart, exit 0).
jms_update_cleanup_tmp() {
  local ec=$?
  set +e
  rm -rf "$JMS_UPDATE_TMP"
  if [[ "$ec" -ne 0 && "${_jms_updater_stopped:-0}" == "1" ]]; then
    systemctl start jumpserver >/dev/null 2>&1 || true
  fi
  exit "$ec"
}
trap jms_update_cleanup_tmp EXIT
echo "Downloading JumpServer ${JMS_LATEST} installer"
if ! curl -fsSL "${JMS_CURL_OPTS[@]}" -o "${JMS_UPDATE_TMP}/${JMS_TARBALL}" \
  "https://github.com/jumpserver/installer/releases/download/${JMS_LATEST}/${JMS_TARBALL}"; then
  echo "Download of ${JMS_TARBALL} failed; leaving the running stack untouched." >&2
  exit 1
fi
if ! echo "${JMS_DIGEST}  ${JMS_UPDATE_TMP}/${JMS_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
  echo "Checksum verification failed for ${JMS_TARBALL}; leaving the running stack untouched." >&2
  exit 1
fi
if ! tar -xzf "${JMS_UPDATE_TMP}/${JMS_TARBALL}" -C "$JMS_UPDATE_TMP"; then
  echo "Failed to extract ${JMS_TARBALL}; leaving the running stack untouched." >&2
  exit 1
fi
JMS_NEW_DIR="/opt/jumpserver-installer-${JMS_LATEST}"
JMS_OLD_DIR="/opt/jumpserver-installer-${JMS_CURRENT}"
for script in jmsctl.sh scripts/7_upgrade.sh; do
  if ! bash -n "${JMS_UPDATE_TMP}/jumpserver-installer-${JMS_LATEST}/${script}"; then
    echo "Installer script ${script} failed its syntax check; leaving the running stack untouched." >&2
    exit 1
  fi
done
echo "Verified JumpServer ${JMS_LATEST} installer"

# Verified and staged: now it is safe to stop the running stack.
_jms_updater_stopped=0
echo "Stopping JumpServer service"
if ! systemctl stop jumpserver; then
  echo "Failed to stop the JumpServer service; aborting the update." >&2
  exit 1
fi
_jms_updater_stopped=1

rm -rf "$JMS_NEW_DIR"
mkdir -p "$JMS_NEW_DIR"
cp -a "${JMS_UPDATE_TMP}/jumpserver-installer-${JMS_LATEST}/." "$JMS_NEW_DIR/" || {
  echo "Failed to stage the ${JMS_LATEST} installer!" >&2
  exit 1
}
# Normalize the new tree's templates before upgrade renders them:
# upstream memlock/unlimited ulimits cannot be granted by nested
# runc in this LXC (see install script header). The generated stack
# is re-normalized by the service's ExecStartPre on start.
if [[ -x /usr/local/bin/jumpserver-normalize-limits ]]; then
  /usr/local/bin/jumpserver-normalize-limits "$JMS_NEW_DIR" || true
fi
rm -rf "$JMS_UPDATE_TMP"
trap jms_update_on_exit EXIT

# Point the current-installer link at the new tree, then run upstream's
# upgrade from it (backs up the database and config before migrating).
if [[ -d "$JMS_CURRENT_LINK" && ! -L "$JMS_CURRENT_LINK" ]]; then
  echo "Unexpected non-symlink at ${JMS_CURRENT_LINK}; refusing to guess the layout." >&2
  exit 1
fi
mkdir -p "$(dirname "$JMS_CURRENT_LINK")"
ln -sfn "$JMS_NEW_DIR" "$JMS_CURRENT_LINK"
# The systemd wrapper follows the current-installer link so the new
# tree is the one started below and on boot.
sed -i "s|^ExecStart=.*jmsctl.sh start\$|ExecStart=/opt/current/installer/jmsctl.sh start|" /etc/systemd/system/jumpserver.service
sed -i "s|^ExecStop=.*jmsctl.sh stop\$|ExecStop=/opt/current/installer/jmsctl.sh stop|" /etc/systemd/system/jumpserver.service
systemctl daemon-reload

echo "Upgrading JumpServer $JMS_CURRENT -> $JMS_LATEST"
if ! (cd "$JMS_NEW_DIR" && AUTO_INSTALL=1 ./jmsctl.sh upgrade); then
  echo "JumpServer upgrade to ${JMS_LATEST} failed!" >&2
  echo "The previous installer tree is kept at ${JMS_OLD_DIR}; restoring it and restarting." >&2
  echo "If the database schema was already migrated, restore the pre-upgrade backup from the volume db_backup directory before downgrading." >&2
  if [[ -d "$JMS_OLD_DIR" ]]; then
    ln -sfn "$JMS_OLD_DIR" "$JMS_CURRENT_LINK"
    sed -i "s|^ExecStart=.*jmsctl.sh start\$|ExecStart=/opt/current/installer/jmsctl.sh start|" /etc/systemd/system/jumpserver.service
    sed -i "s|^ExecStop=.*jmsctl.sh stop\$|ExecStop=/opt/current/installer/jmsctl.sh stop|" /etc/systemd/system/jumpserver.service
    systemctl daemon-reload
  fi
  exit 1
fi

# Old tree is no longer needed once the new version is in place.
if [[ "$JMS_NEW_DIR" != "$JMS_OLD_DIR" && -d "$JMS_OLD_DIR" ]]; then
  rm -rf "$JMS_OLD_DIR"
fi
chmod 600 "$JMS_CONFIG_FILE"
echo "JumpServer updated to ${JMS_LATEST}"
EOF
chmod 755 /usr/local/bin/jumpserver-update
bash -n /usr/local/bin/jumpserver-update || {
  msg_error "JumpServer updater failed its syntax check!"
  exit 1
}
msg_ok "Installed JumpServer Updater"

# systemd wrapper around upstream's jmsctl: enables the whole Compose
# stack on boot and stops it cleanly on shutdown. The Exec lines follow
# the /opt/current/installer link so /usr/bin/update can roll the
# installer tree forward without rewriting the unit.
msg_info "Enabling JumpServer Service"
mkdir -p /opt/current
ln -sfn "$JUMPSERVER_DIR" /opt/current/installer
cat >/etc/systemd/system/jumpserver.service <<EOF
[Unit]
Description=JumpServer PAM (Docker Compose stack via jmsctl)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
WorkingDirectory=/opt/current/installer
# Re-normalize compose limits on every start: if jmsctl re-renders
# the stack from templates it restores upstream's memlock ulimits,
# which nested runc cannot grant (see install header note). The
# leading '-' keeps a normalizer hiccup from masking a good start.
ExecStartPre=-/usr/local/bin/jumpserver-normalize-limits /opt/jumpserver
ExecStart=/opt/current/installer/jmsctl.sh start
ExecStop=/opt/current/installer/jmsctl.sh stop
TimeoutStartSec=900
TimeoutStopSec=300
RemainAfterExit=yes
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now jumpserver.service || {
  msg_error "Failed to enable the JumpServer service!"
  exit 1
}
msg_ok "Enabled JumpServer Service"

# Bounded readiness probe: the web container publishes port 80
# (redirects to HTTPS in the CE stack). First boot also runs the
# database init/migration, so allow longer than a plain container start.
msg_info "Waiting for JumpServer Web UI"
jms_web_ready=0
jms_deadline=$((SECONDS + 600))
while ((SECONDS < jms_deadline)); do
  if (exec 3<>"/dev/tcp/127.0.0.1/80") 2>/dev/null; then
    jms_web_ready=1
    break
  fi
  sleep 5
done
if [[ "$jms_web_ready" -ne 1 ]]; then
  msg_error "JumpServer web port 80 did not open; check: journalctl -u jumpserver -n 100"
  exit 1
fi
msg_ok "JumpServer Web UI is reachable"

motd_ssh
customize
cleanup_lxc
