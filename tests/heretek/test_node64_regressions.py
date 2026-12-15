#!/usr/bin/env python3
"""Regression tests for Node64 CodeRabbit findings on PR #666.

Covers:
- the JSON ``os`` value must be the editor's exact ``Debian`` name;
- the capability note must describe the default unprivileged container
  (which keeps CAP_NET_BIND_SERVICE/CAP_NET_RAW/CAP_NET_ADMIN);
- ``sha256sum`` is not an apt package (coreutils provides the binary);
- round 3: the catalog OS facet compared labels exactly, splitting
  ``Debian 13`` (newer entries, incl. node64) from ``debian 13``
  (grandfathered gsqhalo/gufo entries). The facet is now normalized
  case-insensitively in the frontend (``osFacetKey``/``osFacetOptions``
  in ``lib/script-meta.ts``, used by ``catalog.tsx``) while display
  (``osLabel``) and the editor value ``Debian`` stay unchanged;
- the capability bit mapping (10=NET_BIND_SERVICE, 12=NET_ADMIN,
  13=NET_RAW) exercised against the real installer lines;
- round 4: clearing a checked OS facet from a shared URL carrying a
  differently-cased value (``?os=Debian+13``) must remove every
  normalized match instead of appending a duplicate;
- round 4: the TS helper check needs ``node --experimental-strip-types``
  (Node >= 22.6); older runtimes skip explicitly instead of failing.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "node64-install.sh"
SITE_JSON = REPO_ROOT / "frontend" / "public" / "json" / "node64.json"
SITE_CONFIG = REPO_ROOT / "frontend" / "src" / "config" / "site-config.tsx"


class Node64JsonTests(unittest.TestCase):
    def test_os_name_matches_editor_exactly(self):
        data = json.loads(SITE_JSON.read_text())
        os_name = data["install_methods"][0]["resources"]["os"]
        self.assertEqual(os_name, "Debian")
        if SITE_CONFIG.is_file():
            self.assertIn('"Debian"', SITE_CONFIG.read_text())

    def test_capability_note_describes_default_container(self):
        data = json.loads(SITE_JSON.read_text())
        notes = [n["text"] for n in data["notes"] if "CAP_NET_RAW" in n["text"]]
        self.assertTrue(notes, "expected a capability note")
        text = notes[0]
        self.assertNotIn("runs without CAP_NET_RAW", text)
        self.assertNotIn("are not available here", text)
        self.assertIn("bounding set allows them", text)


class Node64InstallTests(unittest.TestCase):
    def test_sha256sum_is_not_an_apt_package(self):
        text = INSTALL_SCRIPT.read_text()
        start = text.index("apt-get install -y")
        block = text[start : text.index("\n\n", start)]
        tokens = block.replace("\\", " ").split()
        self.assertNotIn("sha256sum", tokens)

    def _caps_for(self, capbnd: int) -> list[str]:
        lines = [
            line.strip()
            for line in INSTALL_SCRIPT.read_text().splitlines()
            if "APS+=" in line or line.strip() == "APS=()"
        ]
        self.assertEqual(len(lines), 4, f"expected APS init + 3 checks, got {lines}")
        script = (
            f"CAPBND={capbnd:x}\n"
            + "\n".join(lines)
            + "\nprintf '%s\\n' \"${APS[@]}\"\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=30
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return [ln for ln in proc.stdout.splitlines() if ln]

    def test_capability_bits_12_and_13(self):
        # Linux: 10=CAP_NET_BIND_SERVICE, 12=CAP_NET_ADMIN, 13=CAP_NET_RAW.
        self.assertEqual(self._caps_for(1 << 12), ["CAP_NET_ADMIN"])
        self.assertEqual(self._caps_for(1 << 13), ["CAP_NET_RAW"])
        self.assertEqual(self._caps_for(1 << 10), ["CAP_NET_BIND_SERVICE"])
        self.assertEqual(
            set(self._caps_for((1 << 10) | (1 << 12) | (1 << 13))),
            {"CAP_NET_BIND_SERVICE", "CAP_NET_ADMIN", "CAP_NET_RAW"},
        )
        self.assertEqual(self._caps_for(0), [])


class Node64OsFacetTests(unittest.TestCase):
    """Round-3 regression: catalog OS facet must not split on case."""

    META = REPO_ROOT / "frontend" / "src" / "lib" / "script-meta.ts"
    CATALOG = REPO_ROOT / "frontend" / "src" / "components" / "heretek" / "catalog.tsx"

    def test_catalog_uses_case_insensitive_facet(self):
        meta = self.META.read_text(encoding="utf-8")
        catalog = self.CATALOG.read_text(encoding="utf-8")
        self.assertRegex(meta, r"export function osFacetKey\(script: Script\)")
        self.assertIn("toLowerCase()", meta)
        self.assertRegex(meta, r"export function osFacetOptions")
        self.assertIn("osFacetOptions(scripts)", catalog)
        self.assertRegex(
            catalog,
            r"state\.os\.some\(o => o\.trim\(\)\.toLowerCase\(\) === osFacetKey\(s\)\)",
        )
        self.assertIn('count("os", s => osFacetKey(s) === o.key)', catalog)
        # Round 4: clearing a checked OS box from a differently-cased
        # shared URL (?os=Debian+13) removes every normalized match
        # instead of exact-equal toggling (which appended a duplicate).
        self.assertRegex(
            catalog,
            r"state\.os\.filter\(o => o\.trim\(\)\.toLowerCase\(\) !== key\)",
        )
        self.assertIn("toggleOs(o.key)", catalog)
        self.assertNotIn("toggle(state.os, o.key)", catalog)
        # The exact-match facet wiring is gone.
        self.assertNotIn("state.os.includes(osLabel(s)", catalog)
        self.assertNotIn("new Set(scripts.map(osLabel)", catalog)
        # Display path untouched: osLabel returns the raw metadata label.
        self.assertIn('return `${r.os}${r.version ? ` ${r.version}` : ""}`;', meta)

    def _facet_key(self, path: Path) -> str:
        data = json.loads(path.read_text(encoding="utf-8"))
        r = data["install_methods"][0]["resources"]
        return f"{r['os']} {r['version']}".strip().lower()

    def test_node64_shares_facet_with_lowercase_legacy_entries(self):
        base = REPO_ROOT / "frontend" / "public" / "json"
        node64 = self._facet_key(base / "node64.json")
        self.assertEqual(node64, "debian 13")
        for legacy in ("gsqhalo.json", "gufo.json"):
            path = base / legacy
            if path.is_file():
                self.assertEqual(self._facet_key(path), node64, legacy)

    def _node_version(self, node: str) -> tuple[int, int, int] | None:
        proc = subprocess.run(
            [node, "--version"], capture_output=True, text=True, timeout=30
        )
        match = re.search(r"v(\d+)\.(\d+)\.(\d+)", proc.stdout)
        return tuple(map(int, match.groups())) if match else None

    def test_facet_helpers_behavior_under_node(self):
        node = shutil.which("node")
        if node is None:
            raise unittest.SkipTest("node not available for TS helper check")
        # --experimental-strip-types exists only on Node >= 22.6; the
        # frontend README documents Node 18+, so older runtimes must
        # skip explicitly rather than fail on the flag itself.
        version = self._node_version(node)
        if version is None or version < (22, 6, 0):
            raise unittest.SkipTest(
                "--experimental-strip-types requires Node >= 22.6 "
                f"(found {version}); skipping TS helper check"
            )
        driver = (
            "const meta = await import(process.argv[2]);\n"
            "const { osFacetKey, osFacetOptions, osLabel } = meta;\n"
            "const mk = (os, version) => ({ install_methods: [{ resources: { os, version } }] });\n"
            "const assert = (c, m) => { if (!c) { console.error('FAIL:', m); process.exit(1); } };\n"
            "assert(osFacetKey(mk('Debian', '13')) === osFacetKey(mk('debian', '13')), 'facet keys equal across case');\n"
            "assert(osLabel(mk('debian', '13')) === 'debian 13', 'display unchanged lowercase');\n"
            "assert(osLabel(mk('Debian', '13')) === 'Debian 13', 'display unchanged Debian');\n"
            "const opts = osFacetOptions([mk('Debian','13'), mk('debian','13'), mk('debian','13'), mk('ubuntu','24.04'), mk('Ubuntu','24.04')]);\n"
            "assert(opts.length === 2, 'two facets');\n"
            "assert(opts.find(o => o.key === 'debian 13').label === 'debian 13', 'majority label wins');\n"
            "assert(opts.find(o => o.key === 'ubuntu 24.04').label === 'Ubuntu 24.04', 'capitalized tie-break');\n"
            "console.log('ok');\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "driver.mjs"
            script.write_text(driver, encoding="utf-8")
            proc = subprocess.run(
                [node, "--experimental-strip-types", str(script), str(self.META)],
                capture_output=True,
                text=True,
                timeout=60,
            )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("ok", proc.stdout)


if __name__ == "__main__":
    unittest.main()
