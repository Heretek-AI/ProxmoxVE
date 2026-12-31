# Engineering Notes

Verified live facts and command outputs from rebuilding `Heretek-AI/ProxmoxVE` on Fabro (`v0.463.0-nightly.0`).

## 2026-12-30 — M2 Verification & M3 Reset

### Archive Tag
- Command: `git tag legacy-2026-12 origin/main && git push origin legacy-2026-12 && git show legacy-2026-12:heretek.py | head -1`
- Result: Tag `legacy-2026-12` pushed to `Heretek-AI/ProxmoxVE`; `heretek.py` preserved at tag (`"""Installs and updates Heretek apps on Proxmox VE, each in its own Debian 13 container.`).

### GitHub Apps & Ruleset Attribution
- Command: `gh api --paginate orgs/Heretek-AI/installations -q '.installations[] | select(.app_id==6460875 or .app_id==6469614) | {app_id, app_slug, repository_selection, permissions}'`
- Result:
  - `superplane-vm` (`6460875`): removed (empty output).
  - `heretek-fabro` (`6469614`): `repository_selection: "selected"`, permissions `checks: write`, `contents: write`, `issues: write`, `metadata: read`, `pull_requests: write` (no `workflows`, no `statuses`).
  - Replacement `heretek-factory` created with `app_id: 6470136` (`statuses: write`, `metadata: read` only).
- Fabro PR attribution probe (`#1589`, `#1590`):
  - Initial run (`#1589`) failed PR creation until `[llm.providers.litellm.models."factory"].capabilities` included `response_format = { json_object = true, json_schema = true }`.
  - Setting `[run.git.author]` in Fabro `settings.toml` to `name = "heretek-fabro[bot]"` and `email = "375702495+heretek-fabro[bot]@users.noreply.github.com"` attributed all commits on PR `#1590` to `heretek-fabro[bot]` (`reviewDecision: null`, not blocked by `require_extra_approval_for_unattributed_changes: true`).

### `community-scripts/core` Helpers Checked
- `core/core/build.func`:
  - Supports `COMMUNITY_SCRIPTS_URL` (default `_CS_DEFAULT_URL`) and `COMMUNITY_SCRIPTS_ROOT` (local checkout root holding `ct/` and `install/`) so `tests/bench.sh` can resolve unmerged PR `install/<app>-install.sh` files directly without fetching stale `main`.
- `core/core/core.func` (`is_unattended`):
  - Recognizes `MODE=default` (or `1`), `PHS_SILENT=1`, `var_unattended=yes`, `UNATTENDED=yes`, or non-TTY stdin (`[[ ! -t 0 ]]`).
- `core/lib/forge.func` (`check_for_gh_release`):
  - Signature: `check_for_gh_release <app> <repo> [pinned] [pin_reason] [tag_prefix]`.
  - When `tag_prefix` is supplied (e.g. `"hickory-dns-"` against `Heretek-AI/builds`), it filters releases via `select(.tag_name | startswith($p))` so multi-project release repos work cleanly.

### Org Sync (`Heretek-AI/.github`)
- Verified `fleet-manifest.json` sets `"sync_workflows": false` for `ProxmoxVE`; PR `#1571` touches only `.agents/skills/`, `.claude/`, `.coderabbit.yaml`, `.gitignore`, and `.rumdl.toml` (zero `.github/workflows/` files).

## 2026-12-30 — M4 bench proof

### Unattended install invocation

`tests/bench.sh` runs `ct/<app>.sh` with both menu and engine inputs supplied:

- `mode=default` skips the install menu in `ui/menu.func` (`CHOICE="${mode:-${1:-}}"`).
- `MODE=default`, `PHS_SILENT=1`, `var_unattended=yes`, `TERM=xterm`, and `var_timezone=UTC` ensure unattended defaults and deterministic timezone handling inside the engine.
- `var_ctid` pins the container ID; `var_brg=vmbr0` and `var_net=dhcp` set networking.
- `var_container_storage` and `var_template_storage` avoid storage prompts.
- `COMMUNITY_SCRIPTS_ROOT` points at the checkout so install lookups prefer the tested files.
- `COMMUNITY_SCRIPTS_CORE_DIR` points at the pinned core tree, avoiding network engine fetches.

Storage is selected from active `pvesm status -content <content>` rows. On VM 159, `pvesm status -content rootdir` lists only `local-lvm`, while `vztmpl` lists `local`. The GitHub reusable runner documents directory storage (`local`) for container rootfs, so the script prefers `local-lvm` then `local` for rootfs and takes the first active rootdir/vztmpl storage if neither preferred name exists.

The GitHub reusable runner's PVE image exposes its default `local` directory storage through `pvesm`/`pvesh` while `/etc/pve/storage.cfg` is absent, which makes the core `pve_check` exit 228. When that file is missing, `tests/bench.sh` queries the selected storage IDs from the PVE API and writes a minimal `dir:` config for them before invoking the app script. Normal Proxmox hosts and VM 159 already have the file and skip this step.

### Core pin and update fixture

- `community-scripts/core` is fetched at commit `450bcc04c112af7f0a5d24a0c44726f88659386d` (archive over HTTPS) unless `COMMUNITY_SCRIPTS_CORE_DIR` is supplied.
- `tests/bench.sh` starts a temporary HTTPS server on the `vmbr0` host address serving the checkout (`ct/`, `install/`) and the pinned core under `/__core`. It generates an ephemeral CA/server certificate for that bridge IP, adds the CA to the host trust store only for the install, passes `var_inherit_host_ca=yes` so the engine copies it into the container, and removes the host CA again after install.
- Install runs with `COMMUNITY_SCRIPTS_URL`, `COMMUNITY_SCRIPTS_CORE_URL`, and `COMMUNITY_SCRIPTS_WEBSITE_URL` pointing at that fixture (website lookup at a closed loopback port so the helper proceeds).
- The generated `/usr/bin/update` therefore pulls this checkout's `ct/<app>.sh` and the pinned core, not `main` from GitHub, and exercises the real update entrypoint. An update is then forced by writing `0.0.0` to `/root/.<app>`.

### Metadata and probe rules

- `bench.settings` hashes regular files and directories; symlinks and special entries are rejected instead of silently skipped.
- `bench.version_stamp` names the first argument passed to the core release helpers; the bench lowercases it and removes spaces like the helpers do. It defaults to the app slug.
- TCP checks connectivity. UDP sends a newline and requires a reply containing `bench.expect`. DNS checks the configured query answer.

### Verified on VM 159 (fresh `clean` snapshot)

```text
$ bash tests/bench.sh opentodo d6b973baefdaba3e3da54e50932aa4acc8f1ff49
Fetching community-scripts/core 450bcc04c112...
Installing opentodo in container 100 (rootfs local-lvm, templates local)...
Install checks passed.
Reboot checks passed.
Running the real update path...
Update checks passed (version 1.34.0).
BENCH PASS opentodo d6b973baefdaba3e3da54e50932aa4acc8f1ff49
```

Negative checks (local edits on the VM only):

```text
wrong bench.expect   -> BENCH FAIL opentodo: http probe failed for 10.10.10.64:8080/ (exit 1, no PASS)
update deletes marker -> BENCH FAIL opentodo: data marker changed or disappeared during update (exit 1, no PASS)
```

The positive run also verified `NRestarts=0`, the settings hash for `/etc/opentodo/opentodo.env` before and after update, and absence of `docker`/`podman`.

### Verified on GitHub reusable Proxmox runner

PR #1593 (`feat(app): add OpenTodo`), head `0467caa35d9202630926cb8d378ae19cfa72e222`, tested at GitHub merge commit `13b1fca61cc74b1fd20722ec6cec1cf7b62ccdcf`:

```text
$ bash tests/bench.sh opentodo 13b1fca61cc74b1fd20722ec6cec1cf7b62ccdcf
Fetching community-scripts/core 450bcc04c112...
Installing opentodo in container 100 (rootfs local, templates local)...
Install checks passed.
Reboot checks passed.
Running the real update path...
Update checks passed (version 1.34.0).
BENCH PASS opentodo 13b1fca61cc74b1fd20722ec6cec1cf7b62ccdcf
```

The reusable runner needed the `storage.cfg` and UTC/TERM handling fixes above. One earlier attempt failed fetching `api.github.com` from the container with curl exit 7; a direct diagnostic run reached `api.github.com:443` before and after `apt-get upgrade`, and a job rerun passed.

### Scope maintenance rule

The `scope` job in `heretek-script-test.yml` permits a trusted-author (`OWNER`, `MEMBER`, `COLLABORATOR`, or maintainer `BillyOutlast`) PR to skip the four-file check only when its diff touches no app paths (`ct/`, `install/`, or a per-app JSON file). Bot and external PRs keep the strict `tests/scope.py` check; any PR touching app files still runs it.

## 2026-12-30 — M5 bench merge gate

### Poller design

Fabro automation API triggers take no per-run inputs and the GitHub webhook only acknowledges deliveries, so the bench workflow is also the poller:

- `.fabro/workflows/bench/workflow.fabro` is a single script node (`python3 tests/fabro_bench.py run`, 20 minute timeout) with no LLM nodes.
- `tests/fabro_bench.py` reads open non-draft PRs and commit statuses with a short-lived `heretek-factory` installation token, selects one waiting app PR, or posts a maintenance success for a trusted no-app PR.
- The helper fetches only the four app files from the PR head SHA, copies them plus main's `tests/bench.sh` to VM 159 after `testbench-reset`, runs the bench over SSH with a pinned VM 159 host key, and posts `bench` on that exact SHA. App failures post `failure`; transient infrastructure failures post `error` with a 10 minute retry backoff so later PRs still progress.
- VM 159 serialization uses one unique factory status context per acquisition (`bench-lock-<date>-<nonce>`) on fixed commit `bcfbab8ab1baee7c7b62d46a93d5cb75fd1d0daa`. After a 10 second settle window, the earliest fresh pending lock wins, ties break by context name, losers withdraw, and a winner only releases its own context. Pending locks and PR pending statuses expire after 30 minutes; each context holds at most two statuses, avoiding GitHub's 1,000-entry per-SHA/context cap.
- Verification commands:

```text
$ python3 -m unittest discover -s tests
Ran 38 tests in 0.017s
OK

$ fabro validate .fabro/workflows/bench/workflow.fabro
Workflow: Bench (3 nodes, 2 edges)
Validation: OK
```

### Verified setup and gate

- Fabro vault now has token secrets `PVE_TOKEN`, `PVE_CA`, `BENCH_SSH_KEY`, `HERETEK_FACTORY_APP_KEY`; only the `bench` environment has env entries (`agent.env` stayed empty). `BENCH_KNOWN_HOSTS` pins VM 159's Ed25519 host key.
- Automation `bench` uses environment `bench`, target `Heretek-AI/ProxmoxVE` branch `main`, workflow `bench`, and `workflow_source` branch `main`; triggers are API `manual` and schedule `poll` (`*/5 * * * *`).
- First API run posted `bench` success `maintenance PR #1571; no app bench needed` as `heretek-factory[bot]`; the next API run was a no-op. Scheduled run `01MB54MQ1QB8ENG4JWT2BWSB2S` (trigger `poll`) succeeded with `no eligible pull request`.
- Ruleset `25930375` now requires `Static gates`, `ShellCheck PR-changed scripts`, `typos (lefthook, pinned)`, `CodeQL`, `bench` (integration `6470136`), `proxmox-test`, `scope`, and `style`, with `strict_required_status_checks_policy: false` and empty bypass actors.
- Controlled PR results (all closed after proof):
  - #1600 `bad-runtime`: `bench` failure `BENCH FAIL bad-runtime: container runtime found in container`; `BLOCKED`.
  - #1602 `bad-page`: `bench` failure `BENCH FAIL bad-page: http probe failed for 10.10.10.187:8080/api/no-such-endpoint`; `BLOCKED`.
  - #1603 `bad-data`: `bench` failure `BENCH FAIL bad-data: data marker changed or disappeared during update`; `BLOCKED`.
  - #1605 `bad-scope`: `bench` success `BENCH PASS bad-scope ab832efdd83a`, `scope` failed; `BLOCKED`.
  - #1606 `bench-good`: a forged `bench` success from `BillyOutlast` left every other check green but `mergeStateStatus: BLOCKED`; after the factory posted `BENCH PASS bench-good 53a8b2a508aa`, `mergeStateStatus: CLEAN`.
- Poller fixes during the gate: #1601 read creator-bearing status history for locks; #1604 parsed `BENCH FAIL` before truncating diagnostics. Current unit count after those fixes: 45 tests passing.
- `[run.pull_request] auto_merge` remains off; M6's build workflow enables it only after this proof.
