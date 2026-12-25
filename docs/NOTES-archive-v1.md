# Implementation Notes — feat/request-sync-tap-ci

Log of discoveries and verification results per milestone. See
`docs/IMPLEMENTATION_PROMPT.md` for the brief and `docs/ARCHITECTURE_SPEC.md`
for the contract. Branch: `feat/request-sync-tap-ci`.

## Environment (verified 2026-12-14)

- Python 3.13.5, bash 5.2.37, jq 1.7, zstd 1.5.7, gh 2.46.0.
- `shellcheck` was not installed; installed via `apt-get install -y shellcheck`
  (0.10.0) for local verification. CI uses the runner image's shellcheck.
- PyYAML 6.0.2 available locally for YAML parse checks.
- Existing Heretek workflows: `heretek-close-discussion.yml`,
  `heretek-frontend.yml`, `heretek-pr-checks.yml`,
  `heretek-sync-standalone.yml`, `heretek-upstream-sync.yml`,
  `heretek-upstream-workflows.yml`.
- `tests/libosmos/` already exists (Heretek-owned test suite). `heretek/` and
  `tests/heretek/` do not exist yet and are created by Milestones 2/7.
- No upstream remote configured (only `origin` Heretek-AI/ProxmoxVE); the
  Milestone 1 guard check therefore uses a local filename proxy (see below).
- `ct/caddy.sh`, `install/caddy-install.sh`, `vm/re-agent-vm.sh` all present
  (used as E2E smoke fallback references in Milestone 6).

## Milestone 1 — Fix heretek-upstream-sync.yml SHA pin

- Changed `.github/workflows/heretek-upstream-sync.yml:42` from
  `actions/checkout@v5` to
  `actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5`
  (same pin already used in `heretek-pr-checks.yml:22,47`).
- Acceptance: `grep -n 'actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09' .github/workflows/heretek-upstream-sync.yml`
  → `42: - uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5` (exit 0).
- YAML parse of both `heretek-upstream-sync.yml` and `heretek-pr-checks.yml`: OK.
- Upstream-file guard: `heretek-pr-checks.yml` compares against merge-base with
  `community-scripts/ProxmoxVE` `main`, which requires network fetch of the
  upstream remote (not configured locally). Verified locally that the only
  modified file is the Heretek-owned `.github/workflows/heretek-upstream-sync.yml`
  (`heretek-*.yml` is Heretek-owned per `docs/FORK.md`); no `ct/`, `install/`,
  `vm/`, or non-prefixed workflow files touched. Full guard runs in CI.

## Milestone 2 — heretek/scripts/sync_discussions.py

- Stdlib-only engine (`urllib.request`, no pip installs, no shell): GraphQL
  pagination over `discussions(first: 50, categoryId: DIC_kwDONJEens4Cj7x1,
  states: [OPEN]/[CLOSED])`, template-section parsing for all 8 headings in
  `.github/DISCUSSION_TEMPLATE/request-script.yml`, star parsing
  (`15,000`→15000, `1.2k`→1200, `900`→900, `N/A`→None).
- Labels: always `upstream-request` plus exactly one eligibility label —
  `upstream-wontdo` (wontfix/not planned/out of scope/duplicate),
  `upstream-deferred` (deferred/on hold/needs info or unknown stars),
  `upstream-eligible` (stars ≥ 1000), else `upstream-ineligible`.
- Matching is by `<!-- upstream-discussion:<number> -->` marker only, never
  title. Auto-close when `ct/<slug>.sh`/`vm/<slug>-vm.sh` exists locally or
  the upstream discussion is closed/answered.

## Milestone 3 — .github/workflows/heretek-sync-discussions.yml

- `schedule: cron "0 */6 * * *"` + `workflow_dispatch`; permissions
  `contents: read`, `issues: write` (only `GITHUB_TOKEN`); repo guard
  `github.repository == 'Heretek-AI/ProxmoxVE'`; `concurrency` group prevents
  overlapping runs. Steps: SHA-pinned `actions/checkout`, SHA-pinned
  `actions/setup-python`, then `python3 heretek/scripts/sync_discussions.py`.
- Acceptance: `yaml.safe_load` parses (permissions `{'contents': 'read',
  'issues': 'write'}`, cron `0 */6 * * *`); checkout pin present (1 match).

## Milestone 4 — heretek/lib/tap-pkg.func & check_tap_manifest.py

- `tap-pkg.func`: `tap_pkg_install` / `tap_pkg_update` / `tap_pkg_rollback`.
  Strict allowlist (`^[a-z0-9][a-z0-9._-]{0,63}$`, no `..`/leading dot) on
  pkg/version/arch; `flock -n` on `/opt/<pkg>/.update.lock`; downloads
  `manifest.json` + `.tar.zst` + `SHA256SUMS` from
  the immutable `<pkg>-<version>` release resolved from the registry
  version in `pkg/packages.json` (legacy latest bases and `TAP_RELEASE_BASE`
  overrides translated); refuses install when SHA256SUMS and manifest disagree
  or when no checksum is recorded; verifies sha256 before extraction;
  extracts to staging then renames; atomic `current` symlink swap via
  `.current.new` + `mv -Tf`; outgoing version preserved in `.previous`.
- `check_tap_manifest.py`: contract v1 validator (`schema == 1`, non-empty
  `packages`/`artifacts`, name/version/arch allowlist, 64-hex sha256,
  `file == <name>-<version>-<arch>.tar.zst`); duplicates are warnings unless
  `--strict-duplicates`; exit 0/1/2.
- Acceptance: `bash -n` + `shellcheck --severity=warning` exit 0;
  `py_compile` exit 0.
- Local smoke (scratch `/tmp/opencode/taprel`, `file://` base): install
  1.0.0 → update 2.0.0 (`.previous=1.0.0-x86_64`) → rollback → 1.0.0;
  `../evil` refused; corrupted SHA256SUMS refused (`manifest/SHA256SUMS
  mismatch`); held `flock` refuses concurrent install, succeeds after release.

## Milestone 5 — heretek/tests/e2e/ dockur/proxmox harness

- `bootstrap-dockur-pve.sh`: idempotent `/etc/pve/storage.cfg` (`dir: local`
  → `/var/lib/vz`, content `images,rootdir,vztmpl,iso,backup`), `/dev/loop0..7`
  creation, `securityfs` mount with `lxc.apparmor.profile = unconfined`
  fallback appended once to the LXC common config.
- `run-ct-test.sh <ct_script> [probe_cmd]`: runs the script with the full
  unattended contract (`mode=default`, `PHS_SILENT=1`,
  `TERM=xterm-256color`, `SSH_CLIENT=""`, `var_timezone=UTC`, `var_brg=vmbr0`,
  `var_net=dhcp`, `var_unprivileged=1`, `var_verbose=yes`, `</dev/null`),
  discovers the created CTID via `pct list` delta (upstream core allocates
  its own next-free ID — do not assume a fixed ID), verifies `running`,
  probes via `pct exec`, runs in-CT `/usr/bin/update`, and always tears down
  only the CT that run created (EXIT trap; never destroys pre-existing CTs).
- Acceptance: `bash -n` + `shellcheck --severity=warning heretek/tests/e2e/*.sh`
  exit 0. No-arg invocation exits 1 with usage.
- Live observation (host evileye, *not* dockur — local sandbox has real PVE):
  `ct/caddy.sh` under the unattended env created CT 100, deployed Caddy, then
  failed on its interactive xCaddy prompt (`read` on `</dev/null`) — that
  script needs a non-interactive default or a probe-tolerant path; harness
  teardown correctly refused to destroy the pre-existing-ID CT in that first
  (buggy) version. The delta-discovery fix above is verified by code
  inspection + lint; a full live re-run was not repeated to avoid churning
  host containers. Dockur-on-`ubuntu-latest` remains `not verified` live
  (see Milestone 6 fail-fast checks).

## Milestone 6 — .github/workflows/heretek-script-test.yml

- Triggers: `pull_request` (paths `ct/**`, `install/**`, `vm/**`,
  `heretek/**`, `tests/heretek/**`, self), nightly `schedule`
  (`17 3 * * *`), `workflow_dispatch` with `runner`
  (`ubuntu-latest`|`self-hosted`) and optional `ct_script` inputs.
- `static-gates`: SHA-pinned checkout/setup-python, shellcheck
  (`--severity=warning --exclude=SC1090`) over Heretek shell files,
  `python3 -B -m unittest discover -s tests/heretek`, py_compile of both
  Python helpers.
- `dockur-e2e`: fails fast with an explicit diagnostic if `/dev/kvm` or
  `/dev/fuse` is missing (REQUIRE_KVM=N hint, re-dispatch `self-hosted`);
  chooses the changed `ct/*.sh` or falls back to `ct/caddy.sh`; starts
  `dockurr/proxmox` privileged with KVM/FUSE + checkout bind-mounted at
  `/work`, waits for guest `pct`, runs bootstrap + `run-ct-test.sh`, always
  removes the container. Permissions: `contents: read` only; no
  `pull_request_target`, no secrets.
- Acceptance: YAML parses; permissions `{'contents': 'read'}`; all `uses:`
  are 40-char SHA pins (`fbc6f39…`, `a26af69…`). Live dockur execution on
  `ubuntu-latest` remains `not verified` (Phase 3 caveat); the preflight
  diagnostic covers the expected failure mode.

## Milestone 7 — Unit tests (tests/heretek/) & final verification

- `tests/heretek/test_sync_discussions.py` (24 tests): template parsing
  (all 8 sections, missing/unknown headings), star parsing, slugify,
  marker extraction, label mapping (eligible/ineligible/wontdo/deferred/
  unknown-stars), plan create/update/unchanged, auto-close on
  script-exists/upstream-closed/upstream-answered, title-only non-match,
  PR filtering, deterministic ordering, real-repo slug scan.
- `tests/heretek/test_check_tap_manifest.py` (13 tests): valid manifest,
  artifacts alias, schema errors, empty packages, sha256 format (incl.
  uppercase rejection), filename contract, traversal names, `latest`
  rejection, duplicate warn-vs-strict, non-object entries.
- `tests/heretek/test_tap_pkg.py` (9 tests): drives the real `tap-pkg.func`
  against a fake `file://` release — install, latest-resolution, checksum
  mismatch refusal, atomic upgrade + rollback (`.previous` preserved),
  rollback-without-previous failure, traversal/invalid-version refusal,
  `flock` contention refusal then success after release.
- Bugs found by the new tests and fixed in Milestones 2/4 code:
  1. `tap-pkg.func` `_tap_pkg_resolve_version` jq program indexed the
     filtered array with `.version` (jq error on `latest` installs);
     fixed with `map(.version // empty) | .[] | tostring`.
  2. `sync_discussions.py` `parse_template_body` absorbed unknown `###`
     headings into the previous section; fixed so any `###` heading ends
     the current section.
- Acceptance (verbatim):
  - `python3 -B -m unittest discover -s tests/heretek -p 'test_*.py' -v`
    → `Ran 46 tests in 0.898s` / `OK`.
  - `python3 -B -m unittest discover -s tests/libosmos -p 'test_*.py'`
    → `Ran 76 tests in 12.037s` / `OK`. (Initially failed with 187 errors
    because Bubblewrap containment was unavailable in the sandbox; after
    `apt-get install -y bubblewrap` the suite passes unchanged — the
    suite itself was not modified.)
  - `git diff --check` → exit 0.
  - `shellcheck --severity=warning --exclude=SC1090` over all Heretek
    shell files → exit 0; all 8 `heretek-*.yml` workflows parse as YAML.
  - `git diff --name-only main..HEAD` lists only Heretek-owned paths
    (`.github/workflows/heretek-*.yml`, `docs/**`, `heretek/**`,
    `tests/heretek/**`, including the brief commit's
    `docs/ARCHITECTURE_SPEC.md` / `docs/IMPLEMENTATION_PROMPT.md`) — no
    upstream-owned file modified, per `docs/FORK.md`.

## Definition of Done

- [x] `heretek-upstream-sync.yml` `actions/checkout` SHA-pinned
- [x] `heretek/scripts/sync_discussions.py` + `heretek-sync-discussions.yml`
      implemented and tested
- [x] `heretek/lib/tap-pkg.func` + `heretek/scripts/check_tap_manifest.py`
      implemented and tested
- [x] `heretek/tests/e2e/` + `heretek-script-test.yml` implemented and linted
      (live dockur-on-ubuntu run: not verified — preflight fails fast)
- [x] `tests/heretek/` (46) and `tests/libosmos/` (76) suites pass
- [x] `shellcheck` and `git diff --check` pass
- [x] `docs/NOTES.md` updated with verification evidence
- CLI: `--dry-run`, `--max-pages N`, `--fixture <path>` (offline planning),
  `--repo-root`. Live mode uses `GITHUB_TOKEN` and ensures the 5 labels.
- Acceptance: `python3 -B -m py_compile heretek/scripts/sync_discussions.py`
  exits 0. Fixture dry-run (scratch `/tmp/opencode/syncfixture/fixture.json`):
  `create=1 (101 MyApp, eligible), update=1 (102 TinyTool→#5001),
  close=2 (103 Caddy script-exists via ct/caddy.sh, 104 upstream-answered)`,
  and a second run is byte-identical (deterministic). No `shell=True` in file.
