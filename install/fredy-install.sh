#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/orangecoding/fredy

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
  fonts-freefont-ttf \
  fonts-ipafont-gothic \
  fonts-liberation \
  fonts-noto-color-emoji \
  fonts-tlwg-loma-otf \
  fonts-unifont \
  fonts-wqy-zenhei \
  git \
  libasound2t64 \
  libatk-bridge2.0-0t64 \
  libatk1.0-0t64 \
  libcups2t64 \
  libdbus-1-3 \
  libdrm2 \
  libegl1 \
  libgbm1 \
  libgtk-3-0t64 \
  libnspr4 \
  libnss3 \
  libx11-xcb1 \
  libxcomposite1 \
  libxdamage1 \
  libxrandr2 \
  xz-utils \
  xdg-utils
msg_ok "Installed Dependencies"

msg_info "Installing Build Tools"
$STD apt-get install -y \
  build-essential \
  python3
msg_ok "Installed Build Tools"

NODE_VERSION="24" NODE_MODULE="yarn" setup_nodejs

msg_info "Creating Fredy User"
if ! id fredy >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/fredy --create-home --shell /usr/sbin/nologin fredy
fi
mkdir -p /var/lib/fredy/db /var/lib/fredy/conf /var/lib/fredy/.cache
chown -R fredy:fredy /var/lib/fredy
chmod 0750 /var/lib/fredy
msg_ok "Created Fredy User"

msg_info "Installing Fredy"
fredy_version="${var_fredy_version:-latest}"
if [[ "${fredy_version}" != "latest" ]]; then
  fredy_version="${fredy_version#v}"
fi
fetch_and_deploy_gh_release "fredy" "orangecoding/fredy" "tarball" "${fredy_version}" "/opt/fredy"
msg_ok "Installed Fredy"

# Fredy resolves its SQLite directory as <cwd>/<sqlitepath without leading
# slash>, so with WorkingDirectory=/opt/fredy a config of "/db" lands on
# /opt/fredy/db. The Docker image symlinks /fredy/db -> /db and
# /fredy/conf -> /conf; mirror that layout so /var/lib/fredy holds the real
# database and config across updates.
msg_info "Linking Fredy Data Directories"
if [[ -d /opt/fredy/db && ! -L /opt/fredy/db ]]; then
  shopt -s nullglob dotglob
  db_entries=(/opt/fredy/db/*)
  shopt -u nullglob dotglob
  db_has_data=0
  for db_entry in "${db_entries[@]}"; do
    if [[ "${db_entry##*/}" != ".gitkeep" ]]; then
      db_has_data=1
      break
    fi
  done
  if [[ "${db_has_data}" -eq 1 ]]; then
    cp -a /opt/fredy/db/. /var/lib/fredy/db/ || {
      msg_error "Failed to move existing Fredy database into /var/lib/fredy/db"
      exit 1
    }
  fi
  rm -rf /opt/fredy/db
fi
if [[ -d /opt/fredy/conf && ! -L /opt/fredy/conf ]]; then
  if [[ -n "$(ls -A /opt/fredy/conf 2>/dev/null)" ]]; then
    cp -a /opt/fredy/conf/. /var/lib/fredy/conf/ || {
      msg_error "Failed to move existing Fredy config into /var/lib/fredy/conf"
      exit 1
    }
  fi
  rm -rf /opt/fredy/conf
fi
if [[ ! -e /opt/fredy/db && ! -L /opt/fredy/db ]]; then
  ln -s /var/lib/fredy/db /opt/fredy/db
fi
if [[ ! -e /opt/fredy/conf && ! -L /opt/fredy/conf ]]; then
  ln -s /var/lib/fredy/conf /opt/fredy/conf
fi
mkdir -p /var/lib/fredy/db /var/lib/fredy/conf
# Upstream ships conf/config.json with {"sqlitepath":"/db"} and recreates it
# with that default when missing; write it explicitly so a fresh install
# never depends on the tarball carrying it.
if [[ ! -f /var/lib/fredy/conf/config.json ]]; then
  printf '%s\n' '{"sqlitepath":"/db"}' >/var/lib/fredy/conf/config.json
fi
chown -R fredy:fredy /var/lib/fredy
chmod 0644 /var/lib/fredy/conf/config.json
msg_ok "Linked Fredy Data Directories"

msg_info "Building Fredy (Patience)"
cd /opt/fredy || exit 1
$STD yarn install --frozen-lockfile --network-timeout 600000
$STD yarn build:frontend
msg_ok "Built Fredy"

msg_info "Purging Build Tools"
$STD apt-get purge -y python3 make g++
$STD apt-get autoremove -y
msg_ok "Purged Build Tools"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/fredy.service
[Unit]
Description=Fredy (self-hosted real estate finder)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=fredy
Group=fredy
Environment=NODE_ENV=production
Environment=HOME=/var/lib/fredy
Environment=XDG_CACHE_HOME=/var/lib/fredy/.cache
WorkingDirectory=/opt/fredy
ExecStart=/usr/bin/node index.js
Restart=on-failure
RestartSec=5
ReadWritePaths=/var/lib/fredy
CapabilityBoundingSet=
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateTmp=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now fredy
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
