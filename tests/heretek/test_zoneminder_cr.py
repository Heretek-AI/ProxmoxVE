#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #724 (ZoneMinder).

1. frontend/public/json/zoneminder.json declared os "debian", but the
   editor defines the option as "Debian" (site-config.tsx) and matches
   by exact name, so the version list came up empty. The JSON must use
   the editor's exact OS name.
2. The catalog note offered a privileged container as an alternative
   for local cameras, but a privileged container does not receive
   /dev/video* nodes by default (only the serial nodes are mounted).
   The note must require explicit device passthrough instead.
3. The storage note only mentioned ZM_DIR_EVENTS; cameras on a named
   storage area keep recording to that area's persisted Storage.Path.
   The note must direct users to update the selected storage area.
4. install/zoneminder-install.sh replaced the web admin password but
   the Debian schema initializes ZM_OPT_USE_AUTH to 0, leaving the
   web interface open as defaultUser regardless of the password.
   Authentication must be enabled in the same install step.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "zoneminder.json"
INSTALL_PATH = REPO_ROOT / "install" / "zoneminder-install.sh"
SITE_CONFIG_PATH = REPO_ROOT / "frontend" / "src" / "config" / "site-config.tsx"


def editor_os_names() -> list[str]:
    """Top-level OS names only, tracked by brace depth.

    A flat ``name: "..."`` scan also captures the nested version names
    ("12", "13", "22.04", ...), which would let resources.os="13" pass
    the membership assertions even though the editor then finds no
    matching OS. Collect only names at depth 1 (direct entries of the
    OperatingSystems array), not inside their ``versions`` lists.
    """
    text = SITE_CONFIG_PATH.read_text(encoding="utf-8")
    match = re.search(r"OperatingSystems[^=]*=\s*\[", text)
    if not match:
        raise AssertionError("OperatingSystems list not found in site-config.tsx")
    names: list[str] = []
    depth = 0
    for token in re.finditer(r'[{}[\]]|\bname:\s*"([^"]+)"', text[match.end() :]):
        symbol = token.group(0)
        if symbol == "{":
            depth += 1
        elif symbol == "}":
            depth -= 1
        elif symbol == "]" and depth == 0:
            break  # end of the OperatingSystems array
        elif symbol == "[":
            continue
        elif depth == 1 and token.group(1) is not None:
            names.append(token.group(1))
    return names


class CatalogTests(unittest.TestCase):
    def setUp(self):
        self.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.notes = " ".join(note["text"] for note in self.data["notes"])

    def test_os_extraction_excludes_nested_version_names(self):
        names = editor_os_names()
        self.assertEqual(names, ["Debian", "Ubuntu"])
        for version in ("12", "13", "22.04", "24.04"):
            self.assertNotIn(version, names)

    def test_os_value_matches_editor_option_exactly(self):
        names = editor_os_names()
        self.assertIn("Debian", names)
        for method in self.data["install_methods"]:
            os_value = method["resources"]["os"]
            self.assertIn(
                os_value,
                names,
                f"os {os_value!r} has no matching editor option; "
                "the install-method version selector would be empty",
            )

    def test_local_camera_note_requires_explicit_device_passthrough(self):
        self.assertNotIn("or a privileged container", self.notes)
        self.assertIn("explicit device passthrough", self.notes)
        self.assertIn("/dev/video", self.notes)

    def test_storage_note_covers_named_storage_areas(self):
        self.assertIn("ZM_DIR_EVENTS", self.notes)
        # Cameras on a named storage area ignore ZM_DIR_EVENTS (it only
        # applies to storage ID 0); the note must say where to change it.
        self.assertIn("Storage.Path", self.notes)
        self.assertIn("storage area", self.notes)


class InstallScriptTests(unittest.TestCase):
    def setUp(self):
        self.text = INSTALL_PATH.read_text(encoding="utf-8")

    def test_authentication_enabled_before_services_start(self):
        # The schema import creates the Config rows; the web admin
        # password UPDATE and the ZM_OPT_USE_AUTH enable must both run
        # before Apache/ZoneMinder are started/exposed.
        schema_at = self.text.index("zm_create.sql")
        auth_at = self.text.index(
            "UPDATE Config SET Value='1' WHERE Name='ZM_OPT_USE_AUTH';"
        )
        apache_at = self.text.index("a2enconf zoneminder")
        start_at = self.text.index("systemctl enable --now zoneminder")
        self.assertLess(schema_at, auth_at)
        self.assertLess(auth_at, start_at)
        # Same heredoc/session as the admin password replacement, so
        # enabling auth cannot drift away from setting the password.
        password_update_at = self.text.index("UPDATE Users SET Password=")
        self.assertLess(password_update_at, auth_at)
        self.assertLess(auth_at, apache_at)


if __name__ == "__main__":
    unittest.main()
