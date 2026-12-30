#!/usr/bin/env bash
set -uxo pipefail

pveversion
id
ls -la /etc/pve || true
stat /etc/pve/storage.cfg || true
findmnt /etc/pve || true
pvesm status || true
pvesh get /storage --output-format json-pretty || true
pvesh get /storage/local --output-format json-pretty || true
pvecm status || true
systemctl is-active pve-cluster || true
journalctl -u pve-cluster -n 80 --no-pager || true
cat /etc/pve/storage.cfg || true
if [ ! -r /etc/pve/storage.cfg ]; then
  cat > /etc/pve/storage.cfg <<'EOF'
dir: local
	path /var/lib/vz
	content iso,vztmpl,backup,rootdir
	prune-backups keep-all=1
EOF
fi
ls -la /etc/pve/storage.cfg
cat /etc/pve/storage.cfg
pvesm status -content rootdir
pvesm status -content vztmpl
pvesh get /storage --output-format json-pretty
