"""R5: frontend schema shape, script reference, defaults, and readiness honesty."""

from __future__ import annotations

from datetime import date
import json
from pathlib import Path
import re

from support import CATALOG_PATH, ContractCase, HOST_SCRIPT, INSTALL_SCRIPT, REPO_ROOT


class MetadataContractTests(ContractCase):
    def metadata(self) -> dict:
        self.assertTrue(
            CATALOG_PATH.is_file(), f"missing production integration: {CATALOG_PATH}"
        )
        return json.loads(CATALOG_PATH.read_text(encoding="utf-8"))

    def test_frontend_schema_required_types_and_reference(self):
        data = self.metadata()
        for key in (
            "name",
            "slug",
            "date_created",
            "type",
            "description",
            "config_path",
        ):
            self.assertIsInstance(data.get(key), str, key)
            self.assertTrue(data[key], key)
        self.assertRegex(data["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        date.fromisoformat(data["date_created"])
        self.assertEqual(data["slug"], "libosmos")
        self.assertEqual(data["type"], "ct")
        for key in ("updateable", "privileged"):
            self.assertIsInstance(data.get(key), bool, key)
        self.assertEqual(data["privileged"], False)
        self.assertEqual(data["interface_port"], 8091)
        self.assertEqual(data["config_path"], "/opt/libosmos/libosmos.env")
        self.assertEqual(data["categories"], [20])
        methods = data.get("install_methods")
        self.assertIsInstance(methods, list)
        self.assertGreaterEqual(len(methods), 1)
        method = methods[0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/libosmos.sh")
        self.assertIsInstance(method["resources"], dict)
        resources = method["resources"]
        for key in ("cpu", "ram", "hdd"):
            self.assertIsInstance(resources.get(key), int)
            self.assertGreater(resources[key], 0)
        self.assertEqual(resources["cpu"], 8)
        self.assertEqual(resources["ram"], 65536)
        self.assertEqual(resources["os"], "ubuntu")
        self.assertEqual(resources["version"], "24.04")
        self.assertEqual(
            data["default_credentials"], {"username": None, "password": None}
        )
        for key in ("documentation", "website", "logo"):
            value = data.get(key)
            if key == "logo" and value is None:
                continue
            self.assertIsInstance(value, str, key)
            self.assertTrue(value.startswith("https://"), key)
        for note in data.get("notes", []):
            self.assertIsInstance(note.get("text"), str)
            self.assertTrue(note["text"])
            self.assertIn(
                note.get("type"),
                {"info", "warning", "error", "success", "alert", "danger"},
            )
        self.assertTrue(
            HOST_SCRIPT.is_file(), "metadata references a missing ct/libosmos.sh"
        )

    def test_metadata_documents_hardware_storage_build_and_unauth_risks(self):
        data = self.metadata()
        text = (
            data["description"]
            + " "
            + " ".join(note["text"] for note in data.get("notes", []))
        ).lower()
        for fragment in (
            "gfx1151",
            "strix halo",
            "storage",
            "build",
            "no api key",
            "loopback",
        ):
            self.assertIn(fragment, text)
        self.assertRegex(text, r"(unauth|no api[- ]key|without authentication)")

    def test_metadata_disk_default_matches_production_capacity_not_magic(self):
        data = self.metadata()
        disk = data["install_methods"][0]["resources"]["hdd"]
        self.assertGreaterEqual(disk, 64)
        self.assertTrue(
            HOST_SCRIPT.is_file(), f"missing production integration: {HOST_SCRIPT}"
        )
        source = HOST_SCRIPT.read_text(encoding="utf-8")
        match = re.search(r'var_disk="\$\{var_disk:-([0-9]+)\}"', source)
        self.assertIsNotNone(match, "host script must expose its numeric disk default")
        self.assertEqual(disk, int(match.group(1)))
        self.assertIn("packs.json", INSTALL_SCRIPT.read_text(encoding="utf-8"))

    def test_operator_guide_and_runbook_exist_with_required_sections(self):
        guide = REPO_ROOT / "docs" / "guides" / "libosmos.md"
        self.assertTrue(guide.is_file(), f"missing production documentation: {guide}")
        text = guide.read_text(encoding="utf-8").lower()
        for fragment in (
            "prerequisite",
            "ubuntu 24.04",
            "gfx1151",
            "strix halo",
            "storage",
            "install",
            "configuration",
            "update",
            "rollback",
            "logs",
            "loopback",
            "authentication",
            "pct exec",
            "systemctl status libosmos",
            "/health",
            "/v1/models",
            "e2e",
            "ctid",
            "exit code",
        ):
            self.assertIn(fragment, text)
        self.assertIn("test_ready.md", text)

    def test_no_readiness_marker_is_fabricated(self):
        self.assertFalse(
            (REPO_ROOT / "TEST_READY.md").exists(),
            "TEST_READY.md requires recorded real Proxmox + Strix Halo E2E evidence",
        )
