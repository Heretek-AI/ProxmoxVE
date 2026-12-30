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
