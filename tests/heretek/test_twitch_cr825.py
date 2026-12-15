#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #825 (TwitchMiner)."""

from __future__ import annotations
import json, os, re, shutil, stat, subprocess, tempfile, unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "twitch-miner.sh"
INSTALL_PATH = REPO_ROOT / "install" / "twitch-miner-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "twitch-miner.json"

FAKE_GIT = """#!/bin/sh
echo "git $*" >> "$FAKE_LOG"
case " $* " in
  *" fetch "*) exit 0 ;;
  *" tag "*) printf '2.0.8-rc.1\\n2.0.7\\n' ;;
  *" rev-list "*) printf 'abc123latestcommit\\n' ;;
  *" checkout "*) exit 0 ;;
  *" rev-parse "*) printf 'abc123latestcommit\\n' ;;
  *) echo "unexpected git $*" >&2; exit 1 ;;
esac
exit 0
"""
FAKE_RUNUSER = """#!/bin/sh
echo "runuser $*" >> "$FAKE_LOG"
shift 3
exec "$@"
"""
FAKE_SYSTEMCTL = '#!/bin/sh\necho "systemctl $*" >> "$FAKE_LOG"\ncase "$1" in is-enabled) exit 1 ;; esac\nexit 0\n'
FAKE_CHOWN = "#!/bin/sh\nexit 0\n"
FAKE_PIP = '#!/bin/sh\necho "pip $*" >> "$FAKE_LOG"\nexit 0\n'

DRIVER_PREAMBLE = """#!/usr/bin/env bash
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO $*"; }
msg_ok() { echo "OK $*"; }
msg_error() { echo "ERROR $*" >&2; }
STD=""
APP="Twitch Channel Points Miner"
"""


def extract_update_script(text):
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


class TwitchUpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.opt = root / "opt" / "twitch-miner"
        self.app = self.opt / "app"
        (self.app / ".git").mkdir(parents=True)
        (self.app / "run.py").write_text("# operator run.py\n")
        (self.app / "cookies").mkdir()
        (self.app / "cookies" / "alice.pkl").write_text("COOKIE-DATA")
        (self.app / "requirements.txt").write_text("requests\n")
        self.etc = root / "etc" / "twitch-miner"
        self.etc.mkdir(parents=True)
        (self.etc / "twitch-miner.env").write_text("TWITCH_USERNAME=alice\n")
        (self.opt / "venv" / "bin").mkdir(parents=True)
        _pip = self.opt / "venv" / "bin" / "pip"
        _pip.write_text(FAKE_PIP)
        _pip.chmod(_pip.stat().st_mode | stat.S_IEXEC)
        self.log_file = root / "calls.log"
        self.log_file.write_text("")
        for name, body in (
            ("chown", FAKE_CHOWN),
            ("git", FAKE_GIT),
            ("runuser", FAKE_RUNUSER),
            ("systemctl", FAKE_SYSTEMCTL),
        ):
            p = self.bin / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)
        func = extract_update_script(CT_PATH.read_text())
        func = func.replace("/opt/twitch-miner", str(self.opt))
        func = func.replace("/etc/twitch-miner", str(self.etc))
        self.driver = root / "driver.sh"
        self.driver.write_text(DRIVER_PREAMBLE + func + "\nupdate_script\n")

    def run_update(self, **extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log_file)
        env.update(extra)
        return subprocess.run(
            ["bash", "-e", str(self.driver)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def log(self):
        return self.log_file.read_text()

    def test_git_as_owner_and_numeric_filter_and_success(self):
        r = self.run_update()
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertIn("runuser -u twitch-miner -- git fetch", self.log())
        self.assertIn("checkout 2.0.7", self.log())
        self.assertNotIn("checkout 2.0.8-rc.1", self.log())
        self.assertIn("2.0.7", (self.opt / "VERSION").read_text())
        # cookie restored byte-for-byte
        self.assertEqual(
            (self.app / "cookies" / "alice.pkl").read_text(), "COOKIE-DATA"
        )

    def write_install_stub(self):
        # Stub `install` (first on PATH via self.bin) to fail ONLY
        # when the env-file destination is a target argument, and
        # pass everything else through to the real install. Unlike
        # read-only permission bits, this fails deterministically
        # even when the tests run as root (root bypasses mode bits,
        # which made the previous chmod-based failure evaporate).
        real_install = shutil.which("install")
        self.assertIsNotNone(real_install)
        stub = self.bin / "install"
        stub.write_text(
            "#!/bin/sh\n"
            'for a in "$@"; do\n'
            '  if [ -n "${FAKE_ENV_DEST:-}" ] && [ "$a" = "$FAKE_ENV_DEST" ]; then\n'
            '    echo "simulated env restore failure" >&2; exit 1\n'
            "  fi\n"
            "done\n"
            f'exec "{real_install}" "$@"\n'
        )
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        return stub

    def test_restore_failure_keeps_backup_and_reports_location(self):
        # env restore must fail identically for root and non-root:
        # stub `install` to fail only for the env destination.
        self.write_install_stub()
        dest = self.etc / "twitch-miner.env"
        r = self.run_update(FAKE_ENV_DEST=str(dest))
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        # The failure must be reported as manual-restore/reuse, not
        # a bare "re-run to retry" (a rerun used to back up the
        # partial live files over the only complete backup).
        self.assertIn("Restore the live files", out)
        m = re.search(r"(?:kept at|retained under) (/[^ \n]+)", out)
        self.assertIsNotNone(m, out)
        bdir = Path(m.group(1))
        # reported path may be the backup dir or a file inside it
        cand = bdir if bdir.is_dir() else bdir.parent
        self.assertTrue(cand.is_dir(), f"backup kept dir gone: {cand} out={out}")
        cookie = cand / "cookies" / "alice.pkl"
        if not cookie.exists():
            cookie = cand / "alice.pkl"
        # credential must survive in whatever backup location remains
        found = list(cand.rglob("alice.pkl"))
        self.assertTrue(found, f"credential lost; backup tree={list(cand.rglob('*'))}")
        self.assertEqual(found[0].read_text(), "COOKIE-DATA")

    def test_rerun_reuses_retained_backup_not_partial_live(self):
        # After a failed restore the live files are partial. A rerun
        # must reuse the retained complete backup, NOT back up the
        # partial live state over it (the old "re-run to retry"
        # behaviour destroyed the only complete cookie copy).
        stub = self.write_install_stub()
        dest = self.etc / "twitch-miner.env"
        r1 = self.run_update(FAKE_ENV_DEST=str(dest))
        self.assertNotEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        # Simulate the partial live state left by the failed restore.
        (self.app / "cookies" / "alice.pkl").write_text("PARTIAL")
        (self.app / "run.py").write_text("# partial run.py\n")
        stub.unlink()
        r2 = self.run_update()
        out2 = r2.stdout + r2.stderr
        self.assertEqual(r2.returncode, 0, out2)
        self.assertIn("Reusing protected backup", out2)
        # Restored from the RETAINED backup, not the partial live files.
        self.assertEqual(
            (self.app / "cookies" / "alice.pkl").read_text(), "COOKIE-DATA"
        )
        self.assertEqual((self.app / "run.py").read_text(), "# operator run.py\n")
        # Backup is consumed only after a fully successful restore.
        self.assertFalse((self.opt / ".update-backup").exists())


class StaticTests(unittest.TestCase):
    def test_community_default_before_load(self):
        t = INSTALL_PATH.read_text()
        self.assertLess(
            t.index("COMMUNITY_SCRIPTS_URL="),
            t.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_no_bare_root_git_and_no_safe_directory(self):
        t = CT_PATH.read_text()
        for line in t.splitlines():
            if '"$(git ' in line or "$(git " in line:
                self.fail(f"bare root git: {line}")
        self.assertNotIn("safe.directory", t)
        self.assertIn("runuser -u twitch-miner -- git fetch", t)
        self.assertIn("runuser -u twitch-miner -- git checkout", t)

    def test_numeric_filter(self):
        t = CT_PATH.read_text()
        self.assertRegex(t, r"grep -E '\^\[0-9\]\+\\\.\[0-9\]\+\\\.\[0-9\]\+\$'")

    def test_matrix_seed_disabled(self):
        t = INSTALL_PATH.read_text()
        self.assertIn("matrix=None", t)
        self.assertIn("Matrix", t)

    def test_guard_uses_runpy_username(self):
        t = INSTALL_PATH.read_text()
        self.assertIn("ast.parse", t)
        self.assertIn("TWITCH_USERNAME", t)

    def test_token_revocation_guidance(self):
        doc = json.loads(JSON_PATH.read_text())
        notes = [
            n.get("text", "")
            for n in doc.get("notes", [])
            if "revoke" in n.get("text", "").lower()
        ]
        self.assertTrue(notes)
        text = " ".join(notes)
        self.assertIn("stop", text.lower())
        self.assertIn("disable", text.lower())
        self.assertIn("revoke", text.lower())


class GuardBehaviorTests(unittest.TestCase):
    """Run the generated start.sh against sandbox run.py/cookies."""

    def extract_start_sh(self, text):
        m = re.search(
            r"cat <<'EOF' >/opt/twitch-miner/start\.sh\n(.*?)\nEOF", text, re.S
        )
        self.assertIsNotNone(m, "start.sh heredoc not found")
        return m.group(1) + "\n"

    def test_guard_checks_runpy_account_not_env(self):
        install = INSTALL_PATH.read_text()
        src = self.extract_start_sh(install)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "opt" / "twitch-miner" / "app"
            app.mkdir(parents=True)
            (app / "cookies").mkdir()
            (app / "cookies" / "alice.pkl").write_text("x")
            (app / "run.py").write_text('TwitchChannelPointsMiner(username="bob")\n')
            venv = root / "opt" / "twitch-miner" / "venv" / "bin"
            venv.mkdir(parents=True)
            py = venv / "python"
            py.write_text(
                '#!/bin/sh\nif [ "$1" = "-c" ]; then shift; exec /usr/bin/python3 -c "$1"; fi\necho MINER_EXECUTED\n'
            )
            py.chmod(py.stat().st_mode | stat.S_IEXEC)
            script = root / "start.sh"
            script.write_text(
                src.replace("/opt/twitch-miner", str(root / "opt" / "twitch-miner"))
            )
            script.chmod(script.stat().st_mode | stat.S_IEXEC)
            env = dict(os.environ)
            env["TWITCH_USERNAME"] = "alice"
            # Explicit login policy: a caller's exported
            # TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN=1 must not leak
            # in and turn this missing-cookie refusal into a run.
            env["TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN"] = "0"
            r = subprocess.run(
                ["bash", str(script)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            out = r.stdout + r.stderr
            self.assertNotEqual(r.returncode, 0, out)
            self.assertIn("bob", out)
            self.assertNotIn("MINER_EXECUTED", out)
            # now give bob his cookie -> guard passes and miner execs
            (app / "cookies" / "bob.pkl").write_text("x")
            r2 = subprocess.run(
                ["bash", str(script)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("MINER_EXECUTED", r2.stdout + r2.stderr)

    def run_guard(self, run_py, cookie_names, **env_extra):
        install = INSTALL_PATH.read_text()
        src = self.extract_start_sh(install)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "opt" / "twitch-miner" / "app"
            app.mkdir(parents=True)
            (app / "cookies").mkdir()
            for name in cookie_names:
                (app / "cookies" / f"{name}.pkl").write_text("x")
            (app / "run.py").write_text(run_py)
            venv = root / "opt" / "twitch-miner" / "venv" / "bin"
            venv.mkdir(parents=True)
            py = venv / "python"
            py.write_text(
                '#!/bin/sh\nif [ "$1" = "-c" ]; then shift; exec /usr/bin/python3 -c "$1"; fi\necho MINER_EXECUTED\n'
            )
            py.chmod(py.stat().st_mode | stat.S_IEXEC)
            script = root / "start.sh"
            script.write_text(
                src.replace("/opt/twitch-miner", str(root / "opt" / "twitch-miner"))
            )
            script.chmod(script.stat().st_mode | stat.S_IEXEC)
            env = dict(os.environ)
            env["TWITCH_USERNAME"] = "alice"
            env["TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN"] = "0"
            env.update(env_extra)
            r = subprocess.run(
                ["bash", str(script)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            return r.returncode, r.stdout + r.stderr

    def test_guard_rejects_unresolved_variable_username(self):
        # CR thread @151: username=name (name="bob") is unresolved;
        # it must NOT fall back to TWITCH_USERNAME=alice and pass on
        # alice.pkl while run.py logs in as bob without a cookie.
        rc, out = self.run_guard(
            'name = "bob"\nTwitchChannelPointsMiner(username=name)\n', ["alice"]
        )
        self.assertNotEqual(rc, 0, out)
        self.assertIn("literal", out)
        self.assertNotIn("MINER_EXECUTED", out)

    def test_guard_positional_literal_username(self):
        rc, out = self.run_guard('TwitchChannelPointsMiner("bob")\n', ["alice"])
        self.assertNotEqual(rc, 0, out)
        self.assertIn("bob", out)
        self.assertNotIn("MINER_EXECUTED", out)
        rc, out = self.run_guard('TwitchChannelPointsMiner("bob")\n', ["bob"])
        self.assertEqual(rc, 0, out)
        self.assertIn("MINER_EXECUTED", out)

    def test_guard_qualified_call_username(self):
        rc, out = self.run_guard(
            'mod.TwitchChannelPointsMiner(username="bob")\n', ["alice"]
        )
        self.assertNotEqual(rc, 0, out)
        self.assertIn("bob", out)
        self.assertNotIn("MINER_EXECUTED", out)
        rc, out = self.run_guard(
            'mod.TwitchChannelPointsMiner(username="bob")\n', ["bob"]
        )
        self.assertEqual(rc, 0, out)
        self.assertIn("MINER_EXECUTED", out)

    def test_guard_rejects_positional_variable_and_missing_call(self):
        rc, out = self.run_guard(
            'name = "bob"\nTwitchChannelPointsMiner(name)\n', ["alice", "bob"]
        )
        self.assertNotEqual(rc, 0, out)
        self.assertIn("literal", out)
        self.assertNotIn("MINER_EXECUTED", out)
        rc, out = self.run_guard("# no miner call at all\n", ["alice"])
        self.assertNotEqual(rc, 0, out)
        self.assertIn("literal", out)
        self.assertNotIn("MINER_EXECUTED", out)

    def test_guard_interactive_override_still_allowed(self):
        # The explicit opt-in must keep working even for an
        # unresolved run.py expression.
        rc, out = self.run_guard(
            'name = "bob"\nTwitchChannelPointsMiner(username=name)\n',
            [],
            TWITCH_MINER_ALLOW_INTERACTIVE_LOGIN="1",
        )
        self.assertEqual(rc, 0, out)
        self.assertIn("MINER_EXECUTED", out)


if __name__ == "__main__":
    unittest.main()
