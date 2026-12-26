#!/usr/bin/env bash
# Deploy Heretek software factory code & systemd units across all 4 nodes:
#   LXC 150 (factory-core):  factory-orchestrator, factory-gh-api-cache
#   LXC 151 (factory-agent): factory-agent-worker
#   VM  152 (pve-test-fast): factory-worker
#   VM  153 (pve-test-slow): factory-worker
#
# Can be executed either from the Proxmox host (evileye, using pct + ssh via 150)
# or directly from LXC 150 (using ssh to 151/152/153).

set -euo pipefail

REPO_URL="${FACTORY_REPO_URL:-https://github.com/Heretek-AI/ProxmoxVE.git}"
SOURCE_DIR=""
SKIP_REPO_CACHE=0
DRY_RUN=0
TMP_CLONE=""

usage() {
  cat <<'EOF'
Usage: deploy_factory.sh [--source-dir <path>] [--skip-repo-cache] [--dry-run] [-h|--help]

Sync heretek/factory/, heretek/manifest.json, and heretek/dashboard/ from
--source-dir (or a fresh clone of origin/main) to LXC 150, LXC 151, VM 152,
and VM 153, update repo caches, restart services, and verify systemd +
Hatchet Postgres "Worker" active status.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source-dir)
      SOURCE_DIR="${2:-}"
      shift 2
      ;;
    --skip-repo-cache)
      SKIP_REPO_CACHE=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

cleanup() {
  if [[ -n "$TMP_CLONE" && -d "$TMP_CLONE" ]]; then
    rm -rf "$TMP_CLONE"
  fi
}
trap cleanup EXIT

if [[ -z "$SOURCE_DIR" ]]; then
  TMP_CLONE="$(mktemp -d)"
  echo "[deploy] cloning $REPO_URL (main) into $TMP_CLONE"
  git clone --depth 1 --branch main -q "$REPO_URL" "$TMP_CLONE"
  SOURCE_DIR="$TMP_CLONE"
fi

SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd)"
for required in \
  "$SOURCE_DIR/heretek/factory/worker_orchestrator.py" \
  "$SOURCE_DIR/heretek/factory/worker_agent.py" \
  "$SOURCE_DIR/heretek/factory/worker_shard.py" \
  "$SOURCE_DIR/heretek/factory/pregate.py" \
  "$SOURCE_DIR/heretek/factory/factory-agent-worker.service" \
  "$SOURCE_DIR/heretek/factory/factory-orchestrator.service" \
  "$SOURCE_DIR/heretek/factory/pr_reconciler.py" \
  "$SOURCE_DIR/heretek/factory/factory_health.py" \
  "$SOURCE_DIR/heretek/factory/factory-pr-reconciler.service" \
  "$SOURCE_DIR/heretek/factory/factory-pr-reconciler.timer" \
  "$SOURCE_DIR/heretek/factory/factory-health.service.d/10-reconciler.conf" \
  "$SOURCE_DIR/heretek/manifest.json" \
  "$SOURCE_DIR/heretek/dashboard/generate_status.py" \
  "$SOURCE_DIR/ct/ferron.sh" \
  "$SOURCE_DIR/install/ferron-install.sh" \
  "$SOURCE_DIR/frontend/public/json/ferron.json"
do
  if [[ ! -f "$required" ]]; then
    echo "ERROR: missing required file in source dir: $required" >&2
    exit 2
  fi
done

IS_PVE_HOST=0
if command -v pct >/dev/null 2>&1; then
  IS_PVE_HOST=1
fi

run_on_150() {
  if [[ "$IS_PVE_HOST" -eq 1 ]]; then
    pct exec 150 -- bash -lc "$1"
  else
    bash -lc "$1"
  fi
}

run_on_151() {
  if [[ "$IS_PVE_HOST" -eq 1 ]]; then
    pct exec 151 -- bash -lc "$1"
  else
    ssh -o BatchMode=yes factory-agent "$1"
  fi
}

run_on_shard() {
  local host="$1"
  local cmd="$2"
  if [[ "$IS_PVE_HOST" -eq 1 ]]; then
    pct exec 150 -- ssh -i /root/.ssh/id_ed25519_factory -o BatchMode=yes "$host" "$cmd"
  else
    ssh -o BatchMode=yes "$host" "$cmd"
  fi
}

pack_payload_stream() {
  tar -C "$SOURCE_DIR" \
    --exclude='__pycache__' \
    --exclude='.pytest_cache' \
    --exclude='.omk' \
    --exclude='*.pyc' \
    -cf - \
    heretek/factory \
    heretek/manifest.json \
    heretek/dashboard \
    ct/ferron.sh \
    install/ferron-install.sh \
    frontend/public/json/ferron.json
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[deploy] dry-run ok source_dir=$SOURCE_DIR is_pve_host=$IS_PVE_HOST"
  exit 0
fi

echo "[deploy] 1/4 syncing LXC 150 (factory-core)"
run_on_150 "mkdir -p /opt/factory/src /opt/factory/dashboard /opt/factory/.staging"
if [[ "$IS_PVE_HOST" -eq 1 ]]; then
  pack_payload_stream | pct exec 150 -- tar -xf - -C /opt/factory/.staging
else
  pack_payload_stream | tar -xf - -C /opt/factory/.staging
fi
run_on_150 '
  set -euo pipefail
  cp -a /opt/factory/.staging/heretek/factory/. /opt/factory/src/
  mkdir -p /opt/factory/src/reference/ct /opt/factory/src/reference/install /opt/factory/src/reference/frontend/public/json
  cp -a /opt/factory/.staging/ct/ferron.sh /opt/factory/src/reference/ct/ferron.sh
  cp -a /opt/factory/.staging/install/ferron-install.sh /opt/factory/src/reference/install/ferron-install.sh
  cp -a /opt/factory/.staging/frontend/public/json/ferron.json /opt/factory/src/reference/frontend/public/json/ferron.json
  cp -a /opt/factory/.staging/heretek/manifest.json /opt/factory/manifest.json
  cp -a /opt/factory/.staging/heretek/dashboard/. /opt/factory/dashboard/
  cp -a /opt/factory/.staging/heretek/factory/docker-compose.yml /opt/factory/docker-compose.yml
  zot_changed=0
  if [[ ! -f /opt/factory/zot-config.json ]] || ! cmp -s /opt/factory/.staging/heretek/factory/zot-config.json /opt/factory/zot-config.json; then
    zot_changed=1
  fi
  cp -a /opt/factory/.staging/heretek/factory/zot-config.json /opt/factory/zot-config.json
  cp -a /opt/factory/.staging/heretek/factory/factory-gh-api-cache.service /etc/systemd/system/factory-gh-api-cache.service
  cp -a /opt/factory/.staging/heretek/factory/factory-orchestrator.service /etc/systemd/system/factory-orchestrator.service
  cp -a /opt/factory/.staging/heretek/factory/factory-pr-reconciler.service /etc/systemd/system/factory-pr-reconciler.service
  cp -a /opt/factory/.staging/heretek/factory/factory-pr-reconciler.timer /etc/systemd/system/factory-pr-reconciler.timer
  mkdir -p /etc/systemd/system/factory-health.service.d
  cp -a /opt/factory/.staging/heretek/factory/factory-health.service.d/10-reconciler.conf /etc/systemd/system/factory-health.service.d/10-reconciler.conf
  chmod 0755 /opt/factory/src/factory_health.py /opt/factory/src/gh_api_cache.py /opt/factory/src/pregate.py /opt/factory/src/pr_reconciler.py /opt/factory/src/worker_agent.py /opt/factory/src/worker_orchestrator.py /opt/factory/src/worker_shard.py
  rm -rf /opt/factory/.staging
  mkdir -p /opt/factory/reconciler
  systemctl daemon-reload
  systemctl enable --now factory-gh-api-cache.service factory-orchestrator.service
  systemctl enable --now factory-pr-reconciler.timer
  systemctl reset-failed factory-pr-reconciler.service >/dev/null 2>&1 || true
  if [[ "$zot_changed" -eq 1 ]] && docker ps --format "{{.Names}}" 2>/dev/null | grep -qx "hatchet-lite-zot-1"; then
    docker restart hatchet-lite-zot-1 >/dev/null
  fi
  systemctl restart factory-gh-api-cache.service
  systemctl restart factory-orchestrator.service
'

echo "[deploy] 2/4 syncing LXC 151 (factory-agent)"
run_on_151 "mkdir -p /srv/factory/app /srv/factory/bundles /srv/factory/worktrees /srv/factory/.staging"
if [[ "$IS_PVE_HOST" -eq 1 ]]; then
  pack_payload_stream | pct exec 151 -- tar -xf - -C /srv/factory/.staging
else
  pack_payload_stream | ssh -o BatchMode=yes factory-agent "tar -xf - -C /srv/factory/.staging"
fi
run_on_151 "
  set -euo pipefail
  cp -a /srv/factory/.staging/heretek/factory/. /srv/factory/app/
  cp -a /srv/factory/.staging/heretek/manifest.json /srv/factory/manifest.json
  cp -a /srv/factory/.staging/heretek/factory/factory-agent-worker.service /etc/systemd/system/factory-agent-worker.service
  rm -rf /srv/factory/.staging
  chown -R factory:factory /srv/factory/app /srv/factory/bundles /srv/factory/worktrees /srv/factory/manifest.json
  chmod 0755 /srv/factory/app/pregate.py /srv/factory/app/worker_agent.py
  if [[ '$SKIP_REPO_CACHE' -eq 0 ]]; then
    if [[ -f /srv/factory/worktrees/repo-cache/HEAD ]]; then
      su - factory -c \"git -C /srv/factory/worktrees/repo-cache fetch --prune -q origin '+refs/heads/*:refs/remotes/origin/*' '+refs/*:refs/*'\"
    else
      su - factory -c \"git clone --mirror -q '$REPO_URL' /srv/factory/worktrees/repo-cache\"
    fi
  fi
  systemctl daemon-reload
  systemctl enable --now factory-agent-worker.service
  systemctl restart factory-agent-worker.service
"

for shard in pve-test-fast pve-test-slow; do
  echo "[deploy] 3/4 syncing shard $shard"
  run_on_shard "$shard" "mkdir -p /srv/factory/app /srv/factory/.staging"
  if [[ "$IS_PVE_HOST" -eq 1 ]]; then
    pack_payload_stream | pct exec 150 -- ssh -i /root/.ssh/id_ed25519_factory -o BatchMode=yes "$shard" "tar -xf - -C /srv/factory/.staging"
  else
    pack_payload_stream | ssh -o BatchMode=yes "$shard" "tar -xf - -C /srv/factory/.staging"
  fi
  run_on_shard "$shard" "
    set -euo pipefail
    cp -a /srv/factory/.staging/heretek/factory/. /srv/factory/app/
    cp -a /srv/factory/.staging/heretek/manifest.json /srv/factory/manifest.json
    rm -rf /srv/factory/.staging
    chmod 0755 /srv/factory/app/worker_shard.py /srv/factory/app/harness/*.sh /srv/factory/app/harness/*.py
    if [[ '$SKIP_REPO_CACHE' -eq 0 ]] && [[ -d /srv/factory/repo/.git ]]; then
      git -C /srv/factory/repo fetch --prune -q origin '+refs/heads/*:refs/remotes/origin/*'
    fi
    systemctl restart factory-worker.service
  "
done

echo "[deploy] 4/4 verifying systemd services and Hatchet workers"
run_on_150 "systemctl is-active --quiet factory-orchestrator.service && systemctl is-active --quiet factory-gh-api-cache.service"
run_on_151 "systemctl is-active --quiet factory-agent-worker.service && systemctl is-active --quiet omniroute-local-proxy.service"
run_on_shard "pve-test-fast" "systemctl is-active --quiet factory-worker.service"
run_on_shard "pve-test-slow" "systemctl is-active --quiet factory-worker.service"

for attempt in $(seq 1 15); do
  active_list="$(run_on_150 "docker exec hatchet-lite-postgres-1 psql -U hatchet -d hatchet -tAc \"SELECT DISTINCT name FROM \\\"Worker\\\" WHERE \\\"isActive\\\" = true AND \\\"lastHeartbeatAt\\\" > now() - interval '2 minutes' ORDER BY name;\"")"
  missing=0
  for expected in factory-agent factory-orchestrator factory-shard-fast factory-shard-slow; do
    if ! printf '%s\n' "$active_list" | grep -qx "$expected"; then
      missing=1
    fi
  done
  if [[ "$missing" -eq 0 ]]; then
    echo "[deploy] all 4 Hatchet workers active:"
    printf '%s\n' "$active_list"
    exit 0
  fi
  sleep 2
done

echo "ERROR: not all 4 Hatchet workers reported active within 30s" >&2
run_on_150 "docker exec hatchet-lite-postgres-1 psql -U hatchet -d hatchet -c 'SELECT name, \"isActive\", \"lastHeartbeatAt\" FROM \"Worker\" WHERE \"lastHeartbeatAt\" > now() - interval '\''5 minutes'\'' ORDER BY name, \"lastHeartbeatAt\" DESC;'" >&2
exit 1
