#!/usr/bin/env bash
# What .github/workflows/proxmox-test.yml runs on a throwaway Proxmox VE.
set -euo pipefail
export PYTHONUNBUFFERED=1  # keep our messages and the errors in order

python3 tests/proxmox.py

# An update whose database never gets healthy. Docker leaves that database running, so this
# shows that the old data comes back all the same.
break_blinko() {
  local id="$1" copy
  copy="$(mktemp -d)"
  cp -R heretek.py apps "$copy"
  sed -i 's/^patience = .*/patience = 90/' "$copy/apps/blinko/app.toml"
  sed -i 's/"CMD", "pg_isready".*/"CMD", "false"]/; s/retries: .*/retries: 2/' "$copy/apps/blinko/compose.yaml"
  local ask=(pct exec "$id" -- docker exec blinko-database-1 psql -U blinko -tAc)
  "${ask[@]}" "create table proof as select 'kept' as note"
  if python3 "$copy/heretek.py" update "$id"; then
    echo "FAILED: a broken Blinko was reported as updated" && exit 1
  fi
  python3 heretek.py check "$id"
  [[ "$("${ask[@]}" "select note from proof")" == kept ]]
  echo "ok: a broken update of Blinko brings the old database back"
}

# What people have now.
published="$(mktemp -d)"
curl -fsSL --proto '=https' --retry 3 https://github.com/Heretek-AI/ProxmoxVE/archive/refs/heads/main.tar.gz |
  tar -xz -C "$published" --strip-components=1 --wildcards '*/heretek.py' 'ProxmoxVE-main/apps/*'

# Every real app: installed, still there after a restart, and updated from what people have now.
for recipe in apps/*/app.toml; do
  app="$(basename "$(dirname "$recipe")")"
  if grep -q '^gpu = true' "$recipe" && [[ ! -e /dev/kfd ]]; then
    echo "$app needs a graphics card, so only its download is checked here"
    python3 -c 'import sys, tempfile, heretek; heretek.download(heretek.load(sys.argv[1]), tempfile.mkdtemp())' "$app"
    continue
  fi
  id="$(pvesh get /cluster/nextid)"
  from=.
  if [[ -f "$published/$recipe" ]] && ! diff -rq "$published/apps/$app" "apps/$app"; then from="$published"; fi
  python3 "$from/heretek.py" install "$app" --storage local
  pct reboot "$id"
  python3 heretek.py check "$id"

  # Nothing newer than what people have: call it older, so that it still gets updated.
  [[ "$from" != . ]] || pct exec "$id" -- sh -euc "
    old=\$(readlink /opt/$app/current)
    mv /opt/$app/\$old /opt/$app/older
    ln -sfn older /opt/$app/current
    sed -i \"s/\$old/older/\" /etc/heretek.json"
  python3 heretek.py update "$id"
  python3 heretek.py check "$id"
  pct exec "$id" -- sh -euc "
    test \"\$(ls /opt/$app)\" = \"\$(printf '%s\\ncurrent' \"\$(readlink /opt/$app/current)\")\"
    ! grep older /etc/heretek.json"
  [[ "$app" != blinko ]] || break_blinko "$id"
  pct stop "$id"
  pct destroy "$id"
done
