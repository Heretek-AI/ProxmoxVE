# E2E test-suite improvement proposal — ProxmoxVE + homebrew-tap

> **Status: proposal only — nothing here is implemented.** Branch
> `waves/testing-proposal`, based on `origin/main` of Heretek-AI/ProxmoxVE
> (`27fccdaf9`) and Heretek-AI/homebrew-tap (`b7629c4`) at audit time.
> Date: 2026-12-15. Author: layer-1 lead synthesis of a 5-agent layer-2 team
> (see §2). Every path/line cited was read in the audited trees; upstream
> claims cite the upstream file they were read in.

## 1. Thesis in one paragraph

Neither repo lacks tests. Both lack tests **at the boundary where the failure
later escapes**:

- ProxmoxVE: the strongest guards (embedded-heredoc ShellCheck, Sonar-pattern
  approximation) run **only in lefthook-local**, never in CI
  (`lefthook-local.yml:42-47`); the full contract suite does not run on
  `frontend/**`-only PRs (`.github/workflows/heretek-script-test.yml:16-23`);
  the dockur E2E runs **one** changed ct under fixed 1024 MB / 8 GB caps
  (`heretek/tests/e2e/run-ct-test.sh:87-89`, workflow `:165-171`) and the
  63 catalog "E2E waiver" notes are prose no code reads.
- homebrew-tap: the standalone **publish** job (Landlock sandbox, patchelf
  rpath pass) has literally never run on a PR head — it is
  dispatch/release-only — so its failures are discovered one merged PR at a
  time (3 iterations for Landlock alone, §3); `brew test-bot` is already used
  (`.github/actions/brew-bottle-build/action.yml:202-205`) but without
  `--added-formulae`, so new-formula audit (`brew audit --new`) never fires;
  npm installs have no retry/socket hardening except one formula
  (`Formula/fider.rb:48`).

The proposal is therefore mostly **boundary moves**, not new test suites:
promote lefthook-only guards into CI, run publish-shaped and macOS-shaped
checks on the PR head, make waivers machine-readable with expiry, and adopt
the two upstream patterns that are cheap (test-bot invocation shape,
upstream's phase-budget/matrix discipline) while explicitly not copying the
ones that need lab hardware we do not currently have online (§9).

## 2. Team roster and leg verdicts (evidence base)

Five layer-2 researchers ran in parallel, research-only (no edits), each
required to cite `file:line` or URL per claim:

| Leg | Scope | One-line verdict |
|---|---|---|
| A | Upstream `community-scripts/ProxmoxVE` + `ci` + `core` repos | Upstream today is *not* purely static: real guest execution exists, but it lives in the separate `ci` repo (`pve-run-script.sh`, 90 min build / 30 min update budgets, max-10 app matrix, base→PR upgrade mode); the scripts repo itself holds only trigger stubs and has **no ShellCheck at all** at HEAD. |
| B | Homebrew `test-bot`, `Homebrew/actions`, tap-new template, homebrew-core, shivammathur/homebrew-php, chenrui333/homebrew-tap | Our tap already calls `brew test-bot --only-formulae`, but misses its load-bearing options: no `--added-formulae` (so no `brew audit --new`), deleted formulae silently dropped, no post-publish bottles-fetch, no failed-bottle/linkage-output surfacing. |
| C | Internal audit, ProxmoxVE (15 gates, 188 test files) | CI gates are real but path-filtered and partly lefthook-only; 340 Heretek-owned ct scripts (`ct/*.sh` total 973) are covered by generic contracts, only ~82–142 have dedicated per-app tests; updater harness adopted in **2 of 188** test files; no port registry, no uniqueness check on `interface_port`. |
| D | Internal audit, homebrew-tap (17 workflows, sampled 8 formulae) | Only **two** `macos-26` jobs exist repo-wide (25 ubuntu vs 2 macos); standalone validate job runs `--dry-run --script-only` so patchelf/Landlock are never exercised pre-publish; exactly one `--maxsockets 1` in the whole repo; port test checks registry-internal uniqueness, not formula-vs-registry port values. |
| E | Failure-class ledger (git history both repos, gh runs/PRs) | 7 of 8 supplied failure classes **verified** with commits/run IDs; class 7 verified only in part (caps yes, "offline waives installs" not found — the workflow fails fast instead); class 6's "secret-placeholder" sub-pattern not separately found. Counts: 123 sonar-subject commits on ProxmoxVE main, ≥5 port-renumber commits, 3 standalone-publish PR iterations. |

Where a leg marked a claim UNVERIFIED, this proposal does not build on it
(upstream live-host state, whether any tap workflow does a post-publish
fetch, exact `--strict` RuboCop cop list — all flagged unverified by B/A).

## 3. Failure-class ledger (verified)

From leg E, cross-checked against legs C/D file reads. "Escaped why" is the
design input for §6.

| # | Class | Verdict | Escaped why (one line) |
|---|---|---|---|
| 1 | npm registry egress kills bottles (Dasharr: run `49695650278`, 3 attempts, Linux EACCES + macOS ENOTFOUND; fider `--maxsockets 1` precedent `Formula/fider.rb:48`) | Verified (1 run, 3 attempts; precedent in 1 formula, keila also carries it) | No tap-wide fetch-hardening standard; each npm formula re-derives it. The Dasharr fix commit itself says this is mitigation, not a cure for runner DNS/egress outages — so the goal is *not redoing attempts*, not immunity. |
| 2a | Standalone publish: Landlock `deny_read_home` breaks `~/.gitconfig` read, then `deny_write_homebrew_repository` breaks Taps write (PRs #195 → #203 → #205, runs `49697039660`, `49700834625`) | Verified, 3 iterations | Publish job is push/dispatch-only; PR CI never runs ingestion steps, and two fixes were scoped at the wrong level (step vs job vs sandbox boundary). Workarounds now live only in the publish job (`.github/workflows/build-standalone.yml:131-155,286-366` on tap main). |
| 2b | patchelf rpath pass dies on `ar` archives, overwrites wheel `$ORIGIN` RPATHs (Nutify, PR #210, run `49701145806`); adjacent read-only-keg failure (crawlab) | Verified (fix commit `20669b7`; gates now in `pkg/build-standalone.sh:757-777,799-834`, `chmod u+w` at `:165-172`) | Builder ran patchelf type-blind on every file; no pre-merge fixture staged an `ar` archive or a wheel with `$ORIGIN` RPATH. Regression tests were added *in the fix commit* — the gate now exists but post-dated the failure. |
| 3 | Bottle linkage declared late (Icecast: declared `openssl@3`, linked `@4`/`libxcrypt` transitively; Photoview: `pkgconf` masked by shared dev-prefix PATH; analogous cal-com/Prisma `openssl@3`) | Verified, 3 formulae | Dev prefix masks undeclared deps; configure auto-enables optional modules. Caught only by clean CI bottle builders, post-push. Note (B §1.3): `brew linkage --test` *does* hard-fail undeclared **and** indirect deps — the catcher exists inside test-bot; the escape is that local/`test_local_tap.sh` never runs it in a scrubbed prefix. |
| 4 | macOS-only breaks invisible on Linux (BSD `sed -i`; glibc-shaped `thread.c` vs Darwin; Bash 3.2 `wait -n` in Dasharr; test-env nil mediainfo in Taggarr under test-bot) | Verified, all 4 sub-instances (commit bodies verbatim) | Linux-first authoring; macOS runs late (bottle matrix); local macOS hosts mask missing binaries via system PATH (`/usr/bin/mediainfo`). B's key finding: test-bot has *no* shell-portability linter — real macOS execution is the only catcher, so runner coverage *is* the gate. |
| 5 | Contracts drift at merge time (cal-com `COMMUNITY_SCRIPTS_URL` missing default; round 1 PR #975 fixed 17 installs + OS-enum/NSAPP/ordering; round 2 PR #982 caught cal-com) | Verified, 2 drift-fix PRs | The contract suite (#973) merged *after* the apps it governs; per-app PRs ran only their own tests; nothing re-ran the full suite against the merged tree. C adds: `frontend/**`-only PRs skip the suite entirely (path filter), and upstream-sync heads skip G1/G3 by design. |
| 6 | Sonar/CR churn post-push (S5332 scheme literals dominant; duplication subset) | Verified for scheme-literals/duplication — **123 sonar-subject commits** on ProxmoxVE main (71 S5332, 37 "scheme-less"); secret-placeholder sub-pattern **not** separately verified | SonarCloud is async post-push; embedded heredoc bodies were invisible to outer ShellCheck until `691574041` (#967). The shift-left guard exists (`heretek/scripts/check_sonar_patterns.sh`, 426-entry allowlist) but is **lefthook-local only** (C G14). |
| 7 | E2E dockur caps (1024 MB RAM / 8 GB disk defaults at `heretek/tests/e2e/run-ct-test.sh:87-89`) waive most real installs | **Partial**: caps verified exactly; "offline waives installs" **refuted as stated** — workflow fails fast on missing KVM/FUSE (`heretek-script-test.yml:129-149`), and the only "offline waiver" in tree is github-runner *registration* skipping (`test_github_runner.py:321`). The real gap (C §4): 63 prose waivers are unenforced — the capped test runs anyway or passes vacuously on the default `pct exec true` probe (`run-ct-test.sh:117-120`) | Caps are fixed constants overriding each script's own declared resources; waiver prose has no consumer. |
| 8 | Port-registry collisions 18028/18030 | Verified with nuance: **no duplicates on merged main today** — collisions were cross-branch (18030: nutify vs dasharr PR #191; 18028: photo-gallery PR #184 vs rybbit); ≥5 renumber commits cite the colliding PR | ~50 concurrent branches read the same registry and independently pick "next free"; CI uniqueness (`tests/test_repo_consistency.py:64-83` on tap main) validates only within one branch's tree, and doesn't compare the formula's service port to the registry value (D §6). Note: ProxmoxVE catalog `interface_port` duplicates (3000 ×27, 8080 ×47…) are *by design* (per-LXC isolation) and are **not** this class. |

## 4. Current gates — catch/miss summary (condensed from C and D)

### ProxmoxVE (`27fccdaf9`)

| Gate | Catches | Misses |
|---|---|---|
| `heretek-pr-checks.yml` upstream-files + shellcheck (warning, SC1090-excl.) + pinned typos | Upstream-file edits, shellcheck on touched Heretek scripts, typos in PR diff | Python contracts never run here; untouched files; heredoc bodies |
| `heretek-script-test.yml` static gates (shellcheck + **full 188-file suite ×2**, normal + hermetic `env -i`) | Contracts/pairing/schema drift *introduced by path-matching PRs* | `frontend/**`, workflow-only, docs PRs; no timeout (6 h default); tap-manifest step is `\|\| true` (`:109`, advisory) |
| dockur E2E (`heretek-script-test.yml:111-234`, 45 min job / 15 min readiness) | One real create→probe→`/usr/bin/update`→teardown in a dockurr/proxmox guest | Only **first** changed ct (`head -n 1`); VM scripts uncovered; >1 GB/8 GB apps must fail or vacuously pass; guest image unpinned `:latest` (`:199`); probe defaults to `pct exec true`. Self-hosted runner documented OFFLINE 2026-12-15 (`:7-13`) → queued dispatches |
| Lefthook (`lefthook.yml` + `lefthook-local.yml`) | gitleaks, json/toml, typos, workflow-audit, **embedded-shellcheck + sonar-patterns** | Missing tool = WARN-skip locally; embedded/sonar guards **never in CI** (verified: zero references in `heretek-*.yml`); qlty advisory by design |
| `main-health.yml` hourly | Same suite on main, opens/closes one tracking issue | Post-merge alerter (up to 1 h late), not a gate; single non-hermetic run |
| Updater harness (`tests/heretek/_updater_harness.py`, 778 lines) | Sandbox extraction/stubbing of `update_script()`, call-order assertions, no network/root | Adopted by **2 of 188** test files; ~186 hand-roll static text assertions |
| Frontend CI (`heretek-frontend.yml`) | JSON syntax, Next build | No `test` script exists in `frontend/package.json`; `lint`/`typecheck` defined but never run in CI; catalog schema is contracts' job, not run on frontend-only PRs |

### homebrew-tap (`b7629c4`)

| Gate | Catches | Misses |
|---|---|---|
| `lint-and-test.yml` (20/15 min) | `readall --os=all --arch=all`, `brew style`, `brew audit --strict --tap`, repo unit tests, shellcheck, actionlint | **Never runs `brew test`**; audit is `--strict` but never `--new --online`; **no `pin_sync.py --check` step**; Ubuntu-only |
| Bottle build (`build-hosted.yml` → `.github/actions/brew-bottle-build/action.yml`) | `brew test-bot --only-formulae` builds + runs `test do`; hard gate on `steps_output.txt`/`skipped_or_failed_formulae` (`action.yml:190-213`); Tier1/2 `validate_bottle.py` when variant set | No `--added-formulae` → no `--new` audit; deleted formulae dropped by `scripts/classify_changed_formulae.py:82-85`; Tier1/2 **silently skips** (exit 0) if python/spec/keg absent (`action.yml:225-252`); Tier1 required-libs check is a no-op (`validate_bottle.py:175-180`) and macOS linkage check is `otool -L` listing only (`:149-173`); runners: single `macos-26` + ubuntu (no Intel, no Linux arm64) |
| `build-standalone.yml` validate (15 min, ubuntu) | YAML, `packages.json` jq + registry subset, `tests/test_standalone_pkg.py`, shellcheck, `--dry-run --script-only` smoke on a fake shell-script prefix | Dry-run **skips patchelf entirely** (`pkg/build-standalone.sh:139-142`); PR paths exclude `Formula/**`; Landlock ingestion paths exercised only at publish |
| `build-standalone.yml` publish (60 min, dispatch/release only) | Real `build-standalone.sh` + `pkg/validate-standalone.py` (ELF/`$ORIGIN`/PT_INTERP/DT_NEEDED checks are thorough: `validate-standalone.py:374-576`) | `brew install … \|\| brew install --build-from-source` (`:367-368`) masks first failure; sandbox workarounds are publish-job-only; **no extract-and-boot smoke** of the produced tarball in a clean prefix |
| `scripts/test_local_tap.sh` (manual, PR-template checkbox) | sync, style, `audit --strict`, unit tests, README check | No `brew test`, no test-bot formulae run; uses shared registered tap unless `HERETEK_TAP_PATH` set |
| Port/pin guards | `tests/test_repo_consistency.py` uniqueness+presence; `pin_sync.py --check` in lefthook + publish (`publish.yml:293-296`); staged-inputs guard in lefthook | Uniqueness is within-branch only; formula service-port value never compared to registry; `pin_sync --check` absent from lint job; autobump writer silently no-ops when ledger/package missing (`update_formulae.py:886-892`) |
| Sampled `test do` blocks (8 formulae) | Photoview/Gamevault boot live servers; others assert `--help`/`--version`, keg layout, caveats, `ldd` targets | Most never boot the server (nutify/fider/bluesky-pds read-only); tests run **only** inside bottle builds — not in lint or `test_local_tap.sh` |

## 5. Adoptable upstream patterns (from A and B)

**From upstream ProxmoxVE/`ci` (A):**

1. **Thin stub + external reusable workflow** (`pr-script-test.yml` is a 75-line
   stub delegating to `community-scripts/ci`): triggers/concurrency/permissions
   differ per repo, harness is shared. Adoptable here only as a *shape* — we
   cannot run their harness without `proxmox-test`/`incus-test` lab hosts
   (see §9, decision D2).
2. **Matrix discipline**: `MAX=10` scripts/run with overflow *named*, per-script
   platform/OS splits derived from the script itself (`msg_menu` →
   debian+alpine; `update_script()` body-diff base-vs-head → extra upgrade
   job), `fail-fast: false`, draft PRs excluded, partial runs given distinct
   check names so they cannot impersonate the full check.
3. **Phase budgets with rationale comments** (build 90 m, update 30 m ×2, job
   180 m `ci:438`; helpers 20 m "a hang must not hold the report"). Heretek
   currently sets almost no `timeout-minutes`.
4. **Never cancel a building guest**: `cancel-in-progress: false` + noop-group
   for non-action events (A §4). Our dockur opposite (`true` + `docker rm -f`)
   is the documented-safe pairing for disposable containers — keep per-tier.
5. **Second-update idempotence + restart-stability window** in the real-host
   harness (update twice; second must report nothing-to-do; `NRestarts`
   compared over 60 s). The *assertions* are portable to our updater harness
   and dockur tier even without their hosts.
6. **Rate-limit containment**: read-only token for release lookups only;
   update-phase GH rate-limit ⇒ status `error: could not be tested`, not a PR
   failure; `curl --retry 3` on tarball fetches.
7. **Static-gate shapes from `core`**: two-stage ShellCheck (blocking
   `severity=error`, report-only warnings with per-code counts, SC1091
   excluded for runtime-sourced files) and a **single-grep repo-url gate**
   (`check-script-repo-url.yml`, 27 lines) — both copyable as `heretek-*.yml`
   without touching upstream-owned files. (Heretek already blocks at warning
   on owned files; the adoptable delta is the report-only tier + summary.)
8. **Weekly drift trio** (Node/PHP/Python, staggered, drift PRs + closed-PR
   recording issue): Heretek has Node only; PHP/Python files are copy-adaptable
   modulo runner label availability (unverified).

Explicitly **not** adoptable for free (A §5): anything needing
`proxmox-test`/`incus-test`/`coolify-runner` labels, PocketBase secrets, or
core-engine bootstrap compatibility with our legacy `misc/*.func` engine
(fork-engine compatibility with their URL-rewrite harness is unverified);
`verify-split-files.yml`'s hand-enumerated dual test lists (595 lines) —
our `unittest discover` glob is strictly better, keep it.

**From Homebrew test-bot practice (B):**

9. **`brew test-bot --only-formulae` full lifecycle** (B §1.2): audit mode
   depends on added-vs-existing (`--new`/`--strict` vs `--git --skip-style`);
   bottle → uninstall → **install from bottle → linkage + test on the bottled
   keg** (this sequence, not any linter, is what catches relocation breaks);
   `brew linkage --test` hard-fails undeclared *and* indirect deps (the
   Icecast `@3`-declared/`@4`-linked shape), while `--strict` rpath checks are
   warn-only in tap CI by design; `brew test` deliberately runs **without**
   `--retry`; no test block = silently skipped (test-bot does not catch that).
10. **Canonical CI shape** (tap-new template / core / php / chenrui333):
    `--only-cleanup-before` → `--only-setup` → `--only-tap-syntax`
    (`readall --os=all --arch=all`, style, audit `--except=installed`) →
    `--only-packages-detect` (one job; outputs `testing/added/deleted_formulae`
    + `formulae_to_fetch`) → `--only-formulae` per runner → `post-build`
    summaries + failed-bottle separation + `--only-cleanup-after`.
    Publish is *never* test-bot: separate `pr-pull`/`pr-upload` workflows,
    with **attestation** (`actions/attest`) in the tap-new publish template
    and an opt-in `--only-bottles-fetch` post-publish verification in core
    (merge-queue).
11. **Caching that matters**: rubygems cache keyed by OS+version+arch derived
    from setup-homebrew outputs (we already do the rubygems part); core
    *deletes* package-manager caches between formulae to prevent poisoning —
    relevant to any npm-cache design below (cache in CI layer, never in the
    bottle).

## 6. Phased plan

Effort key: S ≤1 dev-day, M 2–5 dev-days, L ≥1 week (excluding review cycles).
"Flake boundary" states honestly what the item does *not* fix.

### Phase 0 — boundary moves, days not weeks (all S)

| ID | What | Where | Catches | Effort | Risk / flake boundary |
|---|---|---|---|---|---|
| 0.1 | Run the full contract suite on **`frontend/**`-only PRs** and on `upstream-sync` heads: add `frontend/**` to `heretek-script-test.yml` paths (or a contracts-only job in `heretek-pr-checks.yml` triggered on `frontend/public/json/**`), and drop the head-ref exclusion for the contracts leg only. Keep G1/G3 exclusions for upstream-sync. | ProxmoxVE `.github/workflows/heretek-script-test.yml`, `heretek-pr-checks.yml` | 5 | S | Suite runtime on JSON-only PRs (~minutes). Does not fix post-merge drift from *other* PRs landing first — that's 1.6's re-run-on-merge-base condition. |
| 0.2 | **Promote lefthook-local guards to CI**: run `heretek/scripts/check_embedded_shell.sh` + `check_sonar_patterns.sh` on the PR diff in `heretek-script-test.yml` static gates (diff-mode instead of staged-diff; reuse the impls, no rewrite). These are the guards that already exist (`lefthook-local.yml:42-47`) but never run in CI. | ProxmoxVE `heretek-script-test.yml`; impls `heretek/scripts/check_*.sh` | 6 (and heredoc shell) | S | 426-entry allowlist means pre-existing instances stay grandfathered; boundary is *new* instances. Fail-closed tool absence must match CI policy, not local WARN-skip. |
| 0.3 | **test-bot invocation alignment, part 1**: pass `--added-formulae` (from classify output) and `--deleted-formulae` to `brew test-bot --only-formulae` in the composite action; stop dropping deleted files in `scripts/classify_changed_formulae.py:82-85` (emit a deleted list; deleted-formula `brew uses` check then comes free from test-bot). | tap `.github/actions/brew-bottle-build/action.yml:185-205`, `scripts/classify_changed_formulae.py`, `build-hosted.yml` plan job | 3, 4 (audit tier) | S | `--new` audit is online-flavoured; test-bot auto-skips online checks >5 formulae — acceptable, matches core. Deleted-formula failures will be new reds on genuinely broken removals (intended). |
| 0.4 | **`pin_sync.py --check` in lint job + compare formula service-port value to registry** in `tests/test_repo_consistency.py` (today: registry-internal uniqueness + name presence only, `:64-83`). | tap `.github/workflows/lint-and-test.yml`, `tests/test_repo_consistency.py` | 8 (within-branch half) | S | Catches within-branch drift only; cross-branch is Phase 2 (2.2). |
| 0.5 | **npm hardening standard + regression grep**: every `npm ci`/`pnpm install`/`yarn install` in `Formula/*.rb` must carry the tap standard (socket serialisation per fider precedent `--maxsockets 1` for npm; fetch-retry config for pnpm/yarn equivalents), enforced by a repo-consistency test like Dasharr's. Installer `ENV["HOME"]` isolation (present in only 4 formulae: mcaptcha/nutify/openregex/phanpy) becomes the template default for npm/pnpm formulae. | tap `Formula/*.rb` (template), `tests/test_repo_consistency.py`, `scripts/test_local_tap.sh` (document `HERETEK_TAP_PATH` scrubbed run) | 1 | S–M | Boundary stated in the Dasharr commit: mitigation for socket-exhaustion flakes, **not** a cure for runner DNS/egress outages. `--maxsockets 1` costs wall-time; measure on one formula before mandating pnpm/yarn shape (D2/D3). |
| 0.6 | **dockur caps from the script, image pinned**: `run-ct-test.sh` defaults `var_ram`/`var_disk`/`var_cpu` from the ct script's own `var_*` defaults (fall back to 1024/8 only when undeclared); pin `dockurr/proxmox` by digest instead of `:latest` (`heretek-script-test.yml:199`). | ProxmoxVE `heretek/tests/e2e/run-ct-test.sh:87-89`, `.github/workflows/heretek-script-test.yml` | 7 | S | Bigger guests = slower/flakier dockur runs; cap the script-derived values at the job's proven envelope and let the waiver registry (1.6) own the exceptions. |
| 0.7 | **Timeouts everywhere missing** (observed: tap `publish.yml` pr-pull job has none; ProxmoxVE jobs mostly none → 6 h default), sized as sum-of-phases with a rationale comment (upstream pattern A §4.3). | Both repos' workflows touched by Phase 0/1 anyway | flake cost of 1, 7 | S | Pure hygiene; do opportunistically per touched workflow, not as a big-bang sweep. |

### Phase 1 — publish-shaped, macOS-shaped, and tiered proof (M each)

| ID | What | Where | Catches | Effort | Risk / flake boundary |
|---|---|---|---|---|---|
| 1.1 | **Publish-shape dry run on PR heads**: new `pull_request` job (or dispatch-on-branch) that runs the *ingestion half* of `build-standalone.yml` publish — HOME isolation, core pre-tap, token extraheader plumbing, `build-standalone.sh` real (non-dry-run) pass, validator — with push/upload steps disabled and dummy credentials. The shadow job must be kept in sync with publish by construction (shared composite action), or it decays into a second copy that lies. Verdict on "local Landlock-mode dry run": a *local* script replicating the env isolation (`GIT_CONFIG_GLOBAL`→temp, `HOME`→scratch, pre-tap outside sandbox) is cheap and useful for authors, but it cannot replicate Landlock policy denials — only the CI job on the real runner observes those. Ship both: local script for authoring, CI shadow job as the gate. | tap `.github/workflows/build-standalone.yml` (extract composite), `pkg/build-standalone.sh`, new `scripts/standalone_publish_dryrun.sh` (local, optional) | 2a | M | Dummy-token job must never hold publish secrets (upstream principle: test jobs run PR code, `contents: read` only). Boundary: proves steps *can* run sandboxed; does not prove the real publish (secrets, GHCR push) — that remains post-merge by necessity, but its failure surface shrinks to credentials/upload only. |
| 1.2 | **Builder fixture tests + extract-and-boot smoke as a gate**: (a) extend `tests/test_standalone_pkg.py` with staged keg fixtures — `ar` archive, wheel `.so` with `$ORIGIN` RPATH, read-only (0555) files — driven through the real patchelf pass (the post-fix regression tests are the seed; make the fixture set a permanent checklist). (b) After `validate-standalone.py`, extract the produced tarball into a **clean prefix with scrubbed PATH** (no brew) and run the package's smoke (`--help`/`--version` or its formula `test do` boot probe where one exists). Wire (b) into both validate and publish jobs. | tap `tests/test_standalone_pkg.py` (fixtures at `:717-1320` area), `pkg/validate-standalone.py`, `.github/workflows/build-standalone.yml` validate+publish | 2b, 3 (standalone side) | M | Boot smoke needs per-package probe definitions (which binary, what "boots" means); start with `--help`-class probes + the 2 formulae that already boot live (photoview/gamevault pattern). Boundary: proves the *tarball* runs standalone; bottle relocation remains test-bot's job (1.3). |
| 1.3 | **test-bot alignment, part 2** (B §3): per-runner `--only-tap-syntax` (drop the hand-rolled lint divergence: add audit `--except=installed`; typecheck is official/typed-taps only — skip unless we opt in, D7); post-build linkage/bottle output summaries + failed-bottle separation (core `post-build` shape); `--only-cleanup-after` on self-hosted; Tier1/2 validator must **fail loudly instead of silently skipping** when python/spec/keg absent in a variant build, and Tier1 required-libs no-op (`validate_bottle.py:175-180`) either implemented from `validation-specs.json` or deleted. Post-publish `--only-bottles-fetch` verification job (fetch published bottles back by tag; core merge-queue pattern) — publish currently has no fetch-back check. | tap `.github/actions/brew-bottle-build/action.yml`, `.github/workflows/lint-and-test.yml`, `publish-bottles.yml`/`publish.yml`, `.github/scripts/validate_bottle.py` | 3, publish integrity | M | `--except=installed` changes lint semantics (audit the tap, not the runner's installed set) — expect a one-time findings triage. Bottles-fetch adds a post-publish check, not a pre-merge gate; label it honestly. |
| 1.4 | **macOS proof tier**: (a) make the existing `macos-26` bottle job a *required* PR check for formulae without `depends_on :linux` (today: 25 ubuntu vs 2 macos jobs repo-wide; linux-only formulae correctly excluded by `classify_changed_formulae.py:96-100`). (b) Add `brew test` (formula test blocks) to `scripts/test_local_tap.sh` behind the `HERETEK_TAP_PATH` scrubbed-prefix mode, so authors can reproduce test-env-nil class failures (Taggarr) locally. (c) Cheap textual guards in repo-consistency tests for the *known* BSD/bash-3.2 shapes in formulae that claim macOS support: bare `sed -i` without suffix in generated launchers, `wait -n`, `mapfile` under `#!/usr/bin/env bash` (present today in linux-only openregex/whishper — correctly out of scope until they claim macOS). No shellcheck-macOS-config step: B found no such thing upstream; real macOS execution is the catcher. | tap `build-hosted.yml`, `scripts/test_local_tap.sh`, `tests/test_repo_consistency.py`; branch-protection setting (out-of-tree) | 4 | M | `macos-26` is the only GitHub-hosted macOS runner in the current matrix — Intel/older-macOS coverage is decision D1, costed there. Textual guards catch shapes, not semantics; they complement, never replace, the macOS run. |
| 1.5 | **Hermetic npm/pnpm/yarn caching** (pilot, then standard): runner-local package-manager cache via `actions/cache` keyed by lockfile hash (+ OS/arch), `npm_config_cache` already used by photoview (`photoview.rb:64`) — generalise into the bottle composite env with fetch-retries/timeouts from 0.5; pnpm store-dir and yarn cache analogously. Cache lives in CI only, keyed on lockfiles, never inside the bottle (core's cache-poisoning deletion discipline applies between formulae). **Not** vendoring `node_modules` into git; offline-vendor tarballs only for measured chronic offenders (Phase 2, 2.4). Upstream adoptable micro-pattern: `curl --retry 3` on tarball fetches (A §4). Pilot on one chronic formula, compare attempt counts/wall-time, then decide (D3). | tap `.github/actions/brew-bottle-build/action.yml`, affected `Formula/*.rb` env, `pkg/packages.json` unchanged | 1 | M | Cache poisoning/staleness is the risk; lockfile-hash keys + restore-only-on-exact-match for build jobs. Boundary: removes *repeat* egress per attempt; first-cold builds still egress (by design). |
| 1.6 | **E2E tiering + machine-readable waiver registry with expiry** (ProxmoxVE): Tier 0 = contracts+static (every PR, fast). Tier 1 = dockur with **script-derived caps** (0.6), matrix over changed ct scripts up to a `MAX` (upstream pattern) instead of first-only, probe = service check where the catalog declares one (not default `pct exec true`). Tier 2 = waiver registry: new `tests/heretek/e2e_waivers.json` (app, reason class — caps/docker-nesting/VM/no-probe —, owner, issue link, **expiry date**), consumed by the workflow (waived ⇒ Tier 1 skipped *loudly*, Tier 0 + updater-harness test required instead) and asserted by `test_contracts.py` (waiver exists ⇔ catalog note says waived; expired waiver fails CI). Migrate the 63 prose notes into registry entries; catalog note text becomes generated/checked against the registry, ending prose-only waivers. Also adopt upstream's second-update idempotence assertion into the Tier-1 probe where cheap. | ProxmoxVE `tests/heretek/e2e_waivers.json` (new), `tests/heretek/test_contracts.py`, `heretek/tests/e2e/run-ct-test.sh`, `.github/workflows/heretek-script-test.yml` | 7, 5 (residual) | M | Expiry will force renewal work (that's the point; set initial expiry per D4). Tier-1 matrix multiplies dockur minutes — `MAX` + caps discipline is the cost control. Boundary: waived apps have *updater-harness* proof, not install proof — stated in the registry reason, never silently "green". |
| 1.7 | **Updater-harness adoption drive**: template/generator for `_updater_harness.py` (today 2/188 files), prioritised to Tier-2-waived apps and apps whose catalog declares an `update_script`; new per-app tests default to harness+contracts rather than hand-rolled text asserts. | ProxmoxVE `tests/heretek/_updater_harness.py`, new per-app tests | 5, 6 (heredoc-embedded shell already covered by 0.2) | M (incremental) | Harness gaps (poll-loops need `date_step`, `_updater_harness.py:70-76`) will surface per app; budget fixes as found. This is a rolling drive, not a big-bang migration. |

### Phase 2 — reservation, matrix breadth, and lab-grade proof (L / decision-gated)

| ID | What | Where | Catches | Effort | Risk / flake boundary |
|---|---|---|---|---|---|
| 2.1 | **Upstream `ci` harness pilot — only if hosts exist**: enable the thin-stub `pr-script-test` pattern against *our own* `proxmox-test`/`incus-test`-labelled hosts (needs the `ci` host-setup scripts adapted: lab net, sweeper, single-use VM controller), behind the upstream-style `/test` PR-comment command and `Ready For Testing` label, with their matrix semantics (max-10, upgrade mode, second-update). Gate: a healthy self-hosted PVE host — the current `stx-halo` runner is documented OFFLINE (`heretek-script-test.yml:7-13`), and fork-engine compatibility with their URL-rewrite is unverified (A §5). Until hosts exist, Tier 1 (1.6) is the ceiling. | ProxmoxVE new `heretek-*.yml` stub + host infra (out-of-tree) | 7 (real-install proof) | L (infra-bound) | Largest cost/risk item in this proposal; do not start without D2. Their ARM leg is `continue-on-error` information-only — copy that honesty if adopted. |
| 2.2 | **Cross-branch port reservation**: CI check that a branch's claimed ports (tap `scripts/port_registry.json`) are unclaimed in the **union of open PR registries** (fetch open PR heads' registries; warn first, block per D6), and/or serialise registry-touching merges (merge queue / label bot). The registry `notes` chains (18026→18039) become generated from claims, not hand-written archaeology. | tap new workflow + `scripts/port_registry.json` tooling; process decision | 8 | M | Race window shrinks but never fully closes without merge serialisation; a warn-first rollout avoids breaking ~50 in-flight branches on day one. ProxmoxVE catalog ports are out of scope (per-LXC dupes by design). |
| 2.3 | **Runner-matrix breadth** (core pattern): `brew determine-test-runners`-style computed matrix — Intel macOS, older macOS, Linux arm64 — scoped by formula compatibility simulation instead of static strings. | tap `build-hosted.yml`, classify/determine tooling | 4 (Intel/older-SDK tail) | L | GitHub-hosted Intel/older runners are quota/cost items (D1). tap-new template itself ships `macos-26`+Linux only at HEAD (B §2.2) — breadth beyond that is our choice, not upstream table stakes. |
| 2.4 | **Offline-vendored builds for chronic npm offenders only**: lockfile-keyed `node_modules` tarball as a cached CI artifact / release asset, `npm ci --offline` in the bottle build. Entry criterion: measured repeat egress failures after 0.5+1.5 (attempt counts in workflow runs), not vibes. | tap per-formula build env (exceptions, not standard) | 1 (residual) | M per formula | Supply-chain surface (tarball provenance) + staleness discipline; keep the exception list short and reviewed. |
| 2.5 | **Publish provenance**: `actions/attest` build provenance over bottle tarballs in the publish workflows (tap-new publish template shape, B §2.5), complementing 1.3's bottles-fetch. | tap `publish.yml`, `publish-bottles.yml` | 3-adjacent (publish integrity) | M | Attestation proves *where* a bottle was built, not that formulae are correct — pair with 1.3, don't substitute. |
| 2.6 | **Report-only second tier for static findings**: core's two-stage ShellCheck shape (blocking errors, report-only warnings with per-code summary) for the tap's shell surfaces and ProxmoxVE's upstream-owned files; qlty moves from lefthook-advisory to CI report-only (never blocking in this phase). Duplication (class 6 subset) stays SonarCloud-detected unless a local detector proves itself on the 123-commit backlog pattern — do not build one speculatively. | Both repos, new/changed `heretek-*.yml` + tap lint job | 6 (residual visibility) | M | Report-only tiers rot if nobody reads summaries; assign an owner + a monthly triage, or don't build it (§9). |

## 7. Sequencing and success measures

- **Phase 0** lands in any order; 0.1+0.2 close the two "guard exists but
  doesn't run" holes (classes 5, 6) — highest value per hour in this proposal.
- **Phase 1**: 1.1/1.2 before the next standalone publish wave (they convert
  post-merge publish iterations into PR-head failures); 1.3/1.4 with the next
  bottle-CI change; 1.6 before expanding dockur usage; 1.5 pilot-gated.
- **Phase 2** items are each decision-gated (§10); none is a prerequisite
  for Phase 0/1.

Measures (baselines from leg E/C/D): standalone publish iterations per
standalone PR (baseline 3 for Landlock, target 1); sonar-subject fix commits
per month on ProxmoxVE main (baseline 123 cumulative, target: new-instance
arrivals caught pre-push → trend to ~0); contracts-drift fix PRs (baseline 2
rounds, target 0 — drift caught on the introducing PR); npm bottle attempt
counts per formula per month (baseline: Dasharr 3-attempt death); expanded
waivers with expiry (baseline 63 prose, target: 63 registry entries, 0
expired-undetected); Tier-1 coverage (baseline 1 ct/PR, target: all changed
ct up to MAX).

## 8. What already exists and should be kept (do not rebuild)

- ProxmoxVE equality-asserted contract allowlists (`test_contracts.py:83-440`,
  `_assert_exact` `:598-606`) — the waiver-registry pattern of 1.6 generalises
  a mechanism the repo already trusts.
- The hermetic `env -i` suite rerun and hourly `main-health` alerter.
- tap `validate_bottle.py` Tier1/2 *concept* (fix its silent-skip/no-op holes
  per 1.3 rather than replacing it), `pkg/validate-standalone.py` ELF checks,
  and the post-#210 patchelf gates + regression tests.
- test-bot itself — adopt its invocation shape (B), never fork a custom
  bottle builder.

## 9. Explicitly NOT building

1. **A bare-metal PVE/Incus/ARM lab to copy upstream's `ci` harness wholesale**
   in Phase 0/1 (2.1 is the gated version). Hosts are offline today; the
   maintenance (sweeper, single-use VM controller, lab net) is a permanent
   ops commitment, not a workflow file.
2. **Vendored `node_modules` (or pnpm/yarn stores) committed to git**, and
   retry-forever loops: retries mask outages and inflate wall-time; the
   standard is bounded retries + socket serialisation + CI cache (0.5/1.5),
   vendor tarballs only as measured exceptions (2.4).
3. **Disabling the sandbox to "fix" publish** (no global
   `HOMEBREW_NO_SANDBOX`/`--no-sandbox`): the Landlock workarounds in the
   publish job are correct-shaped; 1.1 exists to *test* that shape pre-merge,
   not to remove it.
4. **A macOS shellcheck/portability linter**: upstream has none (B §4);
   BSD-isms and bash-3.2-isms are caught by executing on macOS runners (1.4)
   plus narrow textual guards for known shapes — a general "BSD-aware
   shellcheck" would be speculative tooling with false confidence.
5. **A custom bottle builder/validator replacing test-bot**, or enumerated
   test-path lists (upstream `verify-split-files` shape): globs and test-bot
   already cover us better.
6. **Port-uniqueness enforcement over ProxmoxVE catalog `interface_port`**:
   duplicates are per-LXC design (C §4.8). The registry discipline (0.4/2.2)
   is for tap host services only.
7. **Requiring dockur passes above the caps** instead of waivers: 1.6 makes
   the trade-off explicit and expiring; forcing oversized apps through a
   1 GB guest produces vacuous/flaky greens, not proof.
8. **`brew audit --new --online` on every modified formula** (online checks
   are flaky and test-bot itself skips them >5 formulae) and
   **suppression-marker-based Sonar fixes** (already banned by the
   staged-diff guard; keep it that way).
9. **A local duplication/Sonar detector built speculatively** (2.6 gate):
   the 4-rule pattern approximation plus CI promotion (0.2) covers the
   verified churn classes; duplication tooling needs a proven local signal
   first.

## 10. Decisions needed from the user

1. **D1 — macOS runner budget.** Accept `macos-26`-only as the required macOS
   tier (matches tap-new template), or fund Intel + older-macOS + Linux-arm64
   breadth (2.3)? *Recommendation: accept macos-26-only for Phase 1; revisit
   with bottle-failure data.*
2. **D2 — lab hosts.** Is there a healthy self-hosted PVE/Incus host available
   for a 2.1 pilot (`proxmox-test`/`incus-test` labels), and is fork-engine
   compatibility with upstream's URL-rewrite harness worth a spike? If no
   host: approve Tier-1 dockur (1.6) as the ceiling and park 2.1.
   *Recommendation: park 2.1 until a host is confirmed healthy.*
3. **D3 — npm strategy.** Standard = `--maxsockets 1`-class serialisation +
   bounded fetch-retries + lockfile-keyed CI cache (0.5+1.5, pilot first),
   or go straight to vendored offline builds (2.4) for npm formulae?
   *Recommendation: pilot-first (1.5) with attempt-count metrics.*
4. **D4 — waiver expiry.** Expiry length for the e2e waiver registry (1.6) —
   90 d vs 180 d — who owns renewals, and do we grandfather the 63 prose
   waivers with a single migration expiry? *Recommendation: 180 d initial
   migration, 90 d renewals, contracts test fails on expiry.*
5. **D5 — publish dry-run fidelity.** Approve the shadow publish job (1.1)
   with dummy credentials and push disabled (kept honest via a shared
   composite action), accepting the dual-maintenance risk — or accept a
   local-only dry-run script (cheaper, but cannot observe Landlock denials)?
   *Recommendation: CI shadow job; local script as author aid only.*
6. **D6 — port reservation enforcement (2.2).** Warn-only union check first,
   or blocking from day one? Blocking will red ~50 in-flight branches that
   collide. *Recommendation: warn-only for one merge cycle, then block.*
7. **D7 — tap-syntax scope.** `--only-tap-syntax` includes `brew typecheck`
   for official/typed taps only (B §1.4); do we opt into typed-tap
   annotations, or take readall/style/audit only? *Recommendation: readall/
   style/audit now; typecheck only if we decide to become a typed tap.*
8. **D8 — post-publish verification priority.** Bottles-fetch (1.3) +
   attestation (2.5): schedule in Phase 1, or defer until publish-shape
   testing (1.1) lands? *Recommendation: bottles-fetch in Phase 1 (cheap,
   closes the "uploaded but unfetchable" hole); attestation in Phase 2.*

## Appendix — evidence index

**ProxmoxVE (this repo, audited at `27fccdaf9`):** `.github/workflows/heretek-pr-checks.yml`,
`heretek-script-test.yml` (static gates `:49-109`, dockur `:111-234`, caps
choice `:165-173`), `heretek-frontend.yml`, `heretek-upstream-sync.yml`,
`heretek-upstream-workflows.yml`, `main-health.yml`; `tests/heretek/test_contracts.py`
(allowlists `:83-440`, `_assert_exact` `:598-606`), `_updater_harness.py`
(778 lines, 2/188 adoption), `test_shiftleft_guards.py`, `test_tap_pkg.py`;
`lefthook.yml`, `lefthook-local.yml:27-47`; `heretek/scripts/check_embedded_shell.sh`,
`check_sonar_patterns.sh` (+426-entry `.allowlist`);
`heretek/tests/e2e/run-ct-test.sh:87-89,117-120`, `bootstrap-dockur-pve.sh`;
63 prose "E2E waiver" notes in `frontend/public/json/*.json`.

**homebrew-tap (audited at `b7629c4` via `git show origin/main:<path>`):**
`.github/workflows/build-hosted.yml`, `build-standalone.yml` (validate
`:66-118`, publish `:120-465`), `publish.yml`, `publish-bottles.yml`,
`lint-and-test.yml`, `auto-publish.yml`, `autobump.yml`;
`.github/actions/brew-bottle-build/action.yml:129-273`;
`.github/scripts/validate_bottle.py:149-180`;
`scripts/test_local_tap.sh`, `scripts/classify_changed_formulae.py:82-119`,
`scripts/pin_sync.py`, `scripts/port_registry.json`, `scripts/update_formulae.py`;
`pkg/build-standalone.sh` (dry-run kink `:139-142`, patchelf `:757-854`),
`pkg/validate-standalone.py:374-596`; `tests/test_repo_consistency.py:64-83`,
`tests/test_standalone_pkg.py`; `Formula/fider.rb:48` (sole `--maxsockets 1`),
`Formula/photoview.rb:64` (sole `npm_config_cache`).

**Upstream (read at HEAD 2026-12-15/16):** `community-scripts/ProxmoxVE`
(`pr-script-test.yml` stub, `check-script-repo-url.yml`,
`pr-test-command.yml`); `community-scripts/ci` (`pr-script-test.yml` —
matrix `:317-378`, budgets `:431-458`; `scripts/pve-run-script.sh` —
`BUILD_TIMEOUT=90m` L37, update test L793-890; `scripts/pve-run-vm.sh`);
`community-scripts/core` (`shellcheck.yml` two-stage,
`verify-split-files.yml`); Homebrew/brew `Library/Homebrew/test_bot/*`
(`test_runner.rb`, `formulae.rb`, `formulae_dependents.rb`,
`tap_syntax.rb`, `packages_detect.rb`, `bottles_fetch.rb`, `setup.rb`),
`linkage_checker.rb`, `formula_auditor.rb`, `dev-cmd/test-bot.rb`/`audit.rb`;
Homebrew/actions `setup-homebrew`/`pre-build`/`post-build`;
`Homebrew/homebrew-core/.github/workflows/tests.yml`;
`shivammathur/homebrew-php/.github/workflows/build.yml`;
`chenrui333/homebrew-tap/.github/workflows/tests.yml`; brew `tap-new`
workflow templates (`tap-new-tests.yml`, `tap-new-publish.yml`).

**Failure evidence (leg E):** tap commits `5ab2ce9` (Dasharr, run
`49695650278`), `20669b7` (Nutify patchelf, PR #210), `07c26c5`/`f9b65ed`/
`d35ef1a` (Landlock PRs #195/#203/#205); ProxmoxVE commits `618e5d054`
(PR #975), `1fe5bd6eb` (PR #982), `691574041` (PR #967 shift-left),
`869cb5c52` (dockur readiness probe); subject-grep counts on each `main`.
