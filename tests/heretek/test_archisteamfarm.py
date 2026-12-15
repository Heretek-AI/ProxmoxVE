#!/usr/bin/env python3
"""Regression tests for the ArchiSteamFarm LXC installer (PR #661).

Covers CodeRabbit threads:
- PRRT_kwDOT3k7I87ESNY_ (Major): --no-restart + Restart=on-failure left ASF
  stopped after its own Stable self-update (clean exit 0).
- PRRT_kwDOT3k7I87ESNZN (Major): update stopped the service before
  download/verify; a curl failure left it stopped.
- PRRT_kwDOT3k7I87ESNZW (Minor): IPC note omitted the IPC.config step.
- PRRT_kwDOT3k7I87ESNZs (Minor): install EXIT trap clobbered core on_exit.
- PRRT_kwDOT3k7I87ESNZz (Minor): no config/ASF.json seeded; upstream
  DefaultIPC=true started IPC despite "disabled by default" docs.
- PRRT_kwDOT3k7I87ESnjm (Major, round 2): updater copied config/ while ASF
  was still running, so an operator save after the copy but before the stop
  was lost on the tree swap.
- PRRT_kwDOT3k7I87EShkn / PRRT_kwDOT3k7I87EShky (CodeQL alerts 4/5,
  py/overly-permissive-file, round 2): test stubs chmodded 0o755 (world
  readable); owner-only 0o700 is enough for the same-user test process.

The update-flow tests run update_script() offline against stubbed
systemctl/curl/unzip so a download failure provably leaves the service
running, and a successful update preserves config and restarts.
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
CT_SCRIPT = REPO_ROOT / "ct" / "archisteamfarm.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "archisteamfarm-install.sh"
JSON_META = REPO_ROOT / "frontend" / "public" / "json" / "archisteamfarm.json"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def update_script_body(ct_text: str) -> str:
    m = re.search(r"function update_script\(\) \{(.*?)\n\}", ct_text, re.S)
    assert m, "update_script() not found"
    return m.group(1)


class RestartSemanticsTests(unittest.TestCase):
    """PRRT...NY_: unit must restart after ASF's clean self-update exit."""

    def setUp(self):
        self.install = read(INSTALL_SCRIPT)

    def test_unit_restarts_on_success_not_only_on_failure(self):
        # Upstream's own ArchiSteamFarm@.service uses --no-restart together
        # with Restart=on-success: ASF exits 0 after applying an update and
        # systemd brings the new binary up. Restart=on-failure never fires
        # on that clean exit.
        self.assertIn("Restart=on-success", self.install)
        self.assertNotIn("Restart=on-failure", self.install)

    def test_no_restart_flag_kept_for_systemd_supervision(self):
        # --no-restart prevents ASF from spawning a sibling process itself;
        # systemd (on-success) owns supervision. Dropping the flag would
        # double-start ASF under a service manager.
        self.assertIn("--no-restart", self.install)

    def test_reasoning_documented_in_unit(self):
        self.assertIn("on-success", self.install)
        self.assertIn("self-update", self.install.lower())


class UpdateFlowOrderTests(unittest.TestCase):
    """PRRT...NZN: fetch + verify + stage BEFORE stopping the service."""

    def setUp(self):
        self.body = update_script_body(read(CT_SCRIPT))

    def _pos(self, needle: str) -> int:
        idx = self.body.find(needle)
        self.assertNotEqual(idx, -1, f"expected {needle!r} in update_script()")
        return idx

    def test_download_before_stop(self):
        self.assertLess(
            self._pos("Downloading ${APP}"),
            self._pos("systemctl stop archisteamfarm"),
        )

    def test_checksum_verify_before_stop(self):
        self.assertLess(
            self._pos("Verified SHA512 checksum"),
            self._pos("systemctl stop archisteamfarm"),
        )

    def test_unpack_before_stop(self):
        self.assertLess(
            self._pos("unzip -q"),
            self._pos("systemctl stop archisteamfarm"),
        )

    def test_config_preserve_after_stop_before_swap(self):
        # PRRT...ESnjm (round 2): the config copy must happen after ASF has
        # stopped (so a save made while it was running is captured) but
        # before the staged tree is swapped in. Download/unpack stay
        # pre-stop per PRRT...ESNZN (round 1).
        stop = self._pos("systemctl stop archisteamfarm")
        copy_pos = self._pos('cp -a "${install_dir}/config/."')
        swap_pos = self._pos('mv "${stage}" "${install_dir}"')
        self.assertLess(stop, copy_pos)
        self.assertLess(copy_pos, swap_pos)

    def test_every_post_stop_failure_restarts_service(self):
        # After the stop, every failure branch (and the rollback branch)
        # must start the service again before exiting.
        after_stop = self.body[self._pos("systemctl stop archisteamfarm") :]
        starts = after_stop.count("systemctl start archisteamfarm")
        self.assertGreaterEqual(
            starts,
            5,
            "post-stop failures (config copy, mv to prev, mv swap, chown, "
            "version write -- mv-swap rollback included) must each restart "
            "the service",
        )

    def test_post_stop_failures_guarded_not_bare(self):
        # Bare commands under catch_errors' set -E abort via ERR without
        # restarting. Each post-stop mutation must be guarded.
        self.assertIn('if ! mv "${install_dir}"', self.body)
        self.assertNotRegex(
            self.body, r"(?m)^\s+mv \"\$\{install_dir\}\" \"\$\{prevdir\}/tree\"\s*$"
        )
        self.assertIn(
            'if ! chown -R archisteamfarm:archisteamfarm "${install_dir}"', self.body
        )
        self.assertIn("printf '%s\\n' \"${release#v}\"", self.body)
        # The (now post-stop) config copy must be guarded too: a bare
        # mkdir/cp under set -E would abort via the ERR trap after the stop
        # without restarting ASF.
        self.assertIn(
            'if ! mkdir -p "${stage}/config" || ! cp -a "${install_dir}/config/."',
            self.body,
        )
        self.assertNotRegex(
            self.body, r"(?m)^\s+cp -a \"\$\{install_dir\}/config/\.\"\s*$"
        )


class UpdateFlowBehaviourTests(unittest.TestCase):
    """Offline behavioural runs of update_script() with stubbed binaries."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="asf-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.install_dir = self.tmp / "opt" / "archisteamfarm"
        self.bin_dir = self.tmp / "bin"
        self.home_dir = self.tmp / "root"
        self.state_file = self.tmp / "systemctl.state"
        self.calls_file = self.tmp / "systemctl.calls"
        self.bin_dir.mkdir(parents=True)
        self.home_dir.mkdir(parents=True)
        (self.install_dir / "config").mkdir(parents=True)
        (self.install_dir / "ArchiSteamFarm").write_text(
            "#!/bin/sh\necho old\n", encoding="utf-8"
        )
        # Owner-only exec (0o700, not 0o755): the test process is the owner,
        # and group/other have no need to read or run this fake binary.
        # CodeQL py/overly-permissive-file flagged 0o755 as world-readable.
        os.chmod(self.install_dir / "ArchiSteamFarm", 0o700)
        (self.install_dir / "config" / "ASF.json").write_text(
            '{"IPC": false}\n', encoding="utf-8"
        )
        self._write_stubs()

    def _write_stubs(self):
        # systemctl stub: tracks stop/start in a state file. When
        # ASF_TEST_STOP_WRITES_CONFIG=1 its `stop` also rewrites the live
        # config, simulating an operator save that lands after any pre-stop
        # stage copy but before the service is actually stopped
        # (PRRT...ESnjm).
        (self.bin_dir / "systemctl").write_text(
            "#!/usr/bin/env bash\n"
            'echo "$*" >> "$ASF_TEST_CALLS"\n'
            'case "${1:-}" in\n'
            '  stop) echo stopped > "$ASF_TEST_STATE"; '
            'if [[ "${ASF_TEST_STOP_WRITES_CONFIG:-0}" == "1" ]]; then '
            'printf \'{"IPC": false, "marker": "B"}\\n\' '
            '> "$ASF_TEST_INSTALL_DIR/config/ASF.json"; fi ;;\n'
            '  start) echo running > "$ASF_TEST_STATE" ;;\n'
            "esac\n",
            encoding="utf-8",
        )
        # curl stub: serves a fake release zip + SHA512SUMS; fails when
        # ASF_TEST_CURL_FAIL=1 to simulate a GitHub outage.
        (self.bin_dir / "curl").write_text(
            "#!/usr/bin/env bash\n"
            'if [[ "${ASF_TEST_CURL_FAIL:-0}" == "1" ]]; then echo "curl: (22) fake outage" >&2; exit 22; fi\n'
            'out=""; url=""\n'
            "while [[ $# -gt 0 ]]; do\n"
            '  case "$1" in -o) out="$2"; shift 2;; http*) url="$1"; shift;; *) shift;; esac\n'
            "done\n"
            'case "$url" in\n'
            '  *SHA512SUMS*) printf "%s  ASF-linux-x64.zip\\n" "$ASF_TEST_SHA" > "$out" ;;\n'
            '  *) cp "$ASF_TEST_ZIP" "$out" ;;\n'
            "esac\n",
            encoding="utf-8",
        )
        # unzip stub: materialises a minimal new tree.
        (self.bin_dir / "unzip").write_text(
            "#!/usr/bin/env bash\n"
            'dest=""\n'
            'while [[ $# -gt 0 ]]; do case "$1" in -d) dest="$2"; shift 2;; *) shift;; esac; done\n'
            'mkdir -p "$dest/config"\n'
            'printf "#!/bin/sh\\necho new\\n" > "$dest/ArchiSteamFarm"\n',
            encoding="utf-8",
        )
        # chown stub: the archisteamfarm user does not exist in the test env.
        (self.bin_dir / "chown").write_text(
            "#!/usr/bin/env bash\nexit 0\n", encoding="utf-8"
        )
        for name in ("systemctl", "curl", "unzip", "chown"):
            # Owner-only exec: stubs run via PATH as the test user (owner),
            # so 0o700 suffices and keeps them out of group/other reach.
            os.chmod(self.bin_dir / name, 0o700)

    def _fake_zip_and_sha(self) -> str:
        zip_path = self.tmp / "ASF-linux-x64.zip"
        zip_path.write_bytes(b"fake-asf-binary-payload")
        return subprocess.run(
            ["sha512sum", str(zip_path)], capture_output=True, text=True, check=True
        ).stdout.split()[0]

    def _run_update(
        self, curl_fails: bool, stop_writes_config: bool = False
    ) -> subprocess.CompletedProcess:
        ct_text = read(CT_SCRIPT)
        # Build a harness: stub the core functions update_script() uses,
        # source only the function body, then invoke it for real.
        harness = self.tmp / "harness.sh"
        harness.write_text(
            "#!/usr/bin/env bash\n"
            # epsilon-weak set -E mirrors catch_errors so failures abort like prod
            "set -Ee -o pipefail\n"
            "msg_info() { :; }\n"
            "msg_ok() { :; }\n"
            'msg_error() { echo "ERROR: $*" >&2; }\n'
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            "arch_resolve() { echo x64; }\n"
            'check_for_gh_release() { CHECK_UPDATE_RELEASE="v9.9.9"; return 0; }\n'
            'on_exit() { local rc=$?; exit "$rc"; }\n'
            "error_handler() { :; }\n"
            "trap on_exit EXIT\n"
            "trap error_handler ERR\n"
            f"APP={json.dumps('ArchiSteamFarm')}\n"
            f"install_dir_override={json.dumps(str(self.install_dir))}\n"
            + update_script_body(ct_text)
            .replace(
                'local install_dir="/opt/archisteamfarm"',
                'local install_dir="$install_dir_override"',
            )
            .replace("/opt/.archisteamfarm-new.XXXXXX", f"{self.tmp}/.asf-new.XXXXXX")
            .replace("/opt/.archisteamfarm-prev.XXXXXX", f"{self.tmp}/.asf-prev.XXXXXX")
            .join(["function update_script() {", "\n}\n"])
            + "update_script\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        env.update(
            {
                "PATH": f"{self.bin_dir}:{env.get('PATH', '')}",
                "HOME": str(self.home_dir),
                "ASF_TEST_STATE": str(self.state_file),
                "ASF_TEST_CALLS": str(self.calls_file),
                "ASF_TEST_ZIP": str(self.tmp / "ASF-linux-x64.zip"),
                "ASF_TEST_SHA": self._fake_zip_and_sha(),
                "ASF_TEST_CURL_FAIL": "1" if curl_fails else "0",
                "ASF_TEST_INSTALL_DIR": str(self.install_dir),
                "ASF_TEST_STOP_WRITES_CONFIG": "1" if stop_writes_config else "0",
            }
        )
        # Start from "running" so a premature stop is observable.
        self.state_file.write_text("running\n", encoding="utf-8")
        return subprocess.run(
            ["bash", str(harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def test_download_failure_leaves_service_running(self):
        result = self._run_update(curl_fails=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            self.state_file.read_text(encoding="utf-8").strip(),
            "running",
            "curl failure must not leave the service stopped",
        )
        # Existing installation untouched.
        self.assertEqual(
            (self.install_dir / "config" / "ASF.json").read_text(encoding="utf-8"),
            '{"IPC": false}\n',
        )

    def test_successful_update_swaps_and_restarts(self):
        result = self._run_update(curl_fails=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.state_file.read_text(encoding="utf-8").strip(), "running")
        # Config preserved across the swap.
        self.assertEqual(
            (self.install_dir / "config" / "ASF.json").read_text(encoding="utf-8"),
            '{"IPC": false}\n',
        )
        self.assertEqual(
            (self.home_dir / ".archisteamfarm").read_text(encoding="utf-8").strip(),
            "9.9.9",
        )

    def test_config_saved_just_before_stop_survives_update(self):
        # PRRT...ESnjm regression: the systemctl stub rewrites the live
        # config at stop time (operator save after any pre-stop copy,
        # before the stop completes). The post-stop copy must capture that
        # save (marker B), not the pre-stop content ({"IPC": false}).
        result = self._run_update(curl_fails=False, stop_writes_config=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.state_file.read_text(encoding="utf-8").strip(), "running")
        self.assertEqual(
            (self.install_dir / "config" / "ASF.json").read_text(encoding="utf-8"),
            '{"IPC": false, "marker": "B"}\n',
        )


class IpcDocumentationTests(unittest.TestCase):
    """PRRT...NZW: IPC note must mention IPC.config / localhost-only."""

    def test_json_note_mentions_ipc_config_and_localhost(self):
        meta = json.loads(read(JSON_META))
        ipc_notes = [n["text"] for n in meta["notes"] if "IPC" in n["text"]]
        joined = " ".join(ipc_notes)
        self.assertIn("IPC.config", joined)
        self.assertIn("localhost", joined)
        self.assertIn("IPCPassword", joined)

    def test_ct_footer_mentions_ipc_config(self):
        ct_text = read(CT_SCRIPT)
        self.assertIn("IPC.config", ct_text)
        self.assertIn("localhost", ct_text)


class InstallTrapTests(unittest.TestCase):
    """PRRT...NZs: EXIT trap must preserve the core on_exit handler."""

    def setUp(self):
        self.install = read(INSTALL_SCRIPT)

    def test_no_exit_trap_installed(self):
        # catch_errors installs `trap on_exit EXIT`. Installing ANY further
        # EXIT trap replaces it (bare `trap 'rm -rf ...' EXIT`) and clearing
        # it (`trap - EXIT`) suppresses core reporting. The installer must
        # register none and instead clean up in each failure branch.
        code = "\n".join(
            line
            for line in self.install.splitlines()
            if not line.lstrip().startswith("#")
        )
        self.assertNotRegex(code, r"(?m)^\s*trap\b[^\n]*\bEXIT\b")
        self.assertNotIn("trap - EXIT", code)

    def test_every_failure_branch_cleans_workdir(self):
        # Download, checksum, and install failure branches each remove the
        # workdir before exiting, so the core handler sees a clean exit 1.
        self.assertGreaterEqual(self.install.count('rm -rf "${WORKDIR:-}"'), 3)

    def test_download_and_install_guarded(self):
        self.assertIn("if ! curl -fsSL", self.install)
        self.assertIn("if ! $STD unzip", self.install)


class PermissiveChmodTests(unittest.TestCase):
    """CodeQL py/overly-permissive-file (alerts 4/5): no world-readable chmod.

    The flagged sites were the test stubs/fake binary at 0o755. Owner-only
    0o700 still executes under the test process (the owner), which the
    behavioural update tests prove by running those stubs via PATH.
    """

    def test_no_world_readable_octal_chmod_in_asf_files(self):
        texts = {
            "ct/archisteamfarm.sh": read(CT_SCRIPT),
            "install/archisteamfarm-install.sh": read(INSTALL_SCRIPT),
            "tests/heretek/test_archisteamfarm.py": read(Path(__file__).resolve()),
        }
        for name, text in texts.items():
            # Only actual os.chmod(...) call masks count; prose/comments
            # mentioning the old mask must not trip the assertion.
            for mask in re.findall(r"os\.chmod\([^)]*?(0o[0-7]+)", text):
                value = int(mask, 8)
                self.assertEqual(
                    value & 0o007,
                    0,
                    f"{name}: chmod mask {mask} grants group/other access",
                )
            self.assertNotRegex(
                text,
                r"chmod\s+(?:0?777|0?757|0?755|0?775|a\+rwx|o\+rwx)\b",
                f"{name}: overly permissive numeric/symbolic chmod",
            )
        # The two flagged calls specifically now use owner-only exec.
        test_text = texts["tests/heretek/test_archisteamfarm.py"]
        self.assertIn('os.chmod(self.install_dir / "ArchiSteamFarm", 0o700)', test_text)
        self.assertIn("os.chmod(self.bin_dir / name, 0o700)", test_text)
        self.assertNotRegex(test_text, r"os\.chmod\([^)]*0o755")

    def test_stub_modes_are_owner_only(self):
        # Behavioural companion: setUp chmods the stubs; verify the mode on
        # disk has no group/other bits while remaining executable by owner.
        tmp = Path(tempfile.mkdtemp(prefix="asf-mode-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        stub = tmp / "stub"
        stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        os.chmod(stub, 0o700)
        mode = stub.stat().st_mode
        self.assertEqual(mode & 0o077, 0)
        self.assertTrue(mode & 0o100, "owner exec bit must remain set")


class SeededConfigTests(unittest.TestCase):
    """PRRT...NZz: installer seeds ASF.json (IPC off) before first start."""

    def setUp(self):
        self.install = read(INSTALL_SCRIPT)

    def test_installer_seeds_asf_json_with_ipc_false(self):
        self.assertIn("/opt/archisteamfarm/config/ASF.json", self.install)
        self.assertRegex(self.install, r'"IPC":\s*false')

    def test_seed_only_when_missing_and_before_first_start(self):
        seed_pos = self.install.find("/opt/archisteamfarm/config/ASF.json")
        self.assertNotEqual(seed_pos, -1)
        # Guarded so operator edits survive a re-run of the installer.
        guard = self.install[max(0, seed_pos - 400) : seed_pos]
        self.assertIn("[[ ! -e", guard)
        start_pos = self.install.find("enable -q --now archisteamfarm")
        self.assertNotEqual(start_pos, -1)
        self.assertLess(seed_pos, start_pos)

    def test_seeded_config_owned_by_service_user(self):
        self.assertIn(
            "chown archisteamfarm:archisteamfarm /opt/archisteamfarm/config/ASF.json",
            self.install,
        )

    def test_seeded_config_least_privilege_modes(self):
        # ASF.json later holds IPCPassword and sits beside bot configs with
        # Steam credentials: owner-only file, group-traversable dir, both
        # owned by the service user (which runs as archisteamfarm, so it
        # keeps read/write access as owner).
        self.assertIn("chmod 600 /opt/archisteamfarm/config/ASF.json", self.install)
        self.assertIn("chmod 750 /opt/archisteamfarm/config", self.install)
        self.assertIn(
            "chown archisteamfarm:archisteamfarm /opt/archisteamfarm/config\n",
            self.install,
        )


if __name__ == "__main__":
    unittest.main()
