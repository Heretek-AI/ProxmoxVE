#!/usr/bin/env bash
set -ux

if [ ! -r /etc/pve/storage.cfg ]; then
  cat > /etc/pve/storage.cfg <<'EOF'
dir: local
	path /var/lib/vz
	content iso,vztmpl,backup,rootdir
	prune-backups keep-all=1
EOF
fi

pveam update >/dev/null
template="$(pveam available --section system | awk '/debian-13-standard.*amd64/ {print $2}' | tail -n 1)"
pveam download local "$template" >/dev/null
pct create 200 "local:vztmpl/$template" --unprivileged 1 --memory 512 --rootfs local:8 \
  --net0 name=eth0,bridge=vmbr0,ip=dhcp --features nesting=1
pct start 200
sleep 8
pct exec 200 -- bash -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates'

pct exec 200 -- bash -c 'set -x; ip -4 addr; ip route; cat /etc/resolv.conf; env | grep -i proxy || true; getent ahosts api.github.com | head -4; curl -4 -v --connect-timeout 10 --max-time 20 https://api.github.com/ -o /dev/null; echo curl_api_before=$?; curl -4 -sS --connect-timeout 10 --max-time 20 https://deb.debian.org/ -o /dev/null; echo curl_deb_before=$?'
pct exec 200 -- bash -c 'DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq'
pct exec 200 -- bash -c 'set -x; ip -4 addr; ip route; cat /etc/resolv.conf; getent ahosts api.github.com | head -4; curl -4 -v --connect-timeout 10 --max-time 20 https://api.github.com/ -o /dev/null; echo curl_api_after=$?; curl -4 -sS --connect-timeout 10 --max-time 20 https://deb.debian.org/ -o /dev/null; echo curl_deb_after=$?'
pct stop 200 || true
