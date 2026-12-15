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
