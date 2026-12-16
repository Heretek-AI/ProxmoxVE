# Heretek-AI/ProxmoxVE — Agent Guide

Read this file first. It is the canonical guide for every agent working in
this repository. `CLAUDE.md` and `GEMINI.md` are thin pointers to it; change
rules here, not there.

## The one rule

**Never edit a file that upstream (`community-scripts/ProxmoxVE`) also has.**
See `docs/FORK.md` for the full ownership model. Every upstream file stays
byte-identical to upstream; everything Heretek lives in files upstream
doesn't have, so the daily merge of upstream main can never conflict.
`heretek-pr-checks.yml` enforces this and fails any PR that modifies an
upstream-owned file (the only exception is `.github/dependabot.yml`, which
stays deleted).

If a Heretek change seems to need an upstream file, put it in a Heretek-owned
place instead (`docs/FORK.md` has the alternatives table: per-folder
`.gitignore`, environment variables read by `community-scripts/core`, or a
`heretek-*.yml` workflow).

Never include machine-local paths (such as a home directory or a scratch
directory) in committed files.

## Repository layout

| Path | Owned by | Notes |
| --- | --- | --- |
| `ct/<app>.sh`, `install/<app>-install.sh` | Heretek (new apps only) | `ct/<app>.sh`: first three lines are fixed — `COMMUNITY_SCRIPTS_URL` defaults to this repo, then the two `community-scripts/core` loads. `install/<app>-install.sh` exception: it runs inside the guest/container fed `FUNCTIONS_FILE_PATH` by the host launcher/framework, so it keeps the `COMMUNITY_SCRIPTS_URL` default where present and starts with `source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"` to load that guest contract instead; the host-side `core/build.func` loads must not be sourced in the guest, and installers must not load the host-side core files. No ASCII banner (core only serves banners for its own catalogue). |
| `vm/<app>-vm.sh` | Heretek | Same URL default; installs via `core`'s `pve/vm-app.func`. Copy `vm/re-agent-vm.sh`. |
| `heretek/lib/tap-pkg.func` | Heretek | Consumes `Heretek-AI/homebrew-tap` release packages; see below. |
| `heretek/scripts/sync_discussions.py` | Heretek | Discussion-to-issue sync engine; see below. |
| `heretek/scripts/check_tap_manifest.py` | Heretek | Validates the tap `manifest.json` contract (v1). |
| `heretek/scripts/check_embedded_shell.sh` | Heretek | Extracts shell heredoc bodies (updaters) from `ct/`+`install/` and ShellChecks them line-aligned to the source; wired into `lefthook-local.yml`. |
| `heretek/scripts/check_sonar_patterns.sh` (+ `.allowlist`) | Heretek | Lefthook approximations of Sonar S5332/S6506/S131/S7689 + staged-diff suppression-marker ban; allowlist grandfathers pre-guard violations (shrink-only). |
| `heretek/tests/e2e/` | Heretek | `bootstrap-dockur-pve.sh` + `run-ct-test.sh` unattended harness. |
| `tests/heretek/` | Heretek | Python unit tests for the two scripts and `tap-pkg.func`. |
| `tests/libosmos/` | Heretek | Fake-flow harness tests; do not break them. |
| `frontend/` | Heretek | Website (GitHub Pages). One JSON per script in `frontend/public/json/`. |
| `docs/FORK.md`, `docs/` | Heretek | Mirror model and guides. |
| `.github/README.md`, `.github/workflows/heretek-*.yml` | Heretek | Only `heretek-*` workflows run here; upstream workflows are disabled by `heretek-upstream-workflows.yml`. |

Adding a script: copy an existing Heretek pair (e.g. `ct/ztnet.sh` +
`install/ztnet-install.sh`), add `frontend/public/json/<app>.json` (and
`<app>-vm.json` for a VM variant), open a PR (ShellCheck runs on what you
changed).

## sync_discussions.py

Polls upstream `request-script` discussions (category `DIC_kwDONJEens4Cj7x1`)
via GraphQL and mirrors each open request into a local Issue. Rules:

- Stdlib only (`urllib.request`, `json`, `re`); no shell-outs, no pip installs.
- Match local issues to discussions **by the HTML marker only**
  (`<!-- upstream-discussion:<number> -->`), never by title.
- Close a mirror when `ct/<slug>.sh` or `vm/<slug>-vm.sh` lands, or when the
  upstream discussion closes/is answered. A closed mirror's marker must be
  retained (`fetch_local_issues` uses `state=all`; `build_plan` keeps closed
  markers out of update/close actions) so a completed request is never
  re-mirrored, and a landed slug suppresses creation independently of
  whether a mirror exists.
- Untrusted discussion text flows through JSON only — never into a shell
  command.
- CLI file inputs (`--fixture`) and the tap manifest path are resolved and
  must stay inside the working directory; anything escaping it is refused.
- Titles are capped at 256 UTF-8 bytes (GitHub rejects longer titles);
  matching is by marker, so truncation is safe.
- Malformed-but-user-controlled values (overlong marker numbers, non-finite
  star counts) degrade to "unknown", never abort the whole sync.
- Run by `.github/workflows/heretek-sync-discussions.yml` every 6 hours
  with `GITHUB_TOKEN` only. Test with `--dry-run --fixture <file>` (fixture
  JSON shape is documented in the module docstring).

## tap-pkg.func

`heretek/lib/tap-pkg.func` consumes `Heretek-AI/homebrew-tap` standalone
release packages (`manifest.json` + `<pkg>-<version>-<arch>.tar.zst` +
`SHA256SUMS`) as root inside an LXC. No Linuxbrew is installed.

- API: `tap_pkg_install <pkg> [version] [arch]`,
  `tap_pkg_update <pkg> [version] [arch]`, `tap_pkg_rollback <pkg>`.
- `[version]` defaults to `latest`, resolved from the manifest. Defaults:
  `TAP_RELEASE_BASE` (tap latest release), `TAP_ROOT` (`/opt`),
  `TAP_CACHE_DIR` (`/var/cache/heretek-tap`), `TAP_ARCH` (from `uname -m`).
- Layout per package: `$TAP_ROOT/<pkg>/versions/<version>-<arch>/`,
  `current` symlink to the active version, `.previous` for rollback,
  `.update.lock` flock(2) lock.
- Name/version/arch use a strict allowlist (`^[a-z0-9][a-z0-9._-]{0,63}$`,
  no `..`, no leading dot). Checksums are verified against `SHA256SUMS`
  first and cross-checked with the manifest record; mismatch or a missing
  checksum refuses the install. Extraction goes to a staging directory
  that is renamed into place, and the `current` swap is atomic.
- The manifest contract (v1) is validated by
  `heretek/scripts/check_tap_manifest.py` (`packages` or `artifacts` alias,
  `schema == 1`, 64-hex lowercase `sha256`, `file` must equal
  `<name>-<version>-<arch>.tar.zst`).

## dockurr/proxmox unattended harness (4-fix contract)

`heretek/tests/e2e/bootstrap-dockur-pve.sh` applied four fixes so
`community-scripts/core` ct scripts run unattended inside a fresh
`dockurr/proxmox` guest. Never remove one without replacing its effect:

1. **storage.cfg** — a fresh guest has no `/etc/pve/storage.cfg`; create
   `dir: local` with `path /var/lib/vz` and
   `content images,rootdir,vztmpl,iso,backup`.
2. **Loop devices** — `/dev/loop0`…`/dev/loop7` may be absent; `mknod` each
   missing node (major 7, minor = index, mode 660), best effort.
3. **securityfs** — mount securityfs at `/sys/kernel/security`; if that
   fails, fall back to appending `lxc.apparmor.profile = unconfined` to
   `/usr/share/lxc/config/common.conf`. Idempotent.
4. **Unattended env contract** in `run-ct-test.sh` — lowercase
   `mode=default` (the core menu reads `${mode:-${1:-}}`; `DEFAULT` does
   not work), plus `SSH_CLIENT=''` (avoids a `set -u` unbound-variable
   failure in `core.func`) and `var_timezone=UTC` (avoids a
   `pct_timezone` failure on a fresh guest). `PHS_SILENT=1`,
   `TERM=xterm-256color` and `</dev/null` keep the run non-interactive.

Guest sizing (proposal 0.6): `run-ct-test.sh` derives `var_cpu`/`var_ram`/
`var_disk` from the ct script's own declared defaults (max across
branches), floored (1 CPU / 1024 MB / 8 GB) and capped (4 CPU / 8192 MB /
32 GB); explicit `VAR_CPU`/`VAR_RAM`/`VAR_DISK` env always wins. The
dockur image is digest-pinned in `heretek-script-test.yml` (was `:latest`).

E2E waivers (proposal 1.6/D4): `tests/heretek/e2e_waivers.json` is the
machine-readable source of truth for the 63 catalog "E2E waiver" notes
(per-script reason class, owner, `expires_at` = migration + 180 d).
`tests/heretek/test_e2e_waivers.py` asserts registry↔catalog agreement,
script presence, and fails on expired entries. The prose catalog notes
stay for humans and must keep the "E2E waiver" marker; to waive or renew
an app, edit the registry (the test enforces both sides).

`run-ct-test.sh` snapshots `pct list` before/after creation and destroys
only the CT it created; if the baseline listing fails, it aborts before
creating anything. The workflow readiness probe is `systemctl is-active
pveproxy` + `pct list` inside the container (the stack bootstrap needs).
`pvecm status` must never be the probe: on a fresh standalone guest it exits
2 ("Corosync config … does not exist") even when PVE is fully up, so it can
never signal readiness. `pct --version` is not a valid command either.

E2E runner state (2026-12-15): the org self-hosted runner `stx-halo` is
OFFLINE (user-confirmed), so `runner=self-hosted` E2E dispatches queue
indefinitely — pending/red E2E on that path is expected infra state, not a
code regression. PR runs use `ubuntu-latest`, which exposes usable
`/dev/kvm` + `/dev/fuse`; the job preflight verifies usable KVM (char
device, writable, vmx/svm flag) and fails in seconds otherwise. Never
reintroduce `REQUIRE_KVM=N`: it drops the image preflight and falls back to
TCG emulation, under which the guest never booted within budget.

## agent:ready guard

`.github/workflows/heretek-label-guard.yml` removes the `agent:ready` label
from any issue where the actor is not **BillyOutlast** (login) with sender
id **172061051** (both must match; the immutable id is pinned in the
workflow). Only BillyOutlast is authorized to trigger automated agent runs
by applying that label. Never weaken, broaden, or bypass this guard, and
never add a second authorized actor.

## Workflows and checks

| Workflow | What it does |
| --- | --- |
| `heretek-upstream-sync.yml` | Daily merge of upstream main; open PR or issue on conflict. Merge sync PRs with **Create a merge commit** only. |
| `heretek-upstream-workflows.yml` | Disables every non-`heretek-*` workflow. |
| `heretek-pr-checks.yml` | Upstream-file guard + ShellCheck on PR-added/changed Heretek scripts. |
| `heretek-script-test.yml` | Static gates (tests/heretek, ShellCheck on Heretek helpers + PR-touched Heretek scripts) and the dockur/proxmox E2E (create → probe → `/usr/bin/update` → teardown) on PRs and schedule. |
| `heretek-frontend.yml` | Builds the site to GitHub Pages. |
| `heretek-sync-standalone.yml` | Copies Heretek scripts to `Heretek-AI/Heretek-ProxmoxVE`. |
| `heretek-sync-discussions.yml` | 6-hourly discussion-to-issue sync. |
| `heretek-close-discussion.yml` | Closes a discussion a merged commit references. |
| `heretek-label-guard.yml` | Pins `agent:ready` to BillyOutlast/172061051 (see above). |

Verification before committing (run all, quote output, mark anything not
run as `not verified`):

```bash
python3 -B -m unittest discover -s tests/heretek -p 'test_*.py' -v
python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py' -v
shellcheck --severity=warning heretek/lib/tap-pkg.func heretek/tests/e2e/*.sh
git diff --check
```

Never suppress a failing check (`--no-verify`, skipped tests, blanket
linter disables): fix the root cause. Stage explicit repo-relative paths
(never `git add .`), work on a topic branch, and sign off commits
(`git commit --signoff`).

## Skills

Reusable agent workflows live in `.agents/skills/<name>/SKILL.md` (e.g.
`evidence-pr`, `security-review`). The Heretek PVE development workflow is
`.agents/skills/heretek-pve-dev/SKILL.md`.
