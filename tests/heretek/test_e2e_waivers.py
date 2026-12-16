#!/usr/bin/env python3
"""E2E waiver registry contract (proposal 1.6/D4).

The 63 catalog "E2E waiver" prose notes in frontend/public/json/*.json
were read by no code. They are migrated to tests/heretek/e2e_waivers.json,
the machine-readable source of truth. This suite asserts:

* registry schema: every entry carries app/script/type/reason_class/
  reason/waiver_note/owner/expires_at/ref/catalog_note, with sane types;
* coverage: every waived script is present, and every catalog note that
  says "E2E waiver" has a registry entry (and vice versa) — prose and
  registry must agree, so a new prose waiver without a registry entry
  (or a registry entry whose note was deleted) fails here;
* script existence: each entry's script path exists in the tree;
* expiry: an entry whose expires_at is in the past fails (D4 180-day
  expiry). The expiry predicate is proven with a synthetic expired
  entry, so the check cannot silently rot.

Stdlib only, like the rest of tests/heretek.
"""

from __future__ import annotations

import copy
import json
import unittest
from datetime import date, datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
REGISTRY = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"
JSON_DIR = REPO_ROOT / "frontend" / "public" / "json"

REQUIRED_FIELDS = {
    "app",
    "script",
    "type",
    "reason_class",
    "reason",
    "waiver_note",
    "owner",
    "expires_at",
    "ref",
    "catalog_note",
}
ALLOWED_TYPES = {"ct", "vm"}
ALLOWED_REASON_CLASSES = {
    "caps",
    "docker-nesting",
    "vm",
    "offline",
    "interactive-install",
    "no-probe",
    "other",
}


def parse_expiry(value: str) -> date:
    """Parse an ISO date (YYYY-MM-DD) expiry; raise ValueError otherwise."""
    return datetime.strptime(value, "%Y-%m-%d").date()


def expired_entries(waivers: list[dict], today: date) -> list[dict]:
    """Entries whose expires_at is strictly before today."""
    return [w for w in waivers if parse_expiry(w["expires_at"]) < today]


def load_registry() -> dict:
    return json.loads(REGISTRY.read_text(encoding="utf-8"))


def catalog_waiver_notes() -> dict[str, str]:
    """slug -> waiver note text from every catalog JSON claiming a waiver."""
    out: dict[str, str] = {}
    for path in sorted(JSON_DIR.glob("*.json")):
        try:
            doc = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        if not isinstance(doc, dict):
            continue
        notes = doc.get("notes") or []
        if not isinstance(notes, list):
            continue
        for note in notes:
            if isinstance(note, dict) and "E2E waiver" in (note.get("text") or ""):
                out[path.stem] = note["text"]
    return out


class TestE2EWaiverRegistry(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.registry = load_registry()
        cls.waivers = cls.registry["waivers"]

    def test_registry_top_level_shape(self):
        self.assertEqual(self.registry["schema_version"], 1)
        policy = self.registry["policy"]
        self.assertEqual(policy["expiry_days"], 180)
        self.assertTrue(policy["grandfathered"])
        self.assertEqual(policy["source_of_truth"], "tests/heretek/e2e_waivers.json")

    def test_every_entry_has_required_fields(self):
        for w in self.waivers:
            with self.subTest(app=w.get("app")):
                self.assertTrue(
                    REQUIRED_FIELDS <= set(w),
                    f"missing fields: {REQUIRED_FIELDS - set(w)}",
                )
                self.assertIn(w["type"], ALLOWED_TYPES)
                self.assertIn(w["reason_class"], ALLOWED_REASON_CLASSES)
                for field in (
                    "app",
                    "script",
                    "reason",
                    "waiver_note",
                    "owner",
                    "ref",
                    "catalog_note",
                ):
                    self.assertIsInstance(w[field], str)
                    self.assertTrue(w[field].strip(), f"{field} must be non-empty")
                # expires_at must be a valid ISO date
                parse_expiry(w["expires_at"])

    def test_reasons_truncate_at_word_boundary(self):
        # A truncated reason must end at a whole word of the waiver note.
        # Cutting at a fixed character count can invent a non-word token
        # that the pinned typos gate flags.
        for w in self.waivers:
            with self.subTest(app=w.get("app")):
                reason = w["reason"]
                if not reason.endswith("..."):
                    continue
                core = reason[:-3]
                self.assertEqual(core, core.rstrip(), "trailing space before ellipsis")
                self.assertTrue(w["waiver_note"].startswith(core))
                if len(w["waiver_note"]) > len(core):
                    nxt = w["waiver_note"][len(core)]
                    self.assertTrue(
                        not nxt.isalnum() or not core[-1].isalnum(),
                        f"reason truncates mid-word: ...{core[-20:]}...",
                    )

    def test_no_duplicate_apps(self):
        apps = [w["app"] for w in self.waivers]
        self.assertEqual(len(apps), len(set(apps)), "duplicate waiver entries")

    def test_all_waived_scripts_present(self):
        for w in self.waivers:
            with self.subTest(app=w["app"]):
                self.assertTrue(
                    (REPO_ROOT / w["script"]).is_file(),
                    f"script missing: {w['script']}",
                )
                expected_json = f"frontend/public/json/{w['app']}.json"
                self.assertEqual(w["catalog_note"], expected_json)

    def test_registry_matches_catalog_waiver_notes(self):
        catalog = catalog_waiver_notes()
        registered = {w["app"]: w for w in self.waivers}
        # Prose without registry (the original 63-prose-no-code hole).
        missing = sorted(set(catalog) - set(registered))
        self.assertEqual(missing, [], "catalog waiver notes with no registry entry")
        # Registry without prose (stale entry).
        stale = sorted(set(registered) - set(catalog))
        self.assertEqual(stale, [], "registry entries with no catalog waiver note")
        # The migrated waiver text must be preserved verbatim.
        for slug, text in catalog.items():
            with self.subTest(app=slug):
                self.assertEqual(registered[slug]["waiver_note"], text)

    def test_no_expired_waivers(self):
        today = datetime.now(timezone.utc).date()
        bad = expired_entries(self.waivers, today)
        self.assertEqual(
            bad,
            [],
            f"{len(bad)} expired E2E waiver(s) (renew or remove): "
            + ", ".join(f"{w['app']} (expired {w['expires_at']})" for w in bad),
        )

    def test_expiry_logic_catches_synthetic_expired_entry(self):
        # Prove the predicate fails on an expired entry (regression guard:
        # if expired_entries ever stops flagging, this goes red).
        synthetic = copy.deepcopy(self.waivers)
        synthetic.append(
            {
                "app": "synthetic-expired",
                "script": "ct/synthetic-expired.sh",
                "type": "ct",
                "reason_class": "caps",
                "reason": "synthetic",
                "waiver_note": "E2E waiver: synthetic",
                "owner": "BillyOutlast",
                "expires_at": "2000-01-01",
                "ref": "test",
                "catalog_note": "frontend/public/json/synthetic-expired.json",
            }
        )
        caught = expired_entries(synthetic, date(2026, 12, 16))
        self.assertEqual([w["app"] for w in caught], ["synthetic-expired"])
        # And a far-future entry must not be flagged.
        future = copy.deepcopy(synthetic)
        future[-1]["expires_at"] = "2999-01-01"
        self.assertEqual(expired_entries(future, date(2026, 12, 16)), [])


if __name__ == "__main__":
    unittest.main()
