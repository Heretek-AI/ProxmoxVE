#!/usr/bin/env python3
"""Unit tests for heretek/scripts/check_tap_manifest.py (contract v1)."""

from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "heretek" / "scripts"))

import check_tap_manifest as ctm  # noqa: E402

GOOD_ENTRY = {
    "name": "mytool",
    "version": "1.2.3",
    "arch": "x86_64",
    "sha256": "a" * 64,
    "file": "mytool-1.2.3-x86_64.tar.zst",
}


def manifest(**overrides):
    data = {"schema": 1, "packages": [dict(GOOD_ENTRY)]}
    data.update(overrides)
    return data


class ValidateManifestTests(unittest.TestCase):
    def test_valid_manifest(self):
        self.assertEqual(ctm.validate_manifest(manifest()), [])

    def test_multiple_concrete_versions_accepted_for_latest_resolution(self):
        older = dict(GOOD_ENTRY, version="1.2.3", file="mytool-1.2.3-x86_64.tar.zst")
        newer = dict(
            GOOD_ENTRY, version="1.2.4_1", file="mytool-1.2.4_1-x86_64.tar.zst"
        )
        self.assertEqual(ctm.validate_manifest(manifest(packages=[older, newer])), [])

    def test_artifacts_alias_accepted(self):
        data = {"schema": 1, "artifacts": [dict(GOOD_ENTRY)]}
        self.assertEqual(ctm.validate_manifest(data), [])

    def test_bad_schema(self):
        errors = ctm.validate_manifest(manifest(schema=2))
        self.assertTrue(any("schema" in e for e in errors))

    def test_missing_schema(self):
        data = manifest()
        del data["schema"]
        errors = ctm.validate_manifest(data)
        self.assertTrue(any("schema" in e for e in errors))

    def test_empty_packages_rejected(self):
        errors = ctm.validate_manifest({"schema": 1, "packages": []})
        self.assertTrue(any("non-empty" in e for e in errors))

    def test_root_must_be_object(self):
        self.assertTrue(ctm.validate_manifest([1, 2, 3]))

    def test_bad_sha256(self):
        entry = dict(GOOD_ENTRY, sha256="XYZ")
        errors = ctm.validate_manifest(manifest(packages=[entry]))
        self.assertTrue(any("sha256" in e for e in errors))

    def test_uppercase_sha256_rejected(self):
        entry = dict(GOOD_ENTRY, sha256="A" * 64)
        errors = ctm.validate_manifest(manifest(packages=[entry]))
        self.assertTrue(any("sha256" in e for e in errors))

    def test_wrong_filename(self):
        entry = dict(GOOD_ENTRY, file="evil.tar.zst")
        errors = ctm.validate_manifest(manifest(packages=[entry]))
        self.assertTrue(any("file must be" in e for e in errors))

    def test_traversal_name_rejected(self):
        entry = dict(GOOD_ENTRY, name="../evil")
        errors = ctm.validate_manifest(manifest(packages=[entry]))
        self.assertTrue(any("invalid name" in e for e in errors))

    def test_latest_version_rejected(self):
        entry = dict(GOOD_ENTRY, version="latest",
                     file="mytool-latest-x86_64.tar.zst")
        errors = ctm.validate_manifest(manifest(packages=[entry]))
        self.assertTrue(any("invalid version" in e for e in errors))

    def test_duplicates_warn_by_default_error_strict(self):
        data = manifest(packages=[dict(GOOD_ENTRY), dict(GOOD_ENTRY)])
        lax = ctm.validate_manifest(data)
        strict = ctm.validate_manifest(data, strict_duplicates=True)
        self.assertTrue(any(e.startswith("duplicate: ") for e in lax))
        self.assertTrue(any("duplicate" in e and not e.startswith("duplicate: ")
                            for e in strict))

    def test_non_object_entry(self):
        errors = ctm.validate_manifest(manifest(packages=["nope"]))
        self.assertTrue(any("must be an object" in e for e in errors))


class MainPathGuardTests(unittest.TestCase):
    def test_manifest_outside_cwd_refused(self):
        # A manifest path that escapes the working directory must be
        # refused with exit 2 before any read (path-traversal guard).
        with contextlib.redirect_stderr(io.StringIO()):
            rc = ctm.main(["../outside.json"])
        self.assertEqual(rc, 2)

    def test_manifest_inside_cwd_accepted(self):
        with tempfile.TemporaryDirectory(dir=".") as tmp:
            target = Path(tmp) / "manifest.json"
            target.write_text(json.dumps(manifest()), encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()):
                rc = ctm.main([str(target)])
        self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
