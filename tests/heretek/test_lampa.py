#!/usr/bin/env python3
"""Regression tests for the native Lampa LXC installer."""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "lampa-install.sh"
CT = REPO_ROOT / "ct" / "lampa.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "lampa.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class LampaInstallerTests(unittest.TestCase):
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

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "lampa_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = ["10.0.0.256", "999.0.0.1", "127.0.0.1/32", "example.com", "host name", "::1", "[::1]", "1.2.3", "1.2.3.4.5", "-1.2.3.4", ""]
        script = fn + '\nwhile IFS= read -r h; do\n  if lampa_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\ndone\n'
        proc = subprocess.run(["bash", "-c", script], input="\n".join(valid + invalid) + "\n", capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "lampa_port_valid")
        script = (
            "msg_error() { :; }\n"
            + fn
            + '\nfor p in 1 18064 65535 00080 00065535 0 00000 65536 0100000 abc "" -1 "18064 " 99999999999999999999; do\n'
            '  if lampa_port_valid TEST_PORT "$p"; then echo "OK [$p]"; else echo "BAD [$p]"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18064", "65535", "00080", "00065535"):
            self.assertIn(f"OK [{port}]", lines)
        for port in ("0", "00000", "65536", "0100000", "abc", "", "-1", "18064 ", "99999999999999999999"):
            self.assertIn(f"BAD [{port}]", lines)

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        if source == self.installer:
            names = ("lampa_env_value", "lampa_env_host", "lampa_env_port", "lampa_probe_host")
            host_fn, port_fn = "lampa_env_host", "lampa_env_port"
        else:
            names = ("lampa_env_value", "lampa_config_host", "lampa_config_port", "lampa_probe_host")
            host_fn, port_fn = "lampa_config_host", "lampa_config_port"
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "lampa.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nLAMPA_ENV_FILE="{env_file}"\n'
                + 'LAMPA_HOST="127.0.0.1"\nLAMPA_PORT="18064"\n'
                + 'LAMPA_DEFAULT_HOST="127.0.0.1"\nLAMPA_DEFAULT_PORT="18064"\n'
                + f'printf "host=%s\\n" "$({host_fn})"\n'
                + f'printf "port=%s\\n" "$({port_fn})"\n'
                + f'printf "probe=%s\\n" "$(lampa_probe_host "$({host_fn})")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)

    def test_env_parse_and_seed(self) -> None:
        out = self._run_config_helpers(self.installer, "LAMPA_HOST=0.0.0.0\nLAMPA_PORT=8536\n")
        self.assertEqual(out, {"host": "0.0.0.0", "port": "8536", "probe": "127.0.0.1"})

        seed_fn = _extract_function(self.installer, "lampa_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "lampa.env"
            var_dir = Path(tmp) / "var"
            script = (
                'msg_info() { :; }\nmsg_ok() { :; }\n'
                f'LAMPA_ENV_FILE="{env_file}"\nLAMPA_HOST="127.0.0.1"\nLAMPA_PORT="18064"\nLAMPA_VAR_DIR="{var_dir}"\n'
                + seed_fn
                + "\nlampa_seed_env\n"
            )
            res = self.run_bash(script)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="lampa"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-1}"', self.ct)
        self.assertIn('var_ram="${var_ram:-512}"', self.ct)
        self.assertIn("https://api.github.com/repos/yumata/lampa/commits/", self.installer)
        self.assertIn("ExecStart=${LAMPA_LAUNCHER}", self.installer)

        update_body = _extract_function(self.ct, "update_script")
        self.assertIn("lampa_rollback_and_probe", update_body)
        self.assertIn("lampa_wait_for_health", update_body)
        self.assertGreater(update_body.index("systemctl restart lampa"), update_body.index("tar --no-same-owner"))
        self.assertGreater(update_body.index("lampa_wait_for_health"), update_body.index("systemctl restart lampa"))
        self.assertGreater(update_body.index('>"$LAMPA_VERSION_FILE"'), update_body.index("lampa_wait_for_health"))

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "lampa")
        self.assertEqual(self.meta["interface_port"], 18064)
        self.assertEqual(self.meta["config_path"], "/opt/lampa/lampa.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (1, 512, 8))
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("127.0.0.1:18064", notes)
        self.assertIn("GPL-2.0-only", notes)


if __name__ == "__main__":
    unittest.main()
