#!/usr/bin/env python3
"""Regression tests for the native tldraw LXC installer."""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "tldraw-install.sh"
CT = REPO_ROOT / "ct" / "tldraw.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "tldraw.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    if name == "update_script":
        end = next(i for i in range(start, len(lines)) if lines[i] == "start")
        return "\n".join(lines[start:end])
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class TldrawInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_no_tap_pkg_dependencies(self) -> None:
        for text in (self.installer, self.ct, META.read_text(encoding="utf-8")):
            self.assertNotIn("tap-pkg.func", text)
            self.assertNotIn("tap_pkg_", text)
            self.assertNotIn("homebrew-tap", text)

    def test_validators_and_env_helpers(self) -> None:
        fn = _extract_function(self.installer, "tldraw_host_valid")
        script = fn + '\nfor h in 127.0.0.1 0.0.0.0 localhost 10.0.0.256 ""; do if tldraw_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi; done\n'
        res = self.run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("OK 127.0.0.1", res.stdout)
        self.assertIn("BAD 10.0.0.256", res.stdout)

        helpers = "\n".join(_extract_function(self.installer, n) for n in ("tldraw_env_value", "tldraw_env_host", "tldraw_env_port", "tldraw_probe_host"))
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "tldraw.env"
            env_file.write_text("TLDRAW_HOST=0.0.0.0\nTLDRAW_PORT=19113\n", encoding="utf-8")
            res = self.run_bash(
                helpers
                + f'\nTLDRAW_ENV_FILE="{env_file}"\nTLDRAW_HOST="127.0.0.1"\nTLDRAW_PORT="18113"\n'
                + 'printf "host=%s\\nport=%s\\nprobe=%s\\n" "$(tldraw_env_host)" "$(tldraw_env_port)" "$(tldraw_probe_host "$(tldraw_env_host)")"\n'
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            parsed = dict(l.split("=", 1) for l in res.stdout.splitlines() if "=" in l)
            self.assertEqual(parsed, {"host": "0.0.0.0", "port": "19113", "probe": "127.0.0.1"})

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="tldraw"', self.ct)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("https://api.github.com/repos/tldraw/tldraw/releases/latest", self.installer)
        self.assertIn("tldraw_patch_template", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("tldraw_rollback_and_probe", updater)
        self.assertIn("tldraw_wait_for_health", updater)
        self.assertGreater(updater.index("systemctl restart tldraw"), updater.index("esbuild"))
        self.assertGreater(updater.index("tldraw_wait_for_health"), updater.index("systemctl restart tldraw"))
        self.assertGreater(updater.index('>"$TLDRAW_VERSION_FILE"'), updater.index("tldraw_wait_for_health"))

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "tldraw")
        self.assertEqual(self.meta["interface_port"], 18113)
        self.assertEqual(self.meta["config_path"], "/opt/tldraw/tldraw.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (2, 2048, 8))


if __name__ == "__main__":
    unittest.main()
