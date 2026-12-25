"""Contract tests for ``heretek/manifest.json`` and the Heretek overlay tree.

The manifest classifies every ``ct/*.sh`` script as one of:

* ``upstream-tracked``  - synced from community-scripts/ProxmoxVE
* ``heretek-override``  - upstream slug replaced by a local overlay
* ``heretek-exclusive`` - local-only Heretek app with no upstream counterpart

Each entry also records whether the app uses Heretek's homebrew-tap standalone
packages.  This test fails closed on unclassified scripts, missing installers,
stale manifest entries, or overlay copies that drift from their source.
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

UPSTREAM_REPOSITORY = "community-scripts/ProxmoxVE"
UPSTREAM_COMMIT = "98941eedd1b2df7574825d91a776dcb6191abb4c"

CLASSIFICATIONS = {"upstream-tracked", "heretek-override", "heretek-exclusive"}

OS_BASE_TEMPLATES = {
    "almalinux",
    "alpine",
    "amazonlinux",
    "archlinux",
    "centos",
    "debian",
    "devuan",
    "dietpi",
    "fedora",
    "gentoo",
    "kalilinux",
    "linuxmint",
    "openeuler",
    "opensuse",
    "oraclelinux",
    "rockylinux",
    "ubuntu",
}

UPSTREAM_TOMBSTONES = {"booklore", "hister", "litellm", "minio", "musicseerr"}
UPSTREAM_ADDON_WRAPPERS = {"alpine-komodo", "dockge", "dokploy", "komodo", "runtipi"}
UPSTREAM_MIGRATION_STUBS = {
    "jellyseerr": "seerr",
    "overseerr": "seerr",
    "rwmarkable": "jotty",
}
UPSTREAM_ALIASES = {"netvisor": "install/scanopy-install.sh"}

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
    assert manifest["upstream"] == {
        "repository": UPSTREAM_REPOSITORY,
        "commit": UPSTREAM_COMMIT,
    }
    assert set(manifest["classification_values"]) == CLASSIFICATIONS


def test_manifest_covers_100_percent_of_ct_scripts(apps: dict) -> None:
    ct_slugs = {path.stem for path in CT_DIR.glob("*.sh")}
    manifest_slugs = set(apps)

    assert ct_slugs - manifest_slugs == set(), "unclassified ct/*.sh scripts"
    assert manifest_slugs - ct_slugs == set(), "stale manifest entries"
    assert len(apps) == len(ct_slugs)


def test_manifest_entries_have_valid_shape(apps: dict) -> None:
    for slug, entry in apps.items():
        assert entry["classification"] in CLASSIFICATIONS, slug
        assert isinstance(entry["uses_homebrew_tap"], bool), slug
        assert entry["ct_script"] == f"ct/{slug}.sh", slug
        assert (REPO_ROOT / entry["ct_script"]).is_file(), slug
        install_script = entry["install_script"]
        assert install_script is None or (
            install_script.startswith("install/") and install_script.endswith(".sh")
        ), slug
        if entry["classification"] == "upstream-tracked":
            assert entry.get("overlay") is None, slug
        else:
            overlay = entry.get("overlay")
            assert overlay is not None, slug
            assert overlay["ct"] == f"heretek/overlays/ct/{slug}.sh"
            assert overlay["install"] == f"heretek/overlays/install/{slug}-install.sh"


def test_ct_scripts_have_matching_install_scripts(apps: dict) -> None:
    """Every non-OS-base app has an installer, except documented upstream specials.

    Upstream intentionally ships 14 ct scripts without a same-named installer:
    one APP-normalization alias (netvisor -> scanopy), five removal tombstones,
    five addon migration wrappers, and three rename migration stubs.  Each is
    checked explicitly below so a new unexplained gap fails this test.
    """

    missing_exact: set[str] = set()
    for slug, entry in apps.items():
        if slug in OS_BASE_TEMPLATES:
            assert entry["kind"] == "os-base", slug
            continue
        exact = INSTALL_DIR / f"{slug}-install.sh"
        if exact.is_file():
            assert entry["install_script"] == f"install/{slug}-install.sh", slug
        else:
            missing_exact.add(slug)

    documented_specials = (
        set(UPSTREAM_ALIASES)
        | UPSTREAM_TOMBSTONES
        | UPSTREAM_ADDON_WRAPPERS
        | set(UPSTREAM_MIGRATION_STUBS)
    )
    assert missing_exact == documented_specials

    for slug, target in UPSTREAM_ALIASES.items():
        assert apps[slug]["kind"] == "resolved-upstream-alias"
        assert apps[slug]["install_script"] == target
        assert (REPO_ROOT / target).is_file()
        assert f'APP="{target.removeprefix("install/").removesuffix("-install.sh").capitalize()}"' in (
            CT_DIR / f"{slug}.sh"
        ).read_text(encoding="utf-8") or 'APP="Scanopy"' in (
            CT_DIR / f"{slug}.sh"
        ).read_text(encoding="utf-8")

    for slug in UPSTREAM_TOMBSTONES:
        entry = apps[slug]
        assert entry["kind"] == "upstream-tombstone"
        assert entry["install_script"] is None
        text = (CT_DIR / f"{slug}.sh").read_text(encoding="utf-8")
        assert re.search(r"(?m)^\s*exit 1\s*$", text), slug

    for slug in UPSTREAM_ADDON_WRAPPERS:
        entry = apps[slug]
        assert entry["kind"] == "addon-wrapper"
        assert entry["install_script"] is None
        text = (CT_DIR / f"{slug}.sh").read_text(encoding="utf-8")
        assert "ADDON_SCRIPT=" in text, slug
        assert "/tools/addon/" in text, slug

    for slug, target in UPSTREAM_MIGRATION_STUBS.items():
        entry = apps[slug]
        assert entry["kind"] == "migration-stub"
        assert entry["install_script"] is None
        assert entry["migration_target"] == target
        assert (CT_DIR / f"{target}.sh").is_file(), (slug, target)
        assert (INSTALL_DIR / f"{target}-install.sh").is_file(), (slug, target)
        text = (CT_DIR / f"{slug}.sh").read_text(encoding="utf-8")
        assert target in text, slug


def test_no_orphan_install_scripts(apps: dict) -> None:
    referenced = {
        Path(entry["install_script"]).name
        for entry in apps.values()
        if entry["install_script"] is not None
    }
    on_disk = {path.name for path in INSTALL_DIR.glob("*-install.sh")}
    assert on_disk - referenced == set(), "install scripts with no ct app"


def test_overlay_copies_match_overlay_sources(apps: dict) -> None:
    listed_overlay_files: set[Path] = set()
    for slug, entry in apps.items():
        overlay = entry.get("overlay")
        if overlay is None:
            continue
        for key in ("ct", "install"):
            source = REPO_ROOT / overlay[key]
            if key == "install":
                dest = REPO_ROOT / entry["install_script"]
            else:
                dest = REPO_ROOT / entry["ct_script"]
            assert source.is_file(), source
            assert dest.is_file(), dest
            assert source.read_bytes() == dest.read_bytes(), (
                f"overlay drift for {slug}: {source} != {dest}"
            )
            listed_overlay_files.add(source.relative_to(REPO_ROOT))

    for support in apps.get("libosmos", {}).get("support_files", []):
        source = OVERLAY_INSTALL / Path(support).name
        dest = REPO_ROOT / support
        assert source.is_file(), source
        assert dest.is_file(), dest
        assert source.read_bytes() == dest.read_bytes(), (
            f"overlay support drift: {source} != {dest}"
        )
        listed_overlay_files.add(source.relative_to(REPO_ROOT))

    for root in (OVERLAY_CT, OVERLAY_INSTALL):
        for path in root.glob("*"):
            if path.is_file():
                rel = path.relative_to(REPO_ROOT)
                assert rel in listed_overlay_files, f"unregistered overlay file: {rel}"


def test_overlay_classifications_are_consistent(apps: dict) -> None:
    classified_overlays = {
        slug: entry["classification"]
        for slug, entry in apps.items()
        if entry["classification"] != "upstream-tracked"
    }
    assert classified_overlays == {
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
    # An override must have existed upstream; exclusives must not have.
    for slug, classification in classified_overlays.items():
        if classification == "heretek-override":
            assert slug == "airconnect"
        else:
            assert slug != "airconnect"


def test_uses_homebrew_tap_flag_matches_sources(apps: dict) -> None:
    for slug, entry in apps.items():
        text = (REPO_ROOT / entry["ct_script"]).read_text(encoding="utf-8", errors="ignore")
        install_script = entry["install_script"]
        if install_script is not None and (REPO_ROOT / install_script).is_file():
            text += (REPO_ROOT / install_script).read_text(encoding="utf-8", errors="ignore")
        detected = bool(TAP_REFERENCE_RE.search(text))
        assert entry["uses_homebrew_tap"] is detected, slug


def test_upstream_tracked_apps_do_not_depend_on_homebrew_tap(apps: dict) -> None:
    upstream = {
        slug: entry
        for slug, entry in apps.items()
        if entry["classification"] == "upstream-tracked"
    }
    assert len(upstream) == 750

    offenders = []
    for slug, entry in upstream.items():
        assert entry["uses_homebrew_tap"] is False, slug
        paths = [REPO_ROOT / entry["ct_script"]]
        if entry["install_script"] is not None:
            paths.append(REPO_ROOT / entry["install_script"])
        for path in paths:
            text = path.read_text(encoding="utf-8", errors="ignore")
            if TAP_REFERENCE_RE.search(text):
                offenders.append(f"{slug}:{path.relative_to(REPO_ROOT)}")
    assert offenders == []


def test_overlay_scripts_parse_with_bash() -> None:
    bash = shutil.which("bash")
    if bash is None:
        pytest.skip("bash unavailable")
    for path in sorted(OVERLAY_CT.glob("*.sh")) + sorted(OVERLAY_INSTALL.glob("*.sh")):
        result = subprocess.run(
            [bash, "-n", str(path)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        assert result.returncode == 0, f"bash -n failed for {path}: {result.stderr}"
