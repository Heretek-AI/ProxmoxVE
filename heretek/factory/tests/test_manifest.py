"""Contract tests for the Heretek-maintained app manifest (schema v3).

This repository hosts apps/projects that are maintained by Heretek-AI rather
than the upstream community catalogue (``community-scripts/ProxmoxVE``).
``ct/<slug>.sh`` and ``install/<slug>-install.sh`` are the single source of
truth (``heretek/overlays/`` is retired).  Every app must be registered in
``heretek/manifest.json`` (schema v3) and represented in the preserved frontend
JSON catalogue.  Scripts are guilty until proven passing: ``status`` starts
``UNTESTED`` and may only become ``PASS`` after an exact-SHA Proxmox run.
"""

from __future__ import annotations

import csv
import json
import re
import tomllib
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
MANIFEST_PATH = REPO_ROOT / "heretek" / "manifest.json"
CT_DIR = REPO_ROOT / "ct"
INSTALL_DIR = REPO_ROOT / "install"
FRONTEND_JSON = REPO_ROOT / "frontend" / "public" / "json"
HARNESS_DIR = REPO_ROOT / "heretek" / "factory" / "harness"
if str(HARNESS_DIR) not in sys.path:
    sys.path.insert(0, str(HARNESS_DIR))

import classify_failure  # noqa: E402

# Phase 6: all tap-dependent apps are detapped and
# heretek/lib/tap-pkg.func is removed.
ALLOW_DETAP_APPS: bool = False

CLASSIFICATIONS = {"heretek-override", "heretek-exclusive"}
SCOPES = {"heretek-exclusive", "upstream-ignored"}
ALLOWED_STATUSES = {"UNTESTED", "PASS", "FAIL_DETAP", *classify_failure.CATEGORIES}
NON_APP_JSON = {"metadata.json", "github-versions.json", "versions.json", "status.json", "version.json"}

# Tap reference detection: homebrew-tap / brew / linuxbrew / heretek-tap /
# standalone fetches from Heretek-AI/homebrew-tap, plus the tap helper entry
# points (tap_pkg_* / tap-pkg.func) which only exist to consume the tap.
TAP_REFERENCE_RE = re.compile(
    r"homebrew-tap|linuxbrew|heretek-tap|\bbrew\s|Heretek-AI/homebrew-tap|tap_pkg_|tap-pkg\.func",
    re.IGNORECASE,
)


@pytest.fixture(scope="module")
def manifest() -> dict:
    return json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))


@pytest.fixture(scope="module")
def apps(manifest: dict) -> dict:
    return manifest["apps"]


def test_overlays_retired(manifest: dict, apps: dict) -> None:
    assert not (REPO_ROOT / "heretek" / "overlays").exists()
    assert "overlay_support_files" not in manifest
    for slug, entry in apps.items():
        assert "overlay" not in entry, slug


def test_manifest_header_and_scope_values(manifest: dict, apps: dict) -> None:
    assert manifest["schema_version"] == 3
    assert manifest["scope_values"] == ["heretek-exclusive", "upstream-ignored"]
    assert manifest["classification_values"] == ["heretek-override", "heretek-exclusive"]
    assert re.fullmatch(r"[0-9a-f]{40}", manifest["upstream_ref"])
    assert len(apps) > 0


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
        assert entry["status"] in ALLOWED_STATUSES, slug
        if entry["needs_detap"]:
            # A tap-dependent script can never be PASS while it still needs
            # detapping; it flips only together with needs_detap -> false.
            assert entry["status"] != "PASS", slug
        assert entry["kind"] == "app", slug
        assert entry["ct_script"] == f"ct/{slug}.sh", slug
        assert (REPO_ROOT / entry["ct_script"]).is_file(), slug
        assert entry["install_script"] == f"install/{slug}-install.sh", slug
        assert (REPO_ROOT / entry["install_script"]).is_file(), slug
        assert entry["frontend_json"] == f"frontend/public/json/{slug}.json", slug
        assert (REPO_ROOT / entry["frontend_json"]).is_file(), slug
        assert entry.get("lane") in {None, "fast", "slow"}, slug
        commit_sha = entry.get("commit_sha")
        if commit_sha is not None:
            assert re.fullmatch(r"[0-9a-f]{40}", commit_sha), slug
        source_issue = entry.get("source_issue")
        assert source_issue is None or (
            isinstance(source_issue, int) and not isinstance(source_issue, bool) and source_issue > 0
        ), slug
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


def test_needs_detap_flag_matches_sources(apps: dict) -> None:
    for slug, entry in apps.items():
        text = (REPO_ROOT / entry["ct_script"]).read_text(encoding="utf-8", errors="ignore")
        text += (REPO_ROOT / entry["install_script"]).read_text(encoding="utf-8", errors="ignore")
        for support in entry.get("support_files", []):
            if (REPO_ROOT / support).is_file():
                text += (REPO_ROOT / support).read_text(encoding="utf-8", errors="ignore")
        detected = bool(TAP_REFERENCE_RE.search(text))
        assert entry["needs_detap"] is detected, slug
        assert entry["uses_homebrew_tap"] is detected, slug
        if not ALLOW_DETAP_APPS:
            assert not entry["needs_detap"], slug

    if not ALLOW_DETAP_APPS:
        assert not (REPO_ROOT / "heretek" / "lib" / "tap-pkg.func").exists()


def test_new_apps_do_not_use_the_tap() -> None:
    for path in [REPO_ROOT / "heretek.py", *(REPO_ROOT / "apps").rglob("*")]:
        if path.is_file():
            assert not TAP_REFERENCE_RE.search(path.read_text(encoding="utf-8")), path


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


def test_ct_and_install_scripts_parse_with_bash() -> None:
    bash = shutil.which("bash")
    if bash is None:
        pytest.skip("bash unavailable")
    paths = sorted(CT_DIR.glob("*.sh")) + sorted(INSTALL_DIR.glob("*.sh"))
    assert paths
    for path in paths:
        result = subprocess.run(
            [bash, "-n", str(path)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        assert result.returncode == 0, f"bash -n failed for {path}: {result.stderr}"


def test_list_of_apps_is_right() -> None:
    with (REPO_ROOT / "docs" / "apps.csv").open(encoding="utf-8", newline="") as file:
        rows = list(csv.DictReader(file))
    assert {row["State"] for row in rows} <= {"Ready", "In progress", "Waiting", "Later", "To check", "Left out"}
    ready = {row["App"] for row in rows if row["State"] == "Ready"}
    recipes = (REPO_ROOT / "apps").glob("*/app.toml")
    assert ready == {tomllib.loads(path.read_text(encoding="utf-8"))["title"] for path in recipes}
    assert {slug for row in rows for slug in row["Old script"].split()} == {path.stem for path in CT_DIR.glob("*.sh")}
