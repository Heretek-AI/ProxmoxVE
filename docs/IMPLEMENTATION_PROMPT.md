# Spoonfeeder Implementation Brief: `Heretek-AI/ProxmoxVE` Rebuild

## 1. Mission

Rebuild `Heretek-AI/ProxmoxVE` automation around three pillars while keeping every upstream file untouched (`docs/FORK.md`): (1) sync `community-scripts/ProxmoxVE` `request-script` Discussions into `Heretek-AI/ProxmoxVE` Issues, (2) consume `Heretek-AI/homebrew-tap` standalone `.tar.zst` + `manifest.json` packages safely as `root` in LXCs, and (3) run an automated `dockur/proxmox` LXC E2E test suite on PRs and nightlies. Read this entire file before writing code; do not rely on training data for GraphQL schemas, `community-scripts/core` env vars, or `dockur/proxmox` internals.

## 2. How to Work

1. Execute milestones strictly in order.
2. Every milestone's **Acceptance** check must pass before moving to the next milestone.
3. Commit after each milestone using explicit repo-relative paths (`git add <file>...`), never `git add -A` or `git add .`, and use `git commit --signoff`.
4. **THE ONE RULE (`docs/FORK.md`):** Never modify or delete any file that `community-scripts/ProxmoxVE` owns. All new helpers, scripts, tests, and workflows live in Heretek-owned paths (`heretek/**`, `tests/**`, `docs/**`, `.github/workflows/heretek-*.yml`).
5. Never interpolate untrusted discussion titles/bodies into shell commands; use Python `subprocess.run([...], shell=False)` or JSON/env vars.
6. Log every discovery and command result in `docs/NOTES.md`.
7. Stop after 3 identical failures on the same error and document what was tried in `docs/NOTES.md`.

## 3. Paths and Setup

- **Repo Root:** `<REPO_ROOT>` (`Heretek-AI/ProxmoxVE`)
- **Branch:** `feat/request-sync-tap-ci`
- **Scratch Dir:** `<SCRATCH_DIR>` (never committed)
- **Required Toolchain:**
  - `python3` (`3.11+`), `bash` (`5.x`), `shellcheck`, `jq`, `curl`, `tar`, `zstd`
  - `gh` CLI (for local GraphQL testing)

## 4. Verified Facts

### 4.1 Upstream Sync & Repo Guardrails (Phase 1 & Spike 4)

- `heretek-upstream-sync.yml` currently fails with `startup_failure` because line 42 uses `actions/checkout@v5` instead of the org-required SHA pin `actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5` (already used in `heretek-pr-checks.yml:22`).
- Dry-run merge of `community-scripts/ProxmoxVE` `main` (1026 commits ahead) into `Heretek-AI/ProxmoxVE` `main` succeeds with **0 merge conflicts** (`802 files changed`) and cleanly removes legacy `misc/`.

### 4.2 Upstream Discussions GraphQL Schema (Phase 3, Spike 1)

- `community-scripts/ProxmoxVE` `request-script` category ID: `DIC_kwDONJEens4Cj7x1` (`slug: "request-script"`).
- Open count at audit: `598` open discussions (`1402` total).
- Query cost: `1` GraphQL point per page (`first: 50`).
- Sample node fields verified live:
  - `id`, `number`, `title`, `url`, `createdAt`, `updatedAt`, `closed`, `closedAt`, `stateReason`, `isAnswered`, `upvoteCount`, `author { login }`, `labels(first: 10) { nodes { name } }`, `body`.
- Body template headings (`.github/DISCUSSION_TEMPLATE/request-script.yml`):
  - `### Application Name`
  - `### Official Website`
  - `### Source Repository`
  - `### Repository Stars`
  - `### Description`
  - `### Why should this be added?`
  - `### Installation Notes`
  - `### Justification for an exception`

### 4.3 `dockur/proxmox` E2E Harness Facts (Phase 3, Spike 2)

Verified live against `dockurr/proxmox` (`pve-manager/9.3.1`):

1. Fresh `dockur/proxmox` lacks `/etc/pve/storage.cfg`; create it before running `ct/*.sh`:
   ```text
   dir: local
   	path /var/lib/vz
   	content images,rootdir,vztmpl,iso,backup
   ```
2. `/dev/loop0..7` nodes may be absent; create them: `for i in 0..7; do [ -b /dev/loop$i ] || mknod -m 660 /dev/loop$i b 7 $i; done`.
3. `/sys/kernel/security` is not mounted; run `mount -t securityfs securityfs /sys/kernel/security || echo "lxc.apparmor.profile = unconfined" >> /usr/share/lxc/config/common.conf`.
4. `community-scripts/core` unattended env vars (ALL required):
   - `mode=default` (**lowercase** `mode`, NOT `MODE`, because `ui/menu.func:268` reads `${mode:-${1:-}}`)
   - `PHS_SILENT=1`
   - `TERM=xterm-256color`
   - `SSH_CLIENT=""` (prevents `core/core.func:873` unbound variable under `set -u`)
   - `var_timezone=UTC` (prevents `pct_timezone` failure)
   - `var_cpu`, `var_ram`, `var_disk`, `var_brg=vmbr0`, `var_net=dhcp`, `var_unprivileged=1`, `var_verbose=yes`
   - Redirect stdin `</dev/null`.

### 4.4 Not Verified, Be Careful

- Running `dockur/proxmox` on GitHub-hosted `ubuntu-latest` runners (as opposed to VM 112) was not executed live in Phase 3; ensure `heretek-script-test.yml` checks `/dev/kvm` and `/dev/fuse` availability and fails fast with an explicit diagnostic if missing.

## 5. Target Layout

```text
<REPO_ROOT>/
├── docs/
│   ├── ARCHITECTURE_SPEC.md                 # Cross-repo spec & decisions log
│   ├── IMPLEMENTATION_PROMPT.md             # This brief
│   └── NOTES.md                             # Milestone discoveries & verification log
├── heretek/
│   ├── lib/
│   │   └── tap-pkg.func                     # Root LXC helper for homebrew-tap manifest/.tar.zst install, upgrade & rollback
│   ├── scripts/
│   │   ├── sync_discussions.py              # GraphQL request-script -> GitHub Issues sync engine
│   │   └── check_tap_manifest.py            # Cross-repo manifest.json validator
│   └── tests/
│       └── e2e/
│           ├── bootstrap-dockur-pve.sh      # Initializes storage.cfg, loop0..7, securityfs inside dockurr/proxmox
│           └── run-ct-test.sh               # Runs ct/<app>.sh unattended, probes service, runs /usr/bin/update, destroys CT
├── tests/
│   ├── heretek/
│   │   ├── test_sync_discussions.py         # Unit tests for GraphQL parsing, dedup markers, label mapping, close rules
│   │   └── test_tap_pkg.py                  # Unit tests for tap-pkg.func (checksum, atomic swap, rollback, flock)
├── .github/
│   └── workflows/
│       ├── heretek-upstream-sync.yml        # Fix actions/checkout SHA pin
│       ├── heretek-sync-discussions.yml     # Scheduled 6h + workflow_dispatch discussion->issue sync
│       └── heretek-script-test.yml          # PR static gates + dockur/proxmox E2E suite
```

## 6. Milestones

### Milestone 1: Fix `heretek-upstream-sync.yml` & Verify `heretek-pr-checks.yml`

- **Do:**
  1. Update `.github/workflows/heretek-upstream-sync.yml` line 42 from `actions/checkout@v5` to `actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5`.
  2. Verify `heretek-pr-checks.yml` upstream-file guard still passes (no upstream files modified).
- **Acceptance:**
  - `grep -n 'actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09' .github/workflows/heretek-upstream-sync.yml` matches.

### Milestone 2: Implement `heretek/scripts/sync_discussions.py`

- **Do:**
  1. Write `heretek/scripts/sync_discussions.py` (stdlib + `urllib`/`gh` or `GITHUB_TOKEN` GraphQL HTTP client — prefer stdlib `urllib.request` so zero `pip install` is needed in CI).
  2. Query `community-scripts/ProxmoxVE` `discussions(first: 50, categoryId: "DIC_kwDONJEens4Cj7x1", states: [OPEN], ...)` with pagination.
  3. Parse structured template sections (`Application Name`, `Official Website`, `Source Repository`, `Repository Stars`, `Description`, `Why should this be added?`, `Installation Notes`, `Justification for an exception`).
  4. Map labels: always `upstream-request`; add `upstream-wontdo` / `upstream-deferred` / `upstream-ineligible` / `upstream-eligible` based on upstream labels + star count (`>= 1000`).
  5. Match existing local Issues by HTML marker `<!-- upstream-discussion:<number> -->` (never by title alone).
  6. Support `--dry-run` (prints planned creates/updates/closes as JSON without mutating GitHub) and `--max-pages` for safe testing.
  7. Auto-close local Issues if `ct/<slug>.sh` or `vm/<slug>-vm.sh` exists in repo OR upstream discussion is closed/answered.
- **Acceptance:**
  - `python3 -B -m py_compile heretek/scripts/sync_discussions.py` exits 0.
  - Running with `--dry-run` against fixture JSON outputs deterministic create/update/close plan.

### Milestone 3: Add `.github/workflows/heretek-sync-discussions.yml`

- **Do:**
  1. Create `.github/workflows/heretek-sync-discussions.yml` running on `schedule: cron: "0 */6 * * *"` and `workflow_dispatch`.
  2. Permissions: `contents: read`, `issues: write`. Use SHA-pinned `actions/checkout` and `actions/setup-python`.
  3. Guard with `if: github.repository == 'Heretek-AI/ProxmoxVE'`.
- **Acceptance:**
  - YAML parses cleanly with `python3 -c 'import yaml; yaml.safe_load(open(".github/workflows/heretek-sync-discussions.yml"))'`.

### Milestone 4: Implement `heretek/lib/tap-pkg.func` & `heretek/scripts/check_tap_manifest.py`

- **Do:**
  1. Write `heretek/lib/tap-pkg.func` with functions:
     - `tap_pkg_install <pkg> [version] [arch]`
     - `tap_pkg_update <pkg> [version] [arch]`
     - `tap_pkg_rollback <pkg>`
  2. Enforce: strict allowlist on `<pkg>`/`<version>`/`<arch>`, `sha256sum --check` before extraction, `flock -n` on `/opt/<pkg>/.update.lock`, atomic symlink swap `/opt/<pkg>/.current.new` -> `/opt/<pkg>/current`, and `.previous` preservation.
  3. Write `heretek/scripts/check_tap_manifest.py` to validate `manifest.json` contract v1.
- **Acceptance:**
  - `bash -n heretek/lib/tap-pkg.func && shellcheck --severity=warning heretek/lib/tap-pkg.func` exits 0.
  - `python3 -B -m py_compile heretek/scripts/check_tap_manifest.py` exits 0.

### Milestone 5: Implement `dockur/proxmox` E2E Harness (`heretek/tests/e2e/`)

- **Do:**
  1. Write `heretek/tests/e2e/bootstrap-dockur-pve.sh` to initialize `/etc/pve/storage.cfg`, `/dev/loop0..7`, and `securityfs` (with `lxc.apparmor.profile = unconfined` fallback) inside `dockurr/proxmox`.
  2. Write `heretek/tests/e2e/run-ct-test.sh` taking `<ct_script_path>` and optional `<probe_cmd>`:
     - Runs `<ct_script_path>` with `mode=default PHS_SILENT=1 TERM=xterm-256color SSH_CLIENT="" var_timezone=UTC var_brg=vmbr0 var_net=dhcp var_unprivileged=1 var_verbose=yes </dev/null`.
     - Verifies CT is `running` (`pct list`), runs `<probe_cmd>` inside CT (`pct exec`), runs `/usr/bin/update </dev/null` inside CT, and always cleans up (`pct stop && pct destroy --purge`) in an `EXIT` trap.
- **Acceptance:**
  - `bash -n heretek/tests/e2e/*.sh && shellcheck --severity=warning heretek/tests/e2e/*.sh` exits 0.

### Milestone 6: Add `.github/workflows/heretek-script-test.yml`

- **Do:**
  1. Create `.github/workflows/heretek-script-test.yml` triggered on `pull_request` (touching `ct/**`, `install/**`, `heretek/**`, `tests/heretek/**`), `schedule` (nightly), and `workflow_dispatch`.
  2. Job 1 (`static-gates`): runs `shellcheck`, `python3 -m unittest discover -s tests/heretek -p 'test_*.py' -v`, and `check_tap_manifest.py` unit tests.
  3. Job 2 (`dockur-e2e`): starts `dockurr/proxmox` on `ubuntu-latest` (or `self-hosted` when dispatched with `runner=self-hosted`), runs `bootstrap-dockur-pve.sh`, and executes `run-ct-test.sh` on changed Heretek `ct/*.sh` scripts (with `caddy.sh` smoke fallback on `heretek/**` PRs).
- **Acceptance:**
  - YAML parses cleanly and uses SHA-pinned actions with minimal `contents: read` permissions.

### Milestone 7: Write Unit Tests (`tests/heretek/`) & Final Verification

- **Do:**
  1. Write `tests/heretek/test_sync_discussions.py` covering template parsing, slug generation, marker matching, label assignment, and auto-close logic.
  2. Write `tests/heretek/test_tap_pkg.py` covering `tap-pkg.func` install, checksum failure refusal, atomic upgrade, rollback, and `flock` lock.
  3. Run all tests (`tests/heretek/` + `tests/libosmos/`), `shellcheck`, `git diff --check`, and update `docs/NOTES.md`.
- **Acceptance:**
  - `python3 -B -m unittest discover -s tests/heretek -p 'test_*.py' -v` exits 0.
  - `python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py' -v` exits 0.
  - `git diff --check` exits 0.

## 7. Gotchas

1. **NEVER** edit any upstream-owned file (`heretek-pr-checks.yml` will fail the PR).
2. `ui/menu.func:268` reads lowercase `mode`, NOT `MODE`. Always pass `mode=default`.
3. `core/core.func:873` accesses `$SSH_CLIENT` under `set -u`. Always pass `SSH_CLIENT=""`.
4. `dockurr/proxmox` boots without `/etc/pve/storage.cfg`, `/dev/loop0..7`, or `/sys/kernel/security` mounted. Always run `bootstrap-dockur-pve.sh` before `pct create`/`ct/*.sh`.
5. Never interpolate discussion titles/bodies into shell strings; pass data via Python dicts / JSON / `subprocess.run(..., shell=False)`.

## 8. Definition of Done

- [ ] `heretek-upstream-sync.yml` `actions/checkout` SHA-pinned
- [ ] `heretek/scripts/sync_discussions.py` + `heretek-sync-discussions.yml` implemented and tested
- [ ] `heretek/lib/tap-pkg.func` + `heretek/scripts/check_tap_manifest.py` implemented and tested
- [ ] `heretek/tests/e2e/` + `heretek-script-test.yml` implemented and linted
- [ ] `tests/heretek/` and `tests/libosmos/` suites pass
- [ ] `shellcheck` and `git diff --check` pass
- [ ] `docs/NOTES.md` updated with verification evidence
