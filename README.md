# Heretek-AI / ProxmoxVE

Heretek-maintained Proxmox VE helper scripts — apps and projects that upstream
[`community-scripts/ProxmoxVE`](https://github.com/community-scripts/ProxmoxVE)
opted not to take on, imported and built here with a preserved Heretek frontend.

- Frontend: <https://heretek-ai.github.io/ProxmoxVE/>
- Architecture and live verification notes: [`docs/NOTES.md`](docs/NOTES.md)
- Exact-SHA E2E dashboard: [`docs/STATUS.md`](docs/STATUS.md)

## Install an app

The new installer has a few apps so far. Each gets its own Debian 13 container. On your Proxmox host, as root:

```sh
curl -fsSL https://github.com/Heretek-AI/ProxmoxVE/archive/main.tar.gz | tar -xz && cd ProxmoxVE-main
python3 heretek.py list
python3 heretek.py install hickory-dns
```

Later, the same first line and then `python3 heretek.py update 100` updates the app in container 100. Your settings stay, and if the new version doesn't answer, the old one comes back with its data. Every app here is installed and updated on a real Proxmox VE before a change is merged, and again every week; one that needs a graphics card only has its download checked there.

[Every app and its state](docs/apps.csv) is in one table: what is ready, what waits, and what is left out and why. The full text of each request is in the [list of requests](docs/app-requests.md).

The older scripts in `ct/` still work as before, but are no longer worked on.

## Layout

| Path | Purpose |
| --- | --- |
| `heretek.py`, `apps/` | The new installer, and one short recipe for each app |
| `ct/`, `install/` | Single source of truth for every Heretek-maintained app (`ct/<slug>.sh`, `ct/headers/<slug>`, `install/<slug>-install.sh`, and registered support scripts) |
| `heretek/manifest.json` | Manifest (schema v3) of every `ct/*.sh`: `classification`, `scope`, `needs_detap`/`uses_homebrew_tap`, `status`, `lane`, `commit_sha`, `tested_at`, and `source_issue` (`UNTESTED` until an exact-SHA Proxmox `PASS`) |
| `frontend/` | Preserved Next.js static-export catalogue, pruned to the Heretek apps |
| `heretek/factory/` | Hatchet control plane, non-interactive E2E harness, shard workers, classifier, pre-gate, and tests |
| `heretek/dashboard/` | Matrix status renderer for `docs/STATUS.md` and `frontend/public/json/status.json` |
| `docs/` | `apps.csv` with the state of every app, ground-truth notes and the old scripts' last test results |

## Hatchet Factory Workflows

| Workflow | Purpose |
| --- | --- |
| `matrix_run` | Fan out exact-SHA Proxmox CT install/probe/update verification across `pve-test-fast` and `pve-test-slow` shards |
| `detap_rebuild` | Remove `homebrew-tap` dependencies from `needs_detap` apps via `factory-agent`, pre-gate, and exact-SHA Proxmox verification |
| `agent_fix` | Evidence-gated AI repair for failing (`FAIL_*`) `heretek-exclusive` apps |
| `build_from_issue` | Scaffold, pre-gate, and E2E-verify new apps requested from mirrored `upstream-rejected` / `upstream-unanswered` issues |
| `issue_intake_poll` | Scheduled intake polling that queues eligible mirrored issues into `build_from_issue` under open-PR and batch caps |

## Contributing rules

1. Edit Heretek-owned scripts directly in `ct/` and `install/`; keep `heretek/manifest.json` and the `frontend/public/json/<slug>.json` catalogue in sync.
2. Only Heretek-maintained apps belong here — do not import or mirror the broader upstream catalogue.
3. No app depends on [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap); every app installs from upstream releases, apt/pip/npm/cargo/go, or native Linux binaries inside the LXC. The legacy `heretek/lib/tap-pkg.func` helper and all `needs_detap` entries are removed (Phase 6 complete).
4. Run `python3 -m pytest heretek/factory/tests -v` and `cd frontend && bun run build` before opening a pull request.
