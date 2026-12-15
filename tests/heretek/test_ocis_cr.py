#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #760 (ownCloud Infinite Scale).

1. ct/ocis.sh APP="ownCloud Infinite Scale": core derives NSAPP by
   lowercasing APP and removing spaces, so the default install sought
   install/owncloudinfinitescale-install.sh while the PR adds
   install/ocis-install.sh. NSAPP/var_install must be pinned to "ocis"
   after variables() (albyhub/keto pattern).
2. A failed post-update start left ocis stopped forever: the updater
   recorded the new version before starting, so the next run's release
   check reported "no update" and skipped its `systemctl start`. The ct
   script must recover (start the service) on the no-update path when
   the service is down, and ocis-update must write version markers only
   after a successful start.
3. LAN instructions named only PROXY_HTTP_ADDR; changing only the bind
   leaves OCIS_URL=https://localhost:9200 as the OIDC issuer. Completion
   output must name both settings.
4. The updater renamed over /opt/ocis/ocis and its EXIT trap merely
   restarted the service with the NEW binary on failure, contradicting
   the documented previous-binary guarantee. The previous binary (and
   version markers) must be preserved until startup succeeds and
   restored on failure; the frontend note must scope the guarantee to
   pre-swap failures / restored-on-startup-failure.
5. The readiness probe hit a fixed https://127.0.0.1:9200/ endpoint; a
   configured LAN bind or non-default port never answers there. The probe
   must be derived from ocis_bind (wildcard -> loopback, port preserved).
6. install/ocis-install.sh also gained the Heretek installer bootstrap
   header (COMMUNITY_SCRIPTS_URL before the guest source line).
7. The EXIT-trap restore copied the previous binary over the live
   path: copying over a running candidate fails with ETXTBSY (and the
   failure was suppressed), leaving the candidate running beside
   restored old markers while cleanup deleted the backup. Restore now
   stops the candidate, installs the previous binary via a staged
   rename, restarts it only if it was active before the update, and
   retains the backup when restoration fails.
8. Existing version-marker backups suppressed copy failures (`|| true`):
   a missing backup made rollback treat the marker as never-existing
   and delete the installed one. Marker backups now abort the update
   before the swap when a copy fails.
9. The unit is Type=simple, so `systemctl start` succeeding does not
   prove `ocis server` initialized: a candidate that exits during
   startup was accepted, markers written, backup deleted. A bounded
   readiness probe of the configured bind now gates committing the
   markers; failure restores the previous release.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "ocis.sh"
INSTALL_PATH = REPO_ROOT / "install" / "ocis-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "ocis.json"


def extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start)
    return text[start:end]


def extract_helper(text: str) -> str:
    start = text.index(">/usr/local/bin/ocis-update\n") + len(
        ">/usr/local/bin/ocis-update\n"
    )
    end = text.index("\nEOF\nchmod +x /usr/local/bin/ocis-update", start)
    return text[start:end] + "\n"


class OcisCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.update = extract_update_script(cls.ct)
        cls.helper = extract_helper(cls.install)

    def test_nsapp_pinned_after_variables(self):
        variables_at = self.ct.index("\nvariables\n")
        nsapp_at = self.ct.index('NSAPP="ocis"', variables_at)
        self.assertIn('var_install="${NSAPP}-install"', self.ct[nsapp_at:])
        self.assertTrue((REPO_ROOT / "install" / "ocis-install.sh").exists())

    def test_no_update_path_recovers_stopped_service(self):
        self.assertIn("update_rc", self.update)
        # rc=1 (no update) with the service down must attempt a start.
        self.assertIn("is-active --quiet ocis", self.update)
        self.assertIn("No update available; starting", self.update)
        # Non-0/non-1 release-check failures propagate, not exit 0.
        self.assertIn('exit "${update_rc}"', self.update)

    def test_completion_output_names_ocis_url(self):
        tail = self.ct[self.ct.index('msg_ok "Completed Successfully!') :]
        self.assertIn("OCIS_URL=https://<lan-address>:9200", tail)
        self.assertIn("PROXY_HTTP_ADDR=<lan-address>:9200", tail)

    def test_helper_preserves_previous_binary_until_startup(self):
        # Backup is taken before the swap rename.
        backup_at = self.helper.index(
            "failed to preserve installed ownCloud Infinite Scale binary"
        )
        swap_at = self.helper.index("mv -f /opt/ocis/ocis.new /opt/ocis/ocis")
        self.assertLess(backup_at, swap_at)
        # Failure path restores the previous binary from the backup.
        self.assertIn("restoring previous ownCloud Infinite Scale binary", self.helper)
        # Restoration must not copy over the live (possibly running)
        # candidate: stop it, stage the backup, rename into place.
        self.assertNotIn('cp -a "${previous_dir}/ocis" /opt/ocis/ocis', self.helper)
        restore_at = self.helper.index(
            "restoring previous ownCloud Infinite Scale binary"
        )
        stop_at = self.helper.index("systemctl stop ocis", restore_at)
        stage_at = self.helper.index(
            'cp -a "${previous_dir}/ocis" "${staged_restore}"', restore_at
        )
        rename_at = self.helper.index(
            'mv -f "${staged_restore}" /opt/ocis/ocis', restore_at
        )
        self.assertLess(stop_at, stage_at)
        self.assertLess(stage_at, rename_at)
        # A failed restoration retains the backup instead of deleting it.
        self.assertIn("backup retained at ${previous_dir}", self.helper)
        # Version markers are written only after the successful start.
        start_at = self.helper.index("if ! systemctl start ocis; then")
        marker_at = self.helper.index('echo "${version}" >/opt/ocis/VERSION')
        self.assertLess(start_at, marker_at)
        # The old trap merely restarted the (new) binary.
        self.assertNotIn("restart_stopped_service", self.helper)

    def test_helper_header_and_installer_bootstrap(self):
        self.assertTrue(
            self.helper.startswith("#!/usr/bin/env bash"),
            "ocis-update helper must start with its shebang",
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)

    def test_readiness_probe_derived_from_configured_bind(self):
        self.assertNotIn("https://127.0.0.1:9200/", self.install)
        self.assertIn("ocis_bind", self.install)
        self.assertIn("ocis_probe_url", self.install)
        # Wildcard binds map to loopback for the probe.
        self.assertIn("0.0.0.0", self.install)

    def test_json_scopes_previous_binary_guarantee(self):
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn(
            "download/verification failures leave the running binary untouched", notes
        )
        self.assertIn("startup failure restores the previous binary", notes)
        self.assertNotIn("a failed update leaves the previous binary serving", notes)

    def test_marker_backups_fail_closed(self):
        # Each existing marker's backup must abort before the swap if
        # the copy fails; suppressed failures would make rollback
        # delete the installed marker.
        for snippet in (
            'cp -a /opt/ocis/VERSION "${previous_dir}/VERSION" || {',
            'cp -a "${HOME:-/root}/.ocis" "${previous_dir}/.ocis" || {',
            'cp -a "${HOME:-/root}/.ocis.release" "${previous_dir}/.ocis.release" || {',
        ):
            self.assertIn(snippet, self.helper)
        self.assertNotIn('"${previous_dir}/VERSION" || true', self.helper)
        self.assertNotIn('"${previous_dir}/.ocis" || true', self.helper)

    def test_readiness_gate_before_markers(self):
        start_at = self.helper.index("if ! systemctl start ocis; then")
        ready_at = self.helper.index("did not become ready at", start_at)
        marker_at = self.helper.index('echo "${version}" >/opt/ocis/VERSION')
        self.assertLess(start_at, ready_at)
        self.assertLess(ready_at, marker_at)
        # The probe is derived from the configured bind, not fixed.
        self.assertIn("PROXY_HTTP_ADDR", self.helper[start_at:ready_at])

    def _run_update_segment(self, **kw):
        """Run the production post-download segment (backup, swap,
        start, readiness, markers) against retargeted temp paths
        with fake systemctl/curl/sleep. Returns a snapshot dict."""
        curl_rc = kw.get("curl_rc", 0)
        start_rc = kw.get("start_rc", 0)
        fail_version_backup = kw.get("fail_version_backup", False)
        block_home_marker = kw.get("block_home_marker", False)
        seg_start = self.helper.index("service_stopped=0")
        end_line = 'echo "Installed ownCloud Infinite Scale ${tag} (${arch})"'
        seg_end = self.helper.index(end_line, seg_start) + len(end_line)
        segment = self.helper[seg_start:seg_end]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            opt = root / "opt" / "ocis"
            opt.mkdir(parents=True)
            (opt / "ocis").write_text("old-binary\n", encoding="utf-8")
            (opt / "VERSION").write_text("8.2.4\n", encoding="utf-8")
            home = root / "home"
            home.mkdir()
            (home / ".ocis").write_text("8.2.4\n", encoding="utf-8")
            if block_home_marker:
                (home / ".ocis").unlink()
                (home / ".ocis").mkdir()
            stage = root / "stage"
            stage.mkdir()
            (stage / "ocis-new").write_text("new-binary\n", encoding="utf-8")
            etc_ocis = root / "etc" / "ocis"
            etc_ocis.mkdir(parents=True)
            # Wildcard bind exercises the wildcard -> loopback probe.
            (etc_ocis / "ocis.env").write_text(
                kw.get("env_bind", "PROXY_HTTP_ADDR=0.0.0.0:9200\n"),
                encoding="utf-8",
            )
            tmpbase = root / "tmpbase"
            tmpbase.mkdir()
            bindir = root / "bin"
            bindir.mkdir()
            fakes = {
                "systemctl": (
                    "#!/usr/bin/env bash\n"
                    'echo "systemctl $*" >>"$FAKE_LOG"\n'
                    'case "$*" in\n'
                    "  *is-active*) exit 0 ;;\n"
                    '  *stop*) rm -f "$FAKE_RUNNING"; exit 0 ;;\n'
                    '  *start*) [[ "${FAKE_START_RC:-0}" != "0" ]] && exit 1;'
                    ' cat "$FAKE_BIN" >"$FAKE_RUNNING" 2>/dev/null || : >"$FAKE_RUNNING";'
                    " exit 0 ;;\n"
                    "  *) exit 0 ;;\n"
                    "esac\n"
                ),
                "curl": (
                    "#!/usr/bin/env bash\n"
                    'echo "curl $*" >>"$FAKE_CURL_LOG"\n'
                    'exit "${FAKE_CURL_RC:-0}"\n'
                ),
                "sleep": "#!/usr/bin/env bash\nexit 0\n",
            }
            if fail_version_backup:
                real_cp = shutil.which("cp")
                self.assertTrue(real_cp, "cp not found")
                fakes["cp"] = (
                    "#!/usr/bin/env bash\n"
                    'for a in "$@"; do case "$a" in */VERSION) '
                    'echo "cp: injected VERSION failure" >&2; exit 1;; esac; done\n'
                    f'exec "{real_cp}" "$@"\n'
                )
            for name, body in fakes.items():
                p = bindir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)
            segment = segment.replace("/opt/ocis", str(opt))
            segment = segment.replace("/etc/ocis", str(etc_ocis))
            harness = (
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'asset="ocis-new"\ntag="v9.9.9"\nversion="9.9.9"\narch="amd64"\n'
                f'tmpdir="{stage}"\n' + segment + "\n"
            )
            script = root / "segment.sh"
            script.write_text(harness, encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["HOME"] = str(home)
            env["TMPDIR"] = str(tmpbase)
            env["FAKE_LOG"] = str(root / "systemctl.log")
            env["FAKE_CURL_LOG"] = str(root / "curl.log")
            env["FAKE_RUNNING"] = str(root / "running")
            env["FAKE_BIN"] = str(opt / "ocis")
            env["FAKE_CURL_RC"] = str(curl_rc)
            env["FAKE_START_RC"] = str(start_rc)
            r = subprocess.run(
                ["bash", str(script)],
                capture_output=True,
                text=True,
                timeout=60,
                env=env,
            )

            def read(p):
                return p.read_text(encoding="utf-8") if p.exists() else "<missing>"

            return {
                "rc": r.returncode,
                "binary": read(opt / "ocis"),
                "version_file": read(opt / "VERSION"),
                "running": read(root / "running"),
                "syslog": read(root / "systemctl.log"),
                "curl_log": read(root / "curl.log"),
                "output": r.stdout + r.stderr,
            }

    def _assert_restore_order(self, syslog: str) -> None:
        lines = syslog.splitlines()
        starts = [i for i, l in enumerate(lines) if l.endswith("start ocis")]
        stops = [i for i, l in enumerate(lines) if l.endswith("stop ocis")]
        self.assertTrue(starts and stops, syslog)
        # Candidate start, then stop (before restore), then restart.
        self.assertLess(min(starts), max(stops), syslog)
        self.assertLess(max(stops), max(starts), syslog)

    def test_readiness_failure_restores_previous_binary(self):
        snap = self._run_update_segment(curl_rc=1)
        self.assertNotEqual(snap["rc"], 0, snap["output"])
        self.assertEqual(snap["binary"], "old-binary\n", snap["output"])
        self.assertEqual(snap["version_file"], "8.2.4\n", snap["output"])
        # The restored previous release is the one left running.
        self.assertEqual(snap["running"], "old-binary\n", snap["output"])
        self._assert_restore_order(snap["syslog"])
        # Probe derived from configured wildcard bind -> loopback.
        self.assertIn("https://127.0.0.1:9200/", snap["curl_log"])

    def test_marker_write_failure_restores_previous_and_restarts_it(self):
        snap = self._run_update_segment(block_home_marker=True)
        self.assertNotEqual(snap["rc"], 0, snap["output"])
        self.assertEqual(snap["binary"], "old-binary\n", snap["output"])
        self.assertEqual(snap["version_file"], "8.2.4\n", snap["output"])
        # Candidate was stopped and the restored release started;
        # pre-fix the trap left the candidate running (stamp new).
        self.assertEqual(snap["running"], "old-binary\n", snap["output"])
        self._assert_restore_order(snap["syslog"])

    def test_marker_backup_failure_aborts_before_swap(self):
        snap = self._run_update_segment(fail_version_backup=True)
        self.assertNotEqual(snap["rc"], 0, snap["output"])
        self.assertEqual(snap["binary"], "old-binary\n", snap["output"])
        self.assertEqual(snap["version_file"], "8.2.4\n", snap["output"])
        self.assertNotIn("Installed ownCloud Infinite Scale", snap["output"])
        self.assertEqual(snap["running"], "old-binary\n", snap["output"])

    def test_quoted_listener_value_is_probed_without_quotes(self):
        # systemd strips surrounding quotes from EnvironmentFile values
        # when loading ocis.env, so a quoted PROXY_HTTP_ADDR is valid
        # config; the readiness probe must drop the quote characters
        # instead of building a URL curl rejects (which would exhaust
        # the retries and roll back a healthy update).
        for quoted in ('"127.0.0.1:9300"', "'127.0.0.1:9300'"):
            with self.subTest(quoted=quoted):
                snap = self._run_update_segment(env_bind=f"PROXY_HTTP_ADDR={quoted}\n")
                self.assertEqual(snap["rc"], 0, snap["output"])
                self.assertIn("https://127.0.0.1:9300/", snap["curl_log"])
                self.assertNotIn('"127.0.0.1', snap["curl_log"])
                self.assertNotIn("'127.0.0.1", snap["curl_log"])

    def test_successful_update_commits_new_binary(self):
        snap = self._run_update_segment()
        self.assertEqual(snap["rc"], 0, snap["output"])
        self.assertEqual(snap["binary"], "new-binary\n", snap["output"])
        self.assertEqual(snap["version_file"], "9.9.9\n", snap["output"])
        self.assertEqual(snap["running"], "new-binary\n", snap["output"])

    def test_scripts_are_syntactically_valid(self):
        for p in (CT_PATH, INSTALL_PATH):
            r = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{p}: {r.stderr}")
        # The extracted helper must parse too.
        import tempfile, os

        with tempfile.TemporaryDirectory() as td:
            h = Path(td) / "ocis-update"
            h.write_text(self.helper, encoding="utf-8")
            r = subprocess.run(["bash", "-n", str(h)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
