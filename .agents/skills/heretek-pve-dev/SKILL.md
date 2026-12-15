---
name: heretek-pve-dev
description: Heretek PVE development workflow for Heretek-AI/ProxmoxVE — the upstream-file ownership rule, adding a Heretek script, sync_discussions and tap-pkg rules, the dockurr/proxmox unattended harness, and the agent:ready guard. Use whenever editing, reviewing, or verifying work in this repository.
license: MIT
compatibility: opencode claude codex copilot
metadata:
  audience: maintainers-and-agents
  workflow: heretek-pve-dev
  opencode/slash: "true"
---

# Heretek PVE Development

Canonical detail lives in `AGENTS.md` and `docs/FORK.md`. This skill is the
workflow checklist; it never overrides them.

## When to use

Any task in Heretek-AI/ProxmoxVE: editing scripts or workflows, fixing
review findings, adding an app, or verifying a change before commit.

## 1. Ownership check (do this first)

- Never edit a file upstream (`community-scripts/ProxmoxVE`) also has.
  `heretek-pr-checks.yml` fails the PR; `.github/dependabot.yml` (deleted)
  is the only exception.
- Heretek-owned places: `ct/<app>.sh`, `install/<app>-install.sh`,
  `vm/<app>-vm.sh`, `frontend/`, `docs/`, `.github/README.md`,
  `.github/workflows/heretek-*.yml`, `heretek/`, `tests/heretek/`,
  `tests/libosmos/`, plus the agent guides (`AGENTS.md`, `CLAUDE.md`,
  `GEMINI.md`, `.agents/skills/`).
- Need to change something upstream-owned? Use the `docs/FORK.md`
  alternatives (env var read by `community-scripts/core`, per-folder
  `.gitignore`, `heretek-*` workflow, or report upstream).
- Never commit machine-local paths (home/scratch directories).

## 2. Adding a script

1. Copy a Heretek pair (e.g. `ct/ztnet.sh` + `install/ztnet-install.sh`);
   for a VM copy `vm/re-agent-vm.sh`.
2. Keep the first three ct lines fixed (`COMMUNITY_SCRIPTS_URL` to this
   repo, then the two `community-scripts/core` loads).
3. Add `frontend/public/json/<app>.json` (VM: its own
   `frontend/public/json/<app>-vm.json`, `type: "vm"`).
4. No ASCII banner — core only serves banners for its own catalogue.

## 3. sync_discussions.py rules

- Stdlib only, no shell-outs; untrusted discussion text via JSON only.
- Match by `<!-- upstream-discussion:<n> -->` marker, never by title.
- Retain closed mirrors' markers (`state=all`; closed = identity only,
  never update/close actions); a landed `ct/` or `vm/` slug suppresses
  creation with or without an open mirror.
- Cap generated titles at 256 UTF-8 bytes; malformed user values (overlong
  markers, non-finite star counts) degrade to unknown, never abort sync.
- CLI paths are resolved and must stay inside the working directory.

## 4. tap-pkg.func rules

- No Linuxbrew: consume `Heretek-AI/homebrew-tap` release packages only.
- Strict name/version/arch allowlist; verify `SHA256SUMS` then cross-check
  the manifest; refuse on mismatch or missing checksum.
- Stage extraction, rename into place, atomic `current` swap; `flock`
  serializes operations. `check_tap_manifest.py` enforces contract v1.

## 5. dockurr/proxmox harness (4 fixes — do not weaken)

`heretek/tests/e2e/bootstrap-dockur-pve.sh` must keep: (1) creating
`/etc/pve/storage.cfg` (`dir: local`), (2) `mknod` for `/dev/loop0..7`,
(3) securityfs mount with the `lxc.apparmor.profile = unconfined`
fallback. `run-ct-test.sh` must keep the unattended env contract:
lowercase `mode=default`, `SSH_CLIENT=''`, `var_timezone=UTC`.
Readiness probing uses `pvecm status` inside the guest — never
`pct --version`. Teardown destroys only the CT the run created, and a
failed baseline `pct list` aborts before creating anything.

## 6. agent:ready guard

`.github/workflows/heretek-label-guard.yml` authorizes only BillyOutlast
with sender id 172061051 (both pinned). Never broaden, duplicate, or
bypass it.

## 7. Verify, then commit

```bash
python3 -B -m unittest discover -s tests/heretek -p 'test_*.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py' -v
shellcheck --severity=warning heretek/lib/tap-pkg.func heretek/tests/e2e/*.sh
git diff --check
```

Fix root causes; never suppress checks or weaken tests. Stage explicit
repo-relative paths only, on a topic branch, with `git commit --signoff`.
