#!/usr/bin/env python3
"""Regression tests for PR #48 remediation (CodeRabbit threads)."""

from __future__ import annotations
import os, re, shutil, subprocess, tempfile, unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "gufo-install.sh"
CT = REPO_ROOT / "ct" / "gufo.sh"


class HomebrewRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")

    def test_homebrew_branch_requires_gufo_package_installed(self):
        self.assertIn("brew list heretek-ai/tap/gufo", self.ct)
        guard = self.ct.index("brew list heretek-ai/tap/gufo")
        self.assertLess(guard, self.ct.index("Updating ${APP} via Homebrew"))
        # legacy gufo-build path still reachable after the brew guard
        self.assertLess(guard, self.ct.index("gufo-build"))

    def test_brew_update_failure_not_swallowed(self):
        brew_block = self.ct[
            self.ct.index("brew list") : self.ct.index("Restarting Service")
        ]
        self.assertNotRegex(
            brew_block, r"brew update.*\|\| true|brew upgrade.*\|\| true"
        )
        self.assertIn("msg_error", brew_block)
        self.assertIn("exit 1", brew_block)

    def test_render_group_clash_fails_loudly(self):
        # existing render group with different GID must error, not || true swallow
        self.assertNotRegex(self.install, r"groupadd.*\|\| true")
        self.assertIn("getent group render", self.install)
        render_block = self.install[
            self.install.index("renderD128") : self.install.index("Installing Homebrew")
        ]
        self.assertIn("msg_error", render_block)
        self.assertIn("exit 1", render_block)

    def test_both_qwen_shards_downloaded(self):
        self.assertIn("00002-of-00002.gguf", self.install)
        self.assertIn("GUFO_MODEL_URL2", self.install)
        fetch = self.install[self.install.index("gufo-model-fetch") :]
        self.assertIn("GUFO_MODEL", fetch)
        self.assertIn("GUFO_MODEL_URL2", fetch)

    def test_resources_checked_after_backend_selection(self):
        # The raised var_cpu/var_ram defaults must not gate the Homebrew
        # bottle upgrade path: check_container_resources aborts in
        # unattended mode (exit 113) when the existing LXC is smaller, yet
        # `brew upgrade` of a bottle builds nothing. The check belongs on
        # the legacy gufo-build (source build) path only.
        guard = self.ct.index("brew list heretek-ai/tap/gufo")
        brew_branch = self.ct[guard : self.ct.index("gufo-build")]
        self.assertNotIn("check_container_resources", brew_branch)
        self.assertGreater(self.ct.index("check_container_resources"), guard)

    def test_download_loop_actively_fetches_both_shards(self):
        # Extract the generated gufo-model-fetch script and run it with a
        # stubbed curl: both fetch_one calls must execute (not be commented
        # out), hit curl with their URLs, and promote .part -> dest.
        if shutil.which("bash") is None:
            raise unittest.SkipTest("requires bash")
        m = re.search(
            r"cat <<'EOF' >/usr/local/bin/gufo-model-fetch\n(.*?)\nEOF\n",
            self.install,
            re.DOTALL,
        )
        self.assertIsNotNone(m, "gufo-model-fetch heredoc not found")
        script = m.group(1)
        # Strip comment lines so a disabled (commented) loop cannot pass.
        active = [
            line
            for line in script.splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        ]
        fetch_lines = [line for line in active if line.startswith("fetch_one ")]
        self.assertEqual(len(fetch_lines), 2, fetch_lines)
        self.assertTrue(any("GUFO_MODEL_URL2" in line for line in fetch_lines))
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stub = root / "curl"
            stub.write_text(
                "#!/usr/bin/env bash\n"
                'out=""\n'
                "while [[ $# -gt 0 ]]; do\n"
                '  case "$1" in\n'
                '    -o) out="$2"; shift 2 ;;\n'
                '    *) last="$1"; shift ;;\n'
                "  esac\n"
                "done\n"
                'printf "%s" "$last" >"$out"\n'
            )
            stub.chmod(0o755)
            work = root / "work"
            work.mkdir()
            fetch_py = root / "gufo-model-fetch"
            fetch_py.write_text(script)
            env = {
                **os.environ,
                "PATH": f"{root}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "GUFO_MODEL": str(work / "shard1.gguf"),
                "GUFO_MODEL_URL": "https://example.invalid/shard1.gguf",
                "GUFO_MODEL2": str(work / "shard2.gguf"),
                "GUFO_MODEL_URL2": "https://example.invalid/shard2.gguf",
            }
            r = subprocess.run(
                ["bash", str(fetch_py)],
                capture_output=True,
                text=True,
                env=env,
                timeout=60,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(
                (work / "shard1.gguf").read_bytes(),
                b"https://example.invalid/shard1.gguf",
            )
            self.assertEqual(
                (work / "shard2.gguf").read_bytes(),
                b"https://example.invalid/shard2.gguf",
            )
            self.assertFalse((work / "shard1.gguf.url").exists())
            self.assertFalse((work / "shard2.gguf.url").exists())


if __name__ == "__main__":
    unittest.main()
