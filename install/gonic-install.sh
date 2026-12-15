#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sentriz/gonic

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y ffmpeg
msg_ok "Installed Dependencies"

case "$(uname -m)" in
x86_64 | amd64) GONIC_ARCH="amd64" ;;
aarch64 | arm64) GONIC_ARCH="arm64" ;;
i386 | i486 | i586 | i686) GONIC_ARCH="386" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Gonic"
fetch_and_deploy_gh_release "gonic" "sentriz/gonic" "singlefile" "latest" "/usr/local/bin" "gonic-linux-${GONIC_ARCH}-v*"
chmod +x /usr/local/bin/gonic
msg_ok "Installed Gonic"

msg_info "Creating Gonic User"
$STD adduser --system --no-create-home --group gonic
msg_ok "Created Gonic User"

prompt="${var_gonic_music_path:-}"
# read returns non-zero on EOF (non-interactive stdin); tolerate it so the
# default applies instead of aborting the unattended install under set -e.
[[ -n "$prompt" ]] || read -r -p "${TAB3}Music directory (default: /srv/audio/music): " prompt || true
GONIC_MUSIC_PATH="${prompt:-/srv/audio/music}"
if [[ "$GONIC_MUSIC_PATH" != /* ]]; then
  msg_warn "Music path must be absolute; using /srv/audio/music"
  GONIC_MUSIC_PATH="/srv/audio/music"
fi
# Gonic's config parser expands $VAR references in values (flagconf), so a
# literal dollar sign would be rewritten (e.g. /srv/AC$DC -> /srv/AC),
# whitespace would split the config line, and `->` is parsed as the
# ALIAS->PATH separator (e.g. /srv/music->/tmp would scan /tmp instead of
# the literal directory created below). Only pass through paths that
# survive the config file unchanged.
if [[ "$GONIC_MUSIC_PATH" == *'$'* || "$GONIC_MUSIC_PATH" =~ [[:space:]] || "$GONIC_MUSIC_PATH" == *'->'* ]]; then
  msg_warn "Music path must not contain a dollar sign, whitespace or the -> alias separator; using /srv/audio/music"
  GONIC_MUSIC_PATH="/srv/audio/music"
fi

msg_info "Creating Directories"
mkdir -p /etc/gonic /var/lib/gonic /var/cache/gonic "$GONIC_MUSIC_PATH" /srv/audio/podcasts /srv/audio/playlists
chown -R gonic:gonic /var/lib/gonic /var/cache/gonic /srv/audio/podcasts /srv/audio/playlists
msg_ok "Created Directories"

msg_info "Creating Configuration"
cat <<EOF >/etc/gonic/config
# Gonic system-wide configuration. See the wiki for all options.
listen-addr 0.0.0.0:4747
db-path /var/lib/gonic/gonic.db
music-path $GONIC_MUSIC_PATH
podcast-path /srv/audio/podcasts
playlists-path /srv/audio/playlists
cache-path /var/cache/gonic
EOF
msg_ok "Created Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/gonic.service
[Unit]
Description=Gonic Music Server
After=network.target

[Service]
Type=simple
User=gonic
Group=gonic
StateDirectory=gonic
CacheDirectory=gonic
ExecStart=/usr/local/bin/gonic -config-path /etc/gonic/config
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

# Gonic seeds a privileged admin/admin account on first start. Replace it
# with a generated password through a temporary loopback-only instance
# before the service is enabled, so the well-known default credential is
# never reachable from the network. The generated password is stored in
# /root/gonic-bootstrap-password (mode 0600) for the operator to use once.
bootstrap_dir=""
bootstrap_pid=""
bootstrap_had_db=0
[[ -f /var/lib/gonic/gonic.db ]] && bootstrap_had_db=1
gonic_bootstrap_stop() {
  [[ -n "${bootstrap_pid:-}" ]] || return 0
  pkill -TERM -P "$bootstrap_pid" 2>/dev/null || true
  kill "$bootstrap_pid" 2>/dev/null || true
  wait "$bootstrap_pid" 2>/dev/null || true
  bootstrap_pid=""
}
gonic_bootstrap_fail() {
  gonic_bootstrap_stop
  # A fresh bootstrap that fails leaves a database seeded with the
  # well-known admin/admin account behind. Remove it (and its WAL/SHM
  # sidecars) so a rerun starts from a clean slate instead of treating
  # the leftover as completed credential setup and enabling the
  # default password. A pre-existing database is never deleted here:
  # only this run's fresh seed is rolled back.
  if [[ "${bootstrap_had_db:-0}" -ne 1 ]]; then
    rm -f /var/lib/gonic/gonic.db /var/lib/gonic/gonic.db-wal /var/lib/gonic/gonic.db-shm
  fi
  msg_error "Failed to set the initial Gonic admin password (see ${bootstrap_dir}/server.log); the service was not enabled"
  exit 1
}

msg_info "Setting Initial Admin Password"
# Whether a database existed before this run (recorded above as
# bootstrap_had_db) decides how the temporary instance is used. A
# pre-existing database must prove its credentials are not still the
# seeded admin/admin default before it is kept: on a rerun after a
# failed bootstrap the leftover database would otherwise be enabled
# with the well-known password. (A failed fresh bootstrap now removes
# its own seed via gonic_bootstrap_fail, but a hard kill can still
# leave one behind, hence the probe rather than a blind skip.)
if [[ $bootstrap_had_db -ne 1 ]]; then
  GONIC_BOOTSTRAP_PASSWORD="$(openssl rand -hex 24)"
fi
bootstrap_dir="$(mktemp -d)"
chmod 755 "$bootstrap_dir"
sed 's|^listen-addr .*|listen-addr 127.0.0.1:4747|' /etc/gonic/config >"$bootstrap_dir/config"
chown gonic:gonic "$bootstrap_dir/config"
runuser -u gonic -- /usr/local/bin/gonic -config-path "$bootstrap_dir/config" >"$bootstrap_dir/server.log" 2>&1 &
bootstrap_pid=$!
ready=0
for _try in $(seq 1 30); do
  if curl -fsS -o /dev/null http://127.0.0.1:4747/admin/login 2>/dev/null; then
    ready=1
    break
  fi
  sleep 1
done
[[ $ready -eq 1 ]] || gonic_bootstrap_fail

login_location=$(curl -s -o /dev/null -w '%{redirect_url}' -c "$bootstrap_dir/cookies" \
  --data-urlencode "username=admin" --data-urlencode "password=admin" \
  http://127.0.0.1:4747/admin/login_do) || gonic_bootstrap_fail

if [[ $bootstrap_had_db -eq 1 ]]; then
  # The default login still works on the pre-existing database: its
  # credentials were never replaced, so stop the temporary instance
  # and fail closed instead of enabling the seeded admin/admin.
  if [[ "$login_location" == */admin/home ]]; then
    gonic_bootstrap_stop
    rm -rf "$bootstrap_dir"
    bootstrap_dir=""
    msg_error "Existing Gonic database still uses the seeded admin/admin password; refusing to enable the service - stop any running Gonic, remove /var/lib/gonic/gonic.db (and its -wal/-shm sidecars) and re-run the installer, or change the admin password and re-run"
    exit 1
  fi
  gonic_bootstrap_stop
  rm -rf "$bootstrap_dir"
  bootstrap_dir=""
  msg_ok "Existing Gonic database found; keeping its admin credentials"
else
  [[ "$login_location" == */admin/home ]] || gonic_bootstrap_fail

  curl -s -o /dev/null -b "$bootstrap_dir/cookies" -c "$bootstrap_dir/cookies" \
    --data-urlencode "password_one=${GONIC_BOOTSTRAP_PASSWORD}" \
    --data-urlencode "password_two=${GONIC_BOOTSTRAP_PASSWORD}" \
    "http://127.0.0.1:4747/admin/change_password_do?user=admin" || gonic_bootstrap_fail

  verify_location=$(curl -s -o /dev/null -w '%{redirect_url}' -c "$bootstrap_dir/verify-cookies" \
    --data-urlencode "username=admin" --data-urlencode "password=${GONIC_BOOTSTRAP_PASSWORD}" \
    http://127.0.0.1:4747/admin/login_do) || gonic_bootstrap_fail
  [[ "$verify_location" == */admin/home ]] || gonic_bootstrap_fail

  gonic_bootstrap_stop
  install -m 600 /dev/null /root/gonic-bootstrap-password
  printf 'username: admin\npassword: %s\n' "$GONIC_BOOTSTRAP_PASSWORD" >/root/gonic-bootstrap-password
  unset GONIC_BOOTSTRAP_PASSWORD
  rm -rf "$bootstrap_dir"
  bootstrap_dir=""
  msg_ok "Generated a unique admin password in /root/gonic-bootstrap-password (mode 0600); sign in, change it, then delete that file"
fi

systemctl daemon-reload
systemctl enable -q --now gonic
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
