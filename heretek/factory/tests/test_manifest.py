"""Contract tests for the Heretek-maintained app manifest and overlay tree.

This repository hosts apps/projects that are maintained by Heretek-AI rather
than the upstream community catalogue (``community-scripts/ProxmoxVE``).
Recovery rule (R1): a Heretek-exclusive app is every ``ct/<app>.sh`` present
in ``archive/legacy-v1`` and absent from the pinned upstream ref, with a
matching installer.  Every app must be classified in
``heretek/manifest.json`` (schema v2: ``scope``, ``needs_detap``, ``status``),
matched by its installer, byte-identical to its source under
``heretek/overlays/``, and represented in the preserved frontend JSON
catalogue.  Scripts are guilty until proven passing: ``status`` starts
``UNTESTED`` and may only become ``PASS`` after an exact-SHA Proxmox run.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
MANIFEST_PATH = REPO_ROOT / "heretek" / "manifest.json"
CT_DIR = REPO_ROOT / "ct"
INSTALL_DIR = REPO_ROOT / "install"
OVERLAY_CT = REPO_ROOT / "heretek" / "overlays" / "ct"
OVERLAY_INSTALL = REPO_ROOT / "heretek" / "overlays" / "install"
FRONTEND_JSON = REPO_ROOT / "frontend" / "public" / "json"

CLASSIFICATIONS = {"heretek-override", "heretek-exclusive"}
SCOPES = {"heretek-exclusive", "upstream-ignored"}
ALLOWED_STATUSES = {"UNTESTED", "PASS", "FAIL_DETAP"}
# Exact R1 recovery: 408 only-legacy ct scripts minus 1 orphan (coolify, no
# installer) = 407 heretek-exclusive, plus the pre-existing airconnect
# heretek-override = 408 factory-owned apps.
EXPECTED_TOTAL = 408
EXPECTED_EXCLUSIVE = 407
EXPECTED_OVERRIDE = {"airconnect"}
ORPHAN_REMOVED = {"coolify"}
# Tap-dependent at R1 recovery, minus apps detapped+merged since (recomputed
# from sources below; kept exact so a silent tap reference
# appearing/disappearing fails review).  error-pages detapped in R4 pilot.
TAP_APPS = {
    "airconnect", "artlite", "bookshelf", "brave-sync-server", "chandra-ocr",
    "crawlab", "crucible", "distributed-llama", "docusaurus", "enshrouded",
    "ever-gauzy", "fider", "fog-project", "gerbera", "gufo",
    "hickory-dns", "icecast", "isc-kea-dhcp-stork", "keila", "lemmy",
    "lightrag", "mcaptcha", "memtly", "mythtv", "notifuse", "openclaw",
    "opsi", "overleaf", "owntone", "perplexica", "pgbackweb", "prefetcharr",
    "pydio-cells-home", "readur", "robosats", "rybbit", "saleor", "steve",
    "strix-inference", "supabase", "yac-reader",
}
NON_APP_JSON = {"metadata.json", "github-versions.json", "versions.json", "status.json", "version.json"}

# R1 needs_detap detection: homebrew-tap / brew / linuxbrew / heretek-tap /
# standalone fetches from Heretek-AI/homebrew-tap, plus the tap helper entry
# points (tap_pkg_* / tap-pkg.func) which only exist to consume the tap.
TAP_REFERENCE_RE = re.compile(
    r"homebrew-tap|linuxbrew|heretek-tap|\bbrew\s|Heretek-AI/homebrew-tap|tap_pkg_|tap-pkg\.func",
    re.IGNORECASE,
)


def _is_allowed_status(value: str) -> bool:
    return value in ALLOWED_STATUSES or value.startswith("FAIL_")


@pytest.fixture(scope="module")
def manifest() -> dict:
    return json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))


@pytest.fixture(scope="module")
def apps(manifest: dict) -> dict:
    return manifest["apps"]


def test_manifest_header_and_scope_values(manifest: dict, apps: dict) -> None:
    assert manifest["schema_version"] == 2
    assert manifest["scope_values"] == ["heretek-exclusive", "upstream-ignored"]
    assert manifest["classification_values"] == ["heretek-override", "heretek-exclusive"]
    assert re.fullmatch(r"[0-9a-f]{40}", manifest["upstream_ref"])
    assert len(apps) == EXPECTED_TOTAL
    exclusive = {s for s, e in apps.items() if e["classification"] == "heretek-exclusive"}
    override = {s for s, e in apps.items() if e["classification"] == "heretek-override"}
    assert len(exclusive) == EXPECTED_EXCLUSIVE
    assert override == EXPECTED_OVERRIDE
    assert ORPHAN_REMOVED.isdisjoint(apps)


def test_manifest_covers_100_percent_of_ct_scripts(apps: dict) -> None:
    ct_slugs = {path.stem for path in CT_DIR.glob("*.sh")}
    assert ct_slugs == set(apps), (
        f"unclassified={sorted(ct_slugs - set(apps))[:10]} "
        f"stale={sorted(set(apps) - ct_slugs)[:10]}"
    )


def test_manifest_entries_have_valid_shape(apps: dict) -> None:
    for slug, entry in apps.items():
        assert entry["classification"] in CLASSIFICATIONS, slug
        assert entry["scope"] == "heretek-exclusive", slug
        assert isinstance(entry["needs_detap"], bool), slug
        assert isinstance(entry["uses_homebrew_tap"], bool), slug
        assert entry["needs_detap"] is entry["uses_homebrew_tap"], slug
        assert _is_allowed_status(entry["status"]), slug
        if entry["needs_detap"]:
            # A tap-dependent script can never be PASS while it still needs
            # detapping; it flips only together with needs_detap -> false.
            assert entry["status"] in {"UNTESTED", "FAIL_DETAP"}, slug
        assert entry["kind"] == "app", slug
        assert entry["ct_script"] == f"ct/{slug}.sh", slug
        assert (REPO_ROOT / entry["ct_script"]).is_file(), slug
        assert entry["install_script"] == f"install/{slug}-install.sh", slug
        assert (REPO_ROOT / entry["install_script"]).is_file(), slug
        assert entry["overlay"] == {
            "ct": f"heretek/overlays/ct/{slug}.sh",
            "install": f"heretek/overlays/install/{slug}-install.sh",
        }, slug
        if "header" in entry:
            assert entry["header"] == f"ct/headers/{slug}", slug
            assert (REPO_ROOT / entry["header"]).is_file(), slug


def test_ct_scripts_have_matching_install_scripts(apps: dict) -> None:
    expected_installers = {f"{slug}-install.sh" for slug in apps}
    assert {p.name for p in INSTALL_DIR.glob("*-install.sh")} == expected_installers
    # Support scripts are exactly those registered in the manifest.
    extras = {p.name for p in INSTALL_DIR.glob("*.sh")} - expected_installers
    registered = {
        Path(s).name for entry in apps.values() for s in entry.get("support_files", [])
    }
    assert extras == registered
    assert (INSTALL_DIR / "libosmos-update.sh").is_file()
    assert apps["libosmos"].get("support_files") == ["install/libosmos-update.sh"]


def test_headers_registered(apps: dict) -> None:
    header_files = {
        p.name for p in (CT_DIR / "headers").glob("*")
        if p.is_file() and p.name != ".gitkeep"
    }
    registered = {
        Path(e["header"]).name for e in apps.values() if "header" in e
    }
    assert header_files == registered


def test_overlay_copies_match_overlay_sources(manifest: dict, apps: dict) -> None:
    listed_overlay_files: set[Path] = set()
    for slug, entry in apps.items():
        overlay = entry["overlay"]
        for key in ("ct", "install"):
            source = REPO_ROOT / overlay[key]
            dest = REPO_ROOT / (entry["ct_script"] if key == "ct" else entry["install_script"])
            assert source.is_file(), source
            assert dest.is_file(), dest
            assert source.read_bytes() == dest.read_bytes(), (
                f"overlay drift for {slug}: {source} != {dest}"
            )
            listed_overlay_files.add(source.relative_to(REPO_ROOT))
        for support in entry.get("support_files", []):
            source = OVERLAY_INSTALL / Path(support).name
            dest = REPO_ROOT / support
            assert source.is_file(), source
            assert dest.is_file(), dest
            assert source.read_bytes() == dest.read_bytes(), (
                f"overlay support drift: {source} != {dest}"
            )
            listed_overlay_files.add(source.relative_to(REPO_ROOT))

    for support in manifest.get("overlay_support_files", []):
        path = REPO_ROOT / support
        assert path.is_file(), support
        if path.is_relative_to(OVERLAY_INSTALL) or path.is_relative_to(OVERLAY_CT):
            listed_overlay_files.add(path.relative_to(REPO_ROOT))

    for root in (OVERLAY_CT, OVERLAY_INSTALL):
        for path in root.glob("*"):
            if path.is_file():
                rel = path.relative_to(REPO_ROOT)
                assert rel in listed_overlay_files, f"unregistered overlay file: {rel}"


def test_needs_detap_flag_matches_sources(apps: dict) -> None:
    detected_apps: set[str] = set()
    for slug, entry in apps.items():
        text = (REPO_ROOT / entry["ct_script"]).read_text(encoding="utf-8", errors="ignore")
        text += (REPO_ROOT / entry["install_script"]).read_text(encoding="utf-8", errors="ignore")
        for support in entry.get("support_files", []):
            if (REPO_ROOT / support).is_file():
                text += (REPO_ROOT / support).read_text(encoding="utf-8", errors="ignore")
        detected = bool(TAP_REFERENCE_RE.search(text))
        assert entry["needs_detap"] is detected, slug
        if detected:
            detected_apps.add(slug)
    assert detected_apps == TAP_APPS


def test_frontend_catalogue_matches_manifest(apps: dict) -> None:
    json_files = {p.name for p in FRONTEND_JSON.glob("*.json")}
    app_json = {name.removesuffix(".json") for name in json_files - NON_APP_JSON}
    assert app_json == set(apps)

    metadata = json.loads((FRONTEND_JSON / "metadata.json").read_text(encoding="utf-8"))
    category_ids = {int(c["id"]) for c in metadata["categories"]}
    used_categories: set[int] = set()
    for slug in apps:
        data = json.loads((FRONTEND_JSON / f"{slug}.json").read_text(encoding="utf-8"))
        assert data["slug"] == slug
        for category in data.get("categories", []):
            used_categories.add(int(category))
    assert used_categories <= category_ids

    versions = json.loads((FRONTEND_JSON / "github-versions.json").read_text(encoding="utf-8"))
    assert {v["slug"] for v in versions.get("versions", [])} <= set(apps)


def test_overlay_scripts_parse_with_bash(apps: dict) -> None:
    bash = shutil.which("bash")
    if bash is None:
        pytest.skip("bash unavailable")
    # Overlay sources are byte-identical to ct/ + install/ (asserted above),
    # so parsing the canonical copies covers every runnable script once.
    paths = sorted(OVERLAY_CT.glob("*.sh")) + sorted(OVERLAY_INSTALL.glob("*.sh"))
    for path in paths:
        result = subprocess.run(
            [bash, "-n", str(path)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        assert result.returncode == 0, f"bash -n failed for {path}: {result.stderr}"
