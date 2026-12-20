#!/usr/bin/env python3
"""Regression tests for the native Mermaid Live Editor probe helpers."""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "mermaid-live-editor-install.sh"
CT = REPO_ROOT / "ct" / "mermaid-live-editor.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "mermaid-live-editor.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}(")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0 and "{" in "\n".join(out):
            break
    return "\n".join(out)


class MermaidLiveEditorProbeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def test_probe_host_preserves_configured_loopback_addresses(self) -> None:
        cases = {
            "127.0.0.2": "127.0.0.2",
            "127.0.0.1": "127.0.0.1",
            "0.0.0.0": "127.0.0.1",
            "localhost": "127.0.0.1",
            "192.168.1.5": "192.168.1.5",
        }
        for name, source in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(source=name):
                fn = _extract_function(source, "mermaid_live_editor_probe_host")
                script = (
                    fn
                    + "\nfor h in 127.0.0.2 127.0.0.1 0.0.0.0 localhost 192.168.1.5; do"
                    + ' printf "%s=%s\\n" "$h" "$(mermaid_live_editor_probe_host "$h")"; done\n'
                )
                proc = subprocess.run(
                    ["bash", "-c", script], capture_output=True, text=True, timeout=60
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                got = dict(
                    line.split("=", 1)
                    for line in proc.stdout.splitlines()
                    if "=" in line
                )
                self.assertEqual(got, cases)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "mermaid-live-editor")
        self.assertEqual(
            self.meta["install_methods"][0]["script"], "ct/mermaid-live-editor.sh"
        )


if __name__ == "__main__":
    unittest.main()
