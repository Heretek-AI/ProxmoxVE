#!/usr/bin/env bash
# What .github/workflows/proxmox-test.yml runs on a throwaway Proxmox VE.
#   tests/proxmox.sh heretek.py   the installer itself, with a stand-in app
#   tests/proxmox.sh APP          one real app: install, restart, update, and an update that fails
set -euo pipefail
export PYTHONUNBUFFERED=1  # keep our messages and the errors in order

app="$1"
recipe="apps/$app/app.toml"

if [[ "$app" == heretek.py ]]; then
  exec python3 tests/proxmox.py
elif grep -q '^gpu = true' "$recipe" && [[ ! -e /dev/kfd ]]; then
  echo "$app needs a graphics card, so only its download is checked here"
  exec python3 -c 'import sys, tempfile, heretek; heretek.download(heretek.load(sys.argv[1]), tempfile.mkdtemp())' "$app"
fi

in_app() {
  local command="$1"
  pct exec "$id" -- sh -euc "$command"
}

# Give the version in the container another name, so that it gets updated once more.
call_it_older() {
  in_app "
    old=\$(readlink /opt/$app/current)
    mv /opt/$app/\$old /opt/$app/older
    ln -sfn older /opt/$app/current
    sed -i \"s/\$old/older/\" /etc/heretek.json"
}

# A copy of this version that never answers, for updates that have to fail.
broken_copy() {
  local copy
  copy="$(mktemp -d)"
  cp -R heretek.py apps "$copy"
  sed -i 's/^patience = .*//; s|^check = .*|check = "http:9/"\npatience = 60|' "$copy/$recipe"
  echo "$copy"
}

must_fail() {
  local copy="$1"
  if python3 "$copy/heretek.py" update "$id"; then
    echo "FAILED: a broken $app was reported as updated" && exit 1
  fi
  python3 heretek.py check "$id"
}

# What people have now.
published="$(mktemp -d)"
curl -fsSL --proto '=https' --retry 3 https://github.com/Heretek-AI/ProxmoxVE/archive/refs/heads/main.tar.gz |
  tar -xz -C "$published" --strip-components=1 --wildcards '*/heretek.py' 'ProxmoxVE-main/apps/*'

id="$(pvesh get /cluster/nextid)"
from=.
if [[ -f "$published/$recipe" ]] && ! diff -rq "$published/apps/$app" "apps/$app"; then from="$published"; fi
python3 "$from/heretek.py" install "$app" --storage local
pct reboot "$id"
python3 heretek.py check "$id"
echo "ok: $app was installed and survives a restart"

# Nothing newer than what people have: call it older, so that it still gets updated.
[[ "$from" != . ]] || call_it_older
python3 heretek.py update "$id"
python3 heretek.py check "$id"
in_app "
  test \"\$(ls /opt/$app)\" = \"\$(printf '%s\\ncurrent' \"\$(readlink /opt/$app/current)\")\"
  ! grep older /etc/heretek.json"
echo "ok: $app was updated"

# An update that never answers, and that spoils the data as soon as it runs.
data="$(python3 -c 'import sys, heretek; print(heretek.load(sys.argv[1])["data"][-1])' "$app")"
call_it_older
in_app "
  echo kept >$data/proof
  nohup sh -c 'while [ \"\$(readlink /opt/$app/current)\" = older ]; do sleep 0.2; done
    echo spoiled >$data/proof; touch /root/spoiled' </dev/null >/dev/null 2>&1 &"
must_fail "$(broken_copy)"
in_app "
  test -f /root/spoiled
  test \"\$(cat $data/proof)\" = kept
  rm $data/proof
  test \"\$(readlink /opt/$app/current)\" = older"
echo "ok: after a failed update, $app runs again with its old data"

# An update whose database never gets healthy. Docker leaves that database running, so this
# shows that the old data comes back all the same.
if [[ "$app" == voidauth ]]; then
  copy="$(broken_copy)"
  sed -i 's/"CMD", "pg_isready".*/"CMD", "false"]/; s/retries: .*/retries: 2/' "$copy/apps/voidauth/compose.yaml"
  ask=(pct exec "$id" -- docker exec voidauth-database-1 psql -U voidauth -tAc)
  "${ask[@]}" "create table proof as select 'kept' as note"
  must_fail "$copy"
  [[ "$("${ask[@]}" "select note from proof")" == kept ]]
  echo "ok: a broken update of VoidAuth brings the old database back"
fi
