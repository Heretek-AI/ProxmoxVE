"""Contract tests for the Heretek-maintained app manifest and overlay tree.

This repository hosts apps/projects that are maintained by Heretek-AI rather
than the upstream community catalogue.  Every ``ct/*.sh`` must be classified as
either ``heretek-exclusive`` or ``heretek-override`` in ``heretek/manifest.json``,
matched by its installer, byte-identical to its source under
``heretek/overlays/``, and represented in the preserved frontend JSON catalogue.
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
EXPECTED_APPS = {
    "airconnect",
    "atuin",
    "chandra-ocr",
    "ferron",
    "gufo",
    "hickory-dns",
    "kyojin",
    "libosmos",
    "node64",
    "prometheus-pushgateway",
    "strix-inference",
    "tinyproxy",
    "znc",
}
EXPECTED_CLASSIFICATIONS = {
    "airconnect": "heretek-override",
    "atuin": "heretek-exclusive",
    "chandra-ocr": "heretek-exclusive",
    "ferron": "heretek-exclusive",
    "gufo": "heretek-exclusive",
    "hickory-dns": "heretek-exclusive",
    "kyojin": "heretek-exclusive",
    "libosmos": "heretek-exclusive",
    "node64": "heretek-exclusive",
    "prometheus-pushgateway": "heretek-exclusive",
    "strix-inference": "heretek-exclusive",
    "tinyproxy": "heretek-exclusive",
    "znc": "heretek-exclusive",
}
TAP_APPS = {"airconnect", "chandra-ocr", "gufo", "hickory-dns", "strix-inference"}
NON_APP_JSON = {"metadata.json", "github-versions.json", "versions.json", "status.json", "version.json"}

TAP_REFERENCE_RE = re.compile(
    r"tap_pkg_|tap-pkg\.func|Heretek-AI/homebrew-tap|homebrew-tap|brew "
)


@pytest.fixture(scope="module")
def manifest() -> dict:
    return json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))


@pytest.fixture(scope="module")
def apps(manifest: dict) -> dict:
    return manifest["apps"]


def test_manifest_header_and_classification_values(manifest: dict) -> None:
    assert manifest["schema_version"] == 1
    assert manifest["classification_values"] == ["heretek-override", "heretek-exclusive"]
    assert "upstream" not in manifest
    assert set(manifest["apps"]) == EXPECTED_APPS


def test_manifest_covers_100_percent_of_ct_scripts(apps: dict) -> None:
    ct_slugs = {path.stem for path in CT_DIR.glob("*.sh")}
    manifest_slugs = set(apps)

    assert ct_slugs - manifest_slugs == set(), "unclassified ct/*.sh scripts"
    assert manifest_slugs - ct_slugs == set(), "stale manifest entries"
    assert len(apps) == len(ct_slugs) == len(EXPECTED_APPS)


def test_manifest_entries_have_valid_shape(apps: dict) -> None:
    for slug, entry in apps.items():
        assert entry["classification"] in CLASSIFICATIONS, slug
        assert isinstance(entry["uses_homebrew_tap"], bool), slug
        assert entry["kind"] == "app", slug
        assert entry["ct_script"] == f"ct/{slug}.sh", slug
        assert (REPO_ROOT / entry["ct_script"]).is_file(), slug
        assert entry["install_script"] == f"install/{slug}-install.sh", slug
        assert (REPO_ROOT / entry["install_script"]).is_file(), slug
        overlay = entry.get("overlay")
        assert overlay == {
            "ct": f"heretek/overlays/ct/{slug}.sh",
            "install": f"heretek/overlays/install/{slug}-install.sh",
        }, slug
        assert "heretek-overlay" not in entry, slug


def test_ct_scripts_have_matching_install_scripts(apps: dict) -> None:
    expected_installers = {f"{slug}-install.sh" for slug in apps}
    assert {p.name for p in INSTALL_DIR.glob("*-install.sh")} == expected_installers
    support = INSTALL_DIR / "libosmos-update.sh"
    assert support.is_file()
    assert apps["libosmos"].get("support_files") == ["install/libosmos-update.sh"]
    assert (OVERLAY_INSTALL / "libosmos-update.sh").is_file()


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

    # Header-declared support files outside the overlay dirs must exist and,
    # when they mirror an overlay file, match byte-for-byte.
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


def test_overlay_classifications_are_consistent(apps: dict) -> None:
    classified = {slug: entry["classification"] for slug, entry in apps.items()}
    assert classified == EXPECTED_CLASSIFICATIONS
    assert all(value != "upstream-tracked" for value in classified.values())


def test_uses_homebrew_tap_flag_matches_sources(apps: dict) -> None:
    detected_apps: set[str] = set()
    for slug, entry in apps.items():
        text = (REPO_ROOT / entry["ct_script"]).read_text(encoding="utf-8", errors="ignore")
        text += (REPO_ROOT / entry["install_script"]).read_text(encoding="utf-8", errors="ignore")
        for support in entry.get("support_files", []):
            if (REPO_ROOT / support).is_file():
                text += (REPO_ROOT / support).read_text(encoding="utf-8", errors="ignore")
        detected = bool(TAP_REFERENCE_RE.search(text))
        assert entry["uses_homebrew_tap"] is detected, slug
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
    assert category_ids == used_categories

    versions = json.loads((FRONTEND_JSON / "github-versions.json").read_text(encoding="utf-8"))
    assert {v["slug"] for v in versions.get("versions", [])} <= set(apps)


def test_overlay_scripts_parse_with_bash(apps: dict) -> None:
    bash = shutil.which("bash")
    if bash is None:
        pytest.skip("bash unavailable")
    paths = sorted(OVERLAY_CT.glob("*.sh")) + sorted(OVERLAY_INSTALL.glob("*.sh"))
    paths += sorted(CT_DIR.glob("*.sh")) + sorted(INSTALL_DIR.glob("*.sh"))
    for path in paths:
        result = subprocess.run(
            [bash, "-n", str(path)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        assert result.returncode == 0, f"bash -n failed for {path}: {result.stderr}"
