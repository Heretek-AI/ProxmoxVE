#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eikowagenknecht/lootscraper

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. LootScraper 2.x is published as the
# official eikowagenknecht/lootscraper Docker image (there are no release
# binaries or pip packages to install natively; the old Python 1.x line
# lives on the legacy-python branch), so this installer deploys that
# image with Docker Compose inside the LXC, following upstream's Docker
# docs: persist the data directory at /data
# (docker run -v "${PWD}/data:/data" eikowagenknecht/lootscraper).
# Upstream publishes no docker-compose.yml in the repository, so the
# compose file below is written here to mirror the documented run
# command. The image exposes no port - LootScraper serves no HTTP
# server; it scrapes on internal schedules and writes RSS/HTML feed
# files into /data, so no port is published.
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the Docker Hub manifest digest for tag 2.15.3 (re-verify
# against https://hub.docker.com/v2/repositories/eikowagenknecht/lootscraper/tags/2.15.3
# before bumping).
LOOTSCRAPER_VERSION="2.15.3"
LOOTSCRAPER_DIGEST="sha256:045a7ff7210c38888a614403616b4d630cca502c532ab355fa04c1eba86949ed"
LOOTSCRAPER_DIR="/opt/lootscraper"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing LootScraper ${LOOTSCRAPER_VERSION}"
install -d -m 0755 "$LOOTSCRAPER_DIR" "${LOOTSCRAPER_DIR}/data"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/lootscraper.sh. It holds no secrets.
{
  printf 'LOOTSCRAPER_VERSION=%s\n' "$LOOTSCRAPER_VERSION"
  printf 'LOOTSCRAPER_DIGEST=%s\n' "$LOOTSCRAPER_DIGEST"
} >"${LOOTSCRAPER_DIR}/.env"
chmod 0644 "${LOOTSCRAPER_DIR}/.env"

cat >"${LOOTSCRAPER_DIR}/docker-compose.yml" <<'EOF'
services:
  lootscraper:
    image: eikowagenknecht/lootscraper:${LOOTSCRAPER_VERSION}@${LOOTSCRAPER_DIGEST}
    container_name: lootscraper
    restart: unless-stopped
    volumes:
      - /opt/lootscraper/data:/data
EOF
chmod 0644 "${LOOTSCRAPER_DIR}/docker-compose.yml"
msg_ok "Installed LootScraper ${LOOTSCRAPER_VERSION}"

# Seed the configuration LootScraper would otherwise create from its
# bundled template on first start. Upstream's default template ships
# with every action disabled, which leaves a container that does
# nothing, so this seed mirrors that template exactly (same keys -
# upstream rejects unknown config fields) with the three local actions
# scrapeOffers/scrapeInfo/generateFeed enabled. Telegram/Discord bot
# tokens and FTP uploads stay disabled with empty credentials; edit
# /opt/lootscraper/data/config.yaml (mode 0600, it will hold the bot
# tokens) and restart lootscraper to enable them. The feed URL prefix
# defaults to this container's IP because generated feeds embed it in
# channel link/id fields; correct it in config.yaml if the feeds are
# served under a different host name. An existing config is never
# overwritten.
if [[ ! -f "${LOOTSCRAPER_DIR}/data/config.yaml" ]]; then
  msg_info "Seeding LootScraper configuration"
  feed_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  [[ "$feed_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || feed_ip="127.0.0.1"
  cat >"${LOOTSCRAPER_DIR}/data/config.yaml" <<EOF
common:
  databaseFile: loot.db
  feedFilePrefix: lootscraper
  logFile: lootscraper-%DATE%
  logLevel: INFO
browser:
  timeoutSeconds: 5
  headless: true
  loadImages: false
actions:
  scrapeOffers: true
  scrapeInfo: true
  generateFeed: true
  uploadToFtp: false
  telegramBot: false
  discordBot: false
scraper:
  enabledScrapers:
    - AmazonGames
    - AmazonLoot
    - AppRavenGames
    - EpicGamesApi
    - EpicMobileAndroid
    - EpicMobileIos
    - FabAssets
    - GogGames
    - GogAlwaysFree
    - AppAggGames
    - HumbleGames
    - ItchGames
    - SteamGames
    - SteamLoot
    - SteamPointsShop
  infoSources:
    - STEAM
igdb:
  clientId: ""
  clientSecret: ""
feed:
  authorName: "LootScraper"
  authorEmail: "lootscraper@example.com"
  authorWeb: "http://${feed_ip}/"
  urlPrefix: "http://${feed_ip}/"
  urlAlternate: "http://${feed_ip}/"
  idPrefix: "http://${feed_ip}/"
ftp:
  host: ""
  user: ""
  password: ""
telegram:
  logLevel: ERROR
  accessToken: ""
  botOwnerUserId: 0
  botLogChatId: 0
  dropPendingMessages: false
discord:
  botToken: ""
  guildId: ""
  adminRoleId: ""
  channelPrefix: ""
  categoryName: "Free Games"
EOF
  chmod 0600 "${LOOTSCRAPER_DIR}/data/config.yaml"
  msg_ok "Seeded LootScraper configuration"
fi

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/lootscraper.service <<'EOF'
[Unit]
Description=LootScraper free-game feed scraper (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/lootscraper
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling LootScraper Docker Image"
cd "$LOOTSCRAPER_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled LootScraper Docker Image"

msg_info "Starting LootScraper Service"
$STD systemctl enable --now lootscraper
msg_ok "Started LootScraper Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. LootScraper serves
# no HTTP port to probe, so wait (bounded by an overall deadline, each
# probe by its own timeouts) until the container is running, its
# SQLite database exists in /opt/lootscraper/data, and its own startup
# log line has appeared, before claiming success.
msg_info "Waiting for LootScraper to start"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if [[ -f "${LOOTSCRAPER_DIR}/data/loot.db" ]] &&
    docker logs lootscraper 2>/dev/null | grep -q "Starting lootscraper"; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "LootScraper did not become ready (check: journalctl -u lootscraper -n 50 and docker logs lootscraper)"
  exit 1
fi
msg_ok "LootScraper is ready"

motd_ssh
customize
cleanup_lxc
