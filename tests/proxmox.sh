#!/usr/bin/env bash
# What .github/workflows/proxmox-test.yml runs on a throwaway Proxmox VE.
set -euo pipefail
export PYTHONUNBUFFERED=1  # keep our messages and the errors in order

python3 tests/proxmox.py

# Every real app: downloaded, installed, and still there after a restart.
for recipe in apps/*/app.toml; do
  app="$(basename "$(dirname "$recipe")")"
  if grep -q '^gpu = true' "$recipe" && [[ ! -e /dev/kfd ]]; then
    echo "$app needs a graphics card, so only its download is checked here"
    python3 -c 'import sys, tempfile, heretek; heretek.download(heretek.load(sys.argv[1]), tempfile.mkdtemp())' "$app"
    continue
  fi
  id="$(pvesh get /cluster/nextid)"
  python3 heretek.py install "$app" --storage local
  pct reboot "$id"
  python3 heretek.py check "$id"
  pct stop "$id"
  pct destroy "$id"
done
