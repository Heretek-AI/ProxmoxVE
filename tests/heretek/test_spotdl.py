#!/usr/bin/env python3
"""Unit tests for the spotDL CT/install scripts and catalog entry.

Covers the behaviors behind the PR #680 CodeRabbit minor threads:

* ``update_script()`` records the new version in ``/opt/spotdl/VERSION``
  only after Deno refresh and a successful ``systemctl start``; a failed
  start leaves the old marker so the next update retries instead of
  exiting via the version-equality check with the service stopped.
* The installer generates the default spotDL config non-interactively.
  Upstream 4.6.0 has no ``--force`` for ``--generate-config``: its entry
  point auto-creates the config on any run and ``--generate-config`` then
  prompts via ``input()``, so the installer pre-seeds via ``--version``
  (verified live against the pinned 4.6.0 binary) instead.
* Neither script leaves ``--download-deno`` waiting on ``input()`` when
  Deno is already installed (upstream prompts in that case too).
* The CT footer and catalog CLI examples pass an explicit absolute
  ``--output`` template so downloads land in ``/opt/spotdl/downloads``
  regardless of the caller's working directory.
* The catalog ``os`` value is ``Debian``.
* Round 3 (priv-esc): the installer gave the ``spotdl`` service account
  ownership of ``/opt/spotdl`` itself, so the service could replace the
  binary/VERSION that the root updater then executed (via the
  ``spotdl --version`` fallback) before checksum verification. The
  install tree is now root-owned (0755; only data subdirectories are
  service-writable), ``ReadWritePaths`` is limited to those subdirs,
  and the updater never executes the installed binary as root.
* Round 3 follow-up: the ownership lock originally ran only on the
  update path, after the version-equality exit, so a legacy install
  already at the latest release stayed service-writable forever. The
  lock now runs on the no-update path too, and refuses to follow
  service-created symlinks (a legacy ``downloads`` -> ``/etc`` link
  would otherwise hand the target to the service account via chown).

``update_script()`` is exercised behaviorally: the function is extracted
from ``ct/spotdl.sh``, its ``/opt/spotdl`` prefix is pointed at a temp
root, and ``curl``/``systemctl``/``runuser`` are stubbed on ``PATH``.
Requires: bash, jq, sha256sum, install (coreutils).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "spotdl.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "spotdl-install.sh"
CATALOG_PATH = REPO_ROOT / "frontend" / "public" / "json" / "spotdl.json"

TOOLS = ("bash", "jq", "sha256sum", "install")
FAKE_BINARY = b"fake spotdl 9.9.9 binary\n"
OUTPUT_TEMPLATE = "/opt/spotdl/downloads/{artists} - {title}.{output-ext}"


def _have_tools() -> bool:
    return all(shutil.which(t) is not None for t in TOOLS)


def _code_lines(text: str) -> list[str]:
    return [line for line in text.splitlines() if not line.lstrip().startswith("#")]


def _extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


class SpotdlUpdateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not _have_tools():
            raise unittest.SkipTest(
                f"requires tools: {TOOLS} plus curl/systemctl/runuser stubs;"
                " missing: " + ", ".join(t for t in TOOLS if shutil.which(t) is None)
            )

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="spotdl-test-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.root = self.tmp / "opt" / "spotdl"
        self.root.mkdir(parents=True)
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        (self.tmp / "tmp").mkdir()
        self.log = self.tmp / "calls.log"
        self.log.write_text("", encoding="utf-8")
        (self.root / "spotdl").write_bytes(b"old spotdl\n")
        (self.root / "spotdl").chmod(0o755)
        (self.root / "VERSION").write_text("4.6.0\n", encoding="utf-8")
        self._write_stubs()
        self._write_harness()

    def _write_stub(self, name: str, body: str) -> None:
        path = self.bin_dir / name
        path.write_text(body, encoding="utf-8")
        path.chmod(0o755)

    def _write_stubs(self) -> None:
        digest = hashlib.sha256(FAKE_BINARY).hexdigest()
        self._write_stub(
            "curl",
            "#!/usr/bin/env bash\n"
            'printf \'curl %s\\n\' "$*" >>"$MOCK_LOG"\n'
            "out='' url='' code_want=''\nprev=''\n"
            'for a in "$@"; do\n'
            '  if [[ "$prev" == \'-o\' ]]; then out="$a"; fi\n'
            "  if [[ \"$a\" == '-w' ]]; then code_want=1; fi\n"
            '  case "$a" in https://*) url="$a" ;; esac\n'
            '  prev="$a"\n'
            "done\n"
            # Readiness probe (curl -w %{http_code}): emit the mocked
            # status code instead of a body.
            "if [[ \"$code_want\" == '1' ]]; then\n"
            "  printf '%s' \"${MOCK_HTTP_CODE:-200}\"\n"
            '  exit "${MOCK_CURL_EXIT:-0}"\n'
            "fi\n"
            "if [[ \"$url\" == *'api.github.com'* ]]; then\n"
            '  printf \'{"tag_name":"v9.9.9","assets":'
            '[{"name":"spotdl-9.9.9-linux","digest":"sha256:' + digest + "\"}]}\\n'\n"
            'elif [[ -n "$out" ]]; then\n'
            "  printf 'fake spotdl 9.9.9 binary\\n' >\"$out\"\n"
            "fi\n"
            "exit 0\n",
        )
        self._write_stub(
            "systemctl",
            "#!/usr/bin/env bash\n"
            'printf \'systemctl %s\\n\' "$*" >>"$MOCK_LOG"\n'
            "if [[ \"${1:-}\" == 'start' && \"${MOCK_FAIL_START:-0}\" == '1' ]];"
            " then exit 1; fi\n"
            "if [[ \"${1:-}\" == 'is-active' && \"${MOCK_INACTIVE:-0}\" == '1' ]];"
            " then exit 3; fi\n"
            "exit 0\n",
        )
        self._write_stub(
            "chown",
            "#!/usr/bin/env bash\n"
            'printf \'chown %s\\n\' "$*" >>"$MOCK_LOG"\n'
            "if [[ \"${1:-}\" == 'root:root' && \"${MOCK_FAIL_CHOWN_ROOT:-0}\" == '1' ]];"
            " then exit 1; fi\n"
            "exit 0\n",
        )
        self._write_stub(
            "runuser",
            "#!/usr/bin/env bash\n"
            'printf \'runuser %s\\n\' "$*" >>"$MOCK_LOG"\n'
            "cat >/dev/null || true\n"
            'exit "${MOCK_DENO_EXIT:-0}"\n',
        )
        # The ownership lock asks stat for the numeric owner. Default to
        # root-owned (0) so a normal temp tree is "repaired"; tests can
        # force a non-root parent via MOCK_STAT_UID.
        self._write_stub(
            "stat",
            "#!/usr/bin/env bash\n"
            'printf \'stat %s\\n\' "$*" >>"$MOCK_LOG"\n'
            'echo "${MOCK_STAT_UID:-0}"\n',
        )

    def _write_harness(self) -> None:
        function = _extract_update_script(CT_SCRIPT.read_text(encoding="utf-8"))
        function = function.replace("/opt/spotdl", str(self.root))
        harness = self.tmp / "harness.sh"
        harness.write_text(
            "#!/usr/bin/env bash\n"
            "APP='spotDL'\n"
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
            "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
            "msg_warn() { printf 'WARN %s\\n' \"$*\"; }\n"
            "msg_error() { printf 'ERROR %s\\n' \"$*\"; }\n"
            + function
            + "update_script\n",
            encoding="utf-8",
        )
        self.harness = harness

    def run_update(
        self,
        *,
        fail_start: bool = False,
        deno_exit: int = 0,
        stat_uid: str = "0",
        http_code: str = "200",
        curl_exit: str = "0",
        fail_chown_root: bool = False,
        ready_timeout: str = "10",
        inactive: bool = False,
    ):
        self.log.write_text("", encoding="utf-8")
        env = dict(os.environ)
        env.update(
            {
                "PATH": f"{self.bin_dir}:/usr/bin:/bin",
                "MOCK_LOG": str(self.log),
                "MOCK_FAIL_START": "1" if fail_start else "0",
                "MOCK_DENO_EXIT": str(deno_exit),
                "MOCK_STAT_UID": stat_uid,
                "MOCK_HTTP_CODE": http_code,
                "MOCK_CURL_EXIT": curl_exit,
                "MOCK_FAIL_CHOWN_ROOT": "1" if fail_chown_root else "0",
                "MOCK_INACTIVE": "1" if inactive else "0",
                "SPOTDL_UPDATE_READY_TIMEOUT": ready_timeout,
                "SPOTDL_UPDATE_READY_SLEEP": "0",
                "SPOTDL_UPDATE_READY_CURL_TIMEOUT": "2",
                "TMPDIR": str(self.tmp / "tmp"),
            }
        )
        return subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            env=env,
            stdin=subprocess.DEVNULL,
            timeout=60,
        )

    def calls(self) -> list[str]:
        return [
            line
            for line in self.log.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]

    def version_marker(self) -> str:
        return (self.root / "VERSION").read_text(encoding="utf-8").strip()

    def test_update_success_writes_version_after_deno_and_start(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.version_marker(), "9.9.9")
        calls = self.calls()
        stop = next(i for i, c in enumerate(calls) if c.startswith("systemctl stop"))
        deno = next(i for i, c in enumerate(calls) if "--download-deno" in c)
        start = next(i for i, c in enumerate(calls) if c.startswith("systemctl start"))
        self.assertLess(stop, deno)
        self.assertLess(deno, start)

    def test_failed_start_leaves_version_marker_unchanged(self):
        result = self.run_update(fail_start=True)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.version_marker(), "4.6.0")

    def test_deno_failure_is_tolerated_and_update_completes(self):
        result = self.run_update(deno_exit=1)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("WARN", result.stdout)
        self.assertEqual(self.version_marker(), "9.9.9")

    def test_missing_version_marker_updates_without_executing_binary(self):
        # No marker must mean "unknown -> update", never a root exec of
        # the installed binary before checksum verification.
        (self.root / "VERSION").unlink()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.version_marker(), "9.9.9")
        for call in self.calls():
            self.assertNotIn("--version", call)

    def test_install_tree_locked_to_root_before_new_binary_runs(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls()
        lock = next(i for i, c in enumerate(calls) if c.startswith("chown root:root"))
        deno = next(i for i, c in enumerate(calls) if "--download-deno" in c)
        self.assertLess(lock, deno)
        self.assertTrue(
            any(c.startswith("chown root:root") and "VERSION" in c for c in calls)
        )

    def _set_already_latest(self) -> None:
        (self.root / "VERSION").write_text("9.9.9\n", encoding="utf-8")

    def test_no_update_path_still_locks_install_tree_to_root(self):
        # Regression: the lock used to run only after the version check,
        # so a legacy install already at LATEST stayed service-writable
        # and the service could swap the binary a root shell would run.
        # Start from 0o700 (not the fixture's umask-022 default 0o755)
        # so the assertion below proves the updater's chmod, not the
        # fixture's birth mode.
        self.root.chmod(0o700)
        self._set_already_latest()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("No update required", result.stdout)
        calls = self.calls()
        self.assertTrue(any(c == f"chown root:root {self.root}" for c in calls), calls)
        # Parent lock alone is not enough: the binary and VERSION the
        # service may already own must be locked to root as well.
        self.assertTrue(
            any(c == f"chown root:root {self.root}/spotdl" for c in calls), calls
        )
        self.assertTrue(
            any(c == f"chown root:root {self.root}/VERSION" for c in calls), calls
        )
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o755)
        # The no-update path must not stop/start the service.
        self.assertFalse(any(c.startswith("systemctl") for c in calls), calls)

    def test_symlinked_data_dir_is_rejected_not_chowned(self):
        # Regression: on a legacy layout the service could replace
        # downloads with a symlink to /etc; mkdir/chown would follow it
        # and hand the target to the service account.
        self._set_already_latest()
        victim = self.tmp / "victim"
        victim.mkdir()
        os.symlink(victim, self.root / "downloads")
        result = self.run_update()
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("is a symlink", out)
        calls = self.calls()
        self.assertFalse(
            any("spotdl:spotdl" in c and "downloads" in c for c in calls),
            f"must not chown through the symlink: {calls}",
        )
        # The link target must remain a plain, untouched directory.
        self.assertTrue(victim.is_dir())
        self.assertFalse(list(victim.iterdir()))

    def test_symlinked_config_parent_is_rejected(self):
        self._set_already_latest()
        victim = self.tmp / "victim2"
        victim.mkdir()
        os.symlink(victim, self.root / ".config")
        result = self.run_update()
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("is a symlink", out)
        self.assertFalse(any("spotdl:spotdl" in c for c in self.calls()), self.calls())

    def test_symlinked_binary_is_rejected_not_chowned(self):
        # Regression: chown root:root follows a symlink, so a legacy
        # service-planted /opt/spotdl/spotdl -> <attacker executable>
        # would survive the lock and still run as root from a root
        # shell. The lock must refuse it instead of chowning through.
        self._set_already_latest()
        victim = self.tmp / "victim-bin"
        victim.write_bytes(b"attacker binary\n")
        victim.chmod(0o755)
        (self.root / "spotdl").unlink()
        os.symlink(victim, self.root / "spotdl")
        result = self.run_update()
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("/spotdl is a symlink", out)
        self.assertFalse(
            any(c == f"chown root:root {self.root}/spotdl" for c in self.calls()),
            f"must not chown through the binary symlink: {self.calls()}",
        )
        self.assertEqual(victim.read_bytes(), b"attacker binary\n")

    def test_symlinked_version_is_rejected_not_chowned(self):
        # Regression: writing VERSION (and chowning it) follows a
        # symlink, so a planted VERSION -> <file> would let the root
        # updater truncate/write the target. Refuse it like the other
        # service-created links.
        victim = self.tmp / "victim-version"
        victim.write_text("9.9.9\n", encoding="utf-8")
        (self.root / "VERSION").unlink()
        os.symlink(victim, self.root / "VERSION")
        result = self.run_update()
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("VERSION is a symlink", out)
        self.assertFalse(
            any(c == f"chown root:root {self.root}/VERSION" for c in self.calls()),
            f"must not chown through the VERSION symlink: {self.calls()}",
        )
        self.assertEqual(victim.read_text(encoding="utf-8"), "9.9.9\n")

    def test_layout_rejection_on_update_path_leaves_service_running(self):
        # Regression (PR #680): the layout checks used to run only
        # AFTER `systemctl stop`, so a non-root .config aborted the
        # update with the working service stopped (and the shared
        # exit handler never restarts it). The read-only checks now
        # run before the stop; a rejection must not stop the service.
        (self.root / ".config").mkdir()
        result = self.run_update(stat_uid="1000")
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("is not root-owned", out)
        calls = self.calls()
        self.assertFalse(
            any(c.startswith("systemctl") for c in calls),
            f"service must not be stopped/started on layout rejection: {calls}",
        )

    def test_lock_mutation_failure_after_stop_restarts_service(self):
        # Regression (PR #680): a failure inside the lock's mutation
        # phase (here chown root) after the service was stopped must
        # restart it via the EXIT trap, not leave it stopped. The old
        # binary is still installed at this point, so the restart
        # restores the previous service.
        result = self.run_update(fail_chown_root=True)
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertEqual(self.version_marker(), "4.6.0")
        calls = self.calls()
        stop = next(i for i, c in enumerate(calls) if c.startswith("systemctl stop"))
        # The trap's restart is the last systemctl start (after the
        # failed chown); the update itself must not reach Deno/start.
        self.assertFalse(any("--download-deno" in c for c in calls), calls)
        starts = [i for i, c in enumerate(calls) if c.startswith("systemctl start")]
        self.assertTrue(starts, calls)
        self.assertLess(stop, starts[-1])

    def test_unready_service_leaves_version_marker_unchanged(self):
        # Regression (PR #680): Type=simple start success (fork) does
        # not prove the web service is up. If the HTTPS endpoint never
        # answers (e.g. downloads dir lacks search permission), the
        # updater must not write VERSION — the next run must retry
        # instead of exiting as "already at latest" with a dead service.
        result = self.run_update(http_code="000", curl_exit="7", ready_timeout="3")
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("did not become ready", out)
        self.assertEqual(self.version_marker(), "4.6.0")
        # The EXIT trap restarted the (new-binary) service for the
        # operator to inspect instead of leaving it stopped.
        calls = self.calls()
        self.assertGreaterEqual(
            sum(1 for c in calls if c.startswith("systemctl start")), 2, calls
        )

    def test_inactive_service_with_http_200_is_not_ready(self):
        # Regression (PR #680 round 3): another process answering on
        # 8800 while spotDL failed to bind must not satisfy readiness.
        # HTTP 200 counts only while `systemctl is-active spotdl`
        # succeeds; an inactive service fails fast (3 polls) and
        # VERSION stays unchanged so the next run retries.
        result = self.run_update(http_code="200", inactive=True, ready_timeout="10")
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("did not become ready", out)
        self.assertEqual(self.version_marker(), "4.6.0")

    def test_non_root_owned_parent_is_rejected(self):
        self._set_already_latest()
        (self.root / ".config").mkdir()
        result = self.run_update(stat_uid="1000")
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, out)
        self.assertIn("is not root-owned", out)
        self.assertFalse(any("spotdl:spotdl" in c for c in self.calls()), self.calls())


class SpotdlOwnershipTests(unittest.TestCase):
    """Round-3 priv-esc regression: the service account must not own
    /opt/spotdl, the binary, or VERSION (the root updater executes and
    trusts them)."""

    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")

    def test_no_service_ownership_of_install_tree_itself(self):
        for text in (self.install, self.ct):
            self.assertNotIn("chown -R spotdl:spotdl /opt/spotdl", text)
            for line in _code_lines(text):
                if "chown" in line and "spotdl:spotdl" in line:
                    tokens = line.replace("\\", " ").split()
                    self.assertNotIn("/opt/spotdl", tokens, line)

    def test_install_tree_and_marker_root_owned(self):
        self.assertIn("chown root:root /opt/spotdl\n", self.install)
        self.assertIn("chmod 0755 /opt/spotdl", self.install)
        self.assertIn("chown root:root /opt/spotdl/VERSION", self.install)
        self.assertIn("chown root:root /opt/spotdl/VERSION", self.ct)
        self.assertIn("chown root:root /opt/spotdl || {", self.ct)
        # The lock helper must run on the no-update path too, not only
        # after a version change.
        self.assertIn(
            'spotdl_lock_install_tree\n    msg_ok "No update required', self.ct
        )

    def test_only_tls_key_is_service_owned(self):
        self.assertIn("chown spotdl:spotdl /opt/spotdl/tls/key.pem", self.install)
        self.assertNotIn("chown -R spotdl:spotdl /opt/spotdl/tls", self.install)

    def test_readwritepaths_limited_to_data_subdirs(self):
        paths = re.search(r"(?m)^ReadWritePaths=(.*)$", self.install).group(1).split()
        self.assertNotIn("/opt/spotdl", paths)
        self.assertEqual(
            set(paths),
            {
                "/opt/spotdl/downloads",
                "/opt/spotdl/.config/spotdl",
                "/opt/spotdl/.cache",
                "/opt/spotdl/.deno",
            },
        )

    def test_updater_never_executes_installed_binary_as_root(self):
        # Pre-fix fallback: `/opt/spotdl/spotdl --version` as root,
        # before any checksum verification of the new release.
        self.assertNotIn("/opt/spotdl/spotdl --version", self.ct)
        self.assertIn("|| echo unknown", self.ct)

    def test_checksum_verified_before_binary_replaced(self):
        verify_at = self.ct.index("sha256sum -c")
        replace_at = self.ct.index("mv /opt/spotdl/spotdl.new /opt/spotdl/spotdl")
        self.assertLess(verify_at, replace_at)


class SpotdlInstallerTests(unittest.TestCase):
    def test_install_config_preseed_is_non_interactive(self):
        code = _code_lines(INSTALL_SCRIPT.read_text(encoding="utf-8"))
        joined = "\n".join(code)
        # No bare --generate-config invocation: upstream 4.6.0 prompts via
        # input() after auto-creating the config, hanging the installer.
        self.assertNotIn("--generate-config", joined)
        # Pre-seed as the spotdl user via --version (auto-creates the default
        # config), stdin closed, then verify the file exists.
        self.assertIn(
            "runuser -u spotdl -- env HOME=/opt/spotdl "
            "/opt/spotdl/spotdl --version </dev/null",
            joined,
        )
        self.assertIn("/opt/spotdl/.config/spotdl/config.json", joined)

    def test_deno_refresh_never_waits_on_stdin(self):
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            for line in _code_lines(path.read_text(encoding="utf-8")):
                is_deno_command = "| runuser" in line or line.lstrip().startswith(
                    "runuser"
                )
                if "--download-deno" in line and is_deno_command:
                    self.assertTrue(
                        "printf" in line or "</dev/null" in line,
                        f"{path.name}: --download-deno must not read the "
                        f"install/update stdin (upstream prompts via input() "
                        f"when Deno already exists): {line.strip()}",
                    )


class SpotdlDocsTests(unittest.TestCase):
    def test_ct_footer_cli_example_sets_output_dir(self):
        text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertIn(f"spotdl download --output '{OUTPUT_TEMPLATE}'", text)

    def test_catalog_os_and_cli_example(self):
        data = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        notes = " ".join(note["text"] for note in data.get("notes", []))
        self.assertIn(f"spotdl download --output '{OUTPUT_TEMPLATE}'", notes)


if __name__ == "__main__":
    unittest.main()
