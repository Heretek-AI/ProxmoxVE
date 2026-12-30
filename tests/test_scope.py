import subprocess
import tempfile
import unittest
from pathlib import Path

from tests import scope


class TestScopePaths(unittest.TestCase):
    def test_valid_four_files_single_app(self) -> None:
        ok, extra, msg = scope.check_paths([
            "ct/hickory-dns.sh",
            "ct/headers/hickory-dns",
            "install/hickory-dns-install.sh",
            "frontend/public/json/hickory-dns.json",
        ])
        self.assertTrue(ok)
        self.assertEqual(extra, [])
        self.assertIsNone(msg)

    def test_valid_subset_of_four_files_single_app(self) -> None:
        ok, extra, msg = scope.check_paths([
            "ct/13ft.sh",
            "install/13ft-install.sh",
        ])
        self.assertTrue(ok)
        self.assertEqual(extra, [])
        self.assertIsNone(msg)

    def test_fails_on_extra_file_in_tests(self) -> None:
        ok, extra, _ = scope.check_paths([
            "ct/bindery.sh",
            "tests/scope.py",
        ])
        self.assertFalse(ok)
        self.assertEqual(extra, ["tests/scope.py"])

    def test_fails_on_multiple_apps(self) -> None:
        ok, extra, msg = scope.check_paths([
            "ct/bindery.sh",
            "ct/pulsarr.sh",
        ])
        self.assertFalse(ok)
        self.assertEqual(extra, ["ct/pulsarr.sh"])
        self.assertIn("multiple apps", msg or "")

    def test_fails_on_uppercase_or_invalid_slug(self) -> None:
        ok, extra, _ = scope.check_paths(["ct/BadName.sh"])
        self.assertFalse(ok)
        self.assertEqual(extra, ["ct/BadName.sh"])

        ok2, extra2, _ = scope.check_paths(["ct/-leading-dash.sh"])
        self.assertFalse(ok2)
        self.assertEqual(extra2, ["ct/-leading-dash.sh"])

    def test_fails_on_empty_diff(self) -> None:
        ok, extra, msg = scope.check_paths([])
        self.assertFalse(ok)
        self.assertEqual(extra, [])
        self.assertIn("no changed files", msg or "")


class TestScopeGitIntegration(unittest.TestCase):
    def _init_repo(self, root: Path) -> str:
        def git(*args: str) -> str:
            res = subprocess.run(
                ["git", *args],
                cwd=str(root),
                check=True,
                capture_output=True,
                text=True,
            )
            return res.stdout.strip()

        git("init", "-q")
        git("config", "user.name", "Test")
        git("config", "user.email", "test@example.com")
        (root / "README.md").write_text("base\n", encoding="utf-8")
        git("add", "README.md")
        git("commit", "-q", "-m", "base")
        return git("rev-parse", "HEAD")

    def test_git_diff_passes_and_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = self._init_repo(root)
            (root / "ct" / "headers").mkdir(parents=True)
            (root / "install").mkdir()
            (root / "frontend" / "public" / "json").mkdir(parents=True)
            for rel in (
                "ct/demo.sh",
                "ct/headers/demo",
                "install/demo-install.sh",
                "frontend/public/json/demo.json",
            ):
                (root / rel).write_text("ok\n", encoding="utf-8")
            subprocess.run(["git", "add", "ct", "install", "frontend"], cwd=str(root), check=True)
            subprocess.run(["git", "commit", "-q", "-m", "add demo"], cwd=str(root), check=True)

            paths = scope.get_changed_paths(base, cwd=root)
            ok, extra, _ = scope.check_paths(paths)
            self.assertTrue(ok)
            self.assertEqual(extra, [])

            (root / "AGENTS.md").write_text("tamper\n", encoding="utf-8")
            subprocess.run(["git", "add", "AGENTS.md"], cwd=str(root), check=True)
            subprocess.run(["git", "commit", "-q", "-m", "tamper"], cwd=str(root), check=True)

            bad_paths = scope.get_changed_paths(base, cwd=root)
            ok2, extra2, _ = scope.check_paths(bad_paths)
            self.assertFalse(ok2)
            self.assertEqual(extra2, ["AGENTS.md"])


if __name__ == "__main__":
    unittest.main()
