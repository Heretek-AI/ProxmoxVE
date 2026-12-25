# Heretek apps (overlay sources)

Canonical source copies for the Heretek-maintained apps kept in this repository.
Every file here is copied byte-for-byte into the matching `ct/` or `install/`
path and backed by an entry in `heretek/manifest.json`
(`heretek-override` or `heretek-exclusive`).

R1 recovery (2026-12-25): all 407 scripts that exist in `archive/legacy-v1`
but not in upstream `community-scripts/ProxmoxVE@98941eedd1b2df7574825d91a776dcb6191abb4c`
(with a matching installer) were restored here and into `ct/`/`install/`, for
408 factory-owned apps together with the pre-existing `airconnect` override.
The table below retains the original 13-app provenance; the full per-app
classification, `scope`, `needs_detap` and `status` (`UNTESTED` until an
exact-SHA Proxmox PASS) live in `heretek/manifest.json`. Counts and the one
orphan removed (`coolify`, no installer) are logged in `docs/NOTES.md`.

| App | Classification | Uses homebrew-tap | Source |
| --- | --- | --- | --- |
| `airconnect` | `heretek-override` | yes | legacy `0a1fe673` tap-based installer |
| `atuin` | `heretek-exclusive` | no | legacy `0a1fe673` |
| `chandra-ocr` | `heretek-exclusive` | yes | legacy `0a1fe673`, tap package + loopback viewer |
| `ferron` | `heretek-exclusive` | no | legacy `0a1fe673` |
| `gufo` | `heretek-exclusive` | yes | legacy `0a1fe673`, ROCm/Strix Halo tap-first installer |
| `hickory-dns` | `heretek-exclusive` | yes | legacy `0a1fe673`, pinned immutable `homebrew-tap` release `hickory-dns-0.26.4_1` |
| `kyojin` | `heretek-exclusive` | no | legacy `0a1fe673`, source-build AI installer |
| `libosmos` | `heretek-exclusive` | no | legacy `0a1fe673`, source-build AI installer (+ `libosmos-update.sh`) |
| `node64` | `heretek-exclusive` | no | legacy `0a1fe673` |
| `prometheus-pushgateway` | `heretek-exclusive` | no | legacy `0a1fe673` |
| `strix-inference` | `heretek-exclusive` | yes | legacy `0a1fe673`, tap packages `crucible` + `artlite` |
| `tinyproxy` | `heretek-exclusive` | no | legacy `0a1fe673` |
| `znc` | `heretek-exclusive` | no | legacy `0a1fe673` |

Support helper: `heretek/lib/tap-pkg.func` is fetched by the tap-dependent
installers from `main` at runtime and is kept outside `ct/` and `install/`.

Rules:

1. Edit the canonical file here first, then copy it byte-for-byte into `ct/` or
   `install/` and update `heretek/manifest.json` plus `frontend/public/json/` if
   metadata changes.
2. Do not import the broader `community-scripts/ProxmoxVE` catalogue into this
   repository; this tree is only for Heretek-maintained apps.
3. `pytest heretek/factory/tests/` enforces coverage, overlay byte-identity,
   tap flags, frontend catalogue consistency, and shell syntax.
