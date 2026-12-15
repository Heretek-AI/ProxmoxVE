#!/usr/bin/env python3
"""Regression tests for the NZBHydra 2 ct installer (Heretek #157).

CR-class contracts covered:

* ``NSAPP`` is assigned only by ``variables()`` (after ``header_info``) —
  never before it — and derives from ``APP="NZBHydra2"`` with no spaces or
  case tricks, giving ``var_install="nzbhydra2-install"``.
* The update stages + verifies the payload BEFORE ``systemctl stop`` and
  restores the recorded version file on abort (fetch-before-stop), so a
  failed fetch never strands a stopped service.
* ``frontend/public/json/nzbhydra2.json`` uses ``"os": "Debian"``.
* The installer must not use the generic ZIP implicitly: it selects the
  per-arch ``nzbhydra2-*-<arch>-linux.zip`` asset, verifies the native
  ``core --version``, installs Java 17 only for a generic JAR payload
  (the separate ``-generic.zip`` asset; both per-arch ZIPs ship a native
  ``core`` binary), creates the dedicated ``nzbhydra2`` system user,
  and the systemd unit uses ``--nobrowser --datafolder`` with
  ``ReadWritePaths=/opt/nzbhydra2``.
* The `.pending` deploy marker is cleared only after the updated
  service is verified running (exit-0 path); every failure path keeps
  it so the next run redoes the update. The outgoing install tree is
  retained (same-filesystem rename) until the staged replacement and
  the data-directory move succeed, so a failed copy restores the
  previous payload; the data directory itself is renamed into the new
  tree, never replaced. A chown/chmod failure after the swap restarts
  the service with the new payload instead of stranding it stopped.

The functional tests extract ``update_script`` from ``ct/nzbhydra2.sh``,
redirect ``/opt/nzbhydra2`` into a temp dir, stub the core helpers
(``systemctl``, ``fetch_and_deploy_gh_release``, ...) and drive the real
function. Requires: bash.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "nzbhydra2.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "nzbhydra2-install.sh"
JSON_FILE = REPO_ROOT / "frontend" / "public/json/nzbhydra2.json"


def _extract_update_script(source: str) -> str:
    start = source.index("function update_script()")
    # The function ends at the first closing brace in column 0.
    end = source.index("\n}\n", start) + len("\n}\n")
    return source[start:end]


def _executable_lines(source: str) -> list[str]:
    stripped = (line.strip() for line in source.splitlines())
    return [line for line in stripped if line and not line.startswith("#")]


HARNESS_TEMPLATE = """\
#!/usr/bin/env bash
APP="NZBHydra2"
NZBHYDRA2_APP="nzbhydra2"
NZBHYDRA2_REPO="theotherp/nzbhydra2"
NZBHYDRA2_DIR="__OPT_DIR__"
NZBHYDRA2_DATA_DIR="__OPT_DIR__/data"
NZBHYDRA2_SERVICE="nzbhydra2"
NZBHYDRA2_USER="nzbhydra2"
msg_info() { :; }
msg_ok() { :; }
msg_error() { echo "ERROR: $*" >&2; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
create_backup() {
  echo "create_backup" >> "$LOG"
  # Mirror the real helper: on failure it exits the script itself.
  if [[ "${STUB_BACKUP_FAIL:-0}" == "1" ]]; then exit 1; fi
}
check_for_gh_release() { CHECK_UPDATE_RELEASE="9.9.9"; return 0; }
dpkg() { echo amd64; }
chown() { if [[ "${STUB_CHOWN_FAIL:-0}" == "1" ]]; then return 1; fi; :; }
cp() { if [[ "${STUB_CP_FAIL:-0}" == "1" ]]; then return 1; fi; command cp "$@"; }
install() { :; }
systemctl() { echo "systemctl $*" >> "$LOG"; return 0; }
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy" >> "$LOG"
  # Mirror the real helper: it records the new version and the .pending
  # deploy marker (holding the previous version) before deploying, and
  # sets _CS_DEPLOYED -- core's on_exit would clear the marker on a zero
  # exit, but the ct script replaces the EXIT trap.
  echo "9.9.9" > "$HOME/.nzbhydra2"
  printf '1.0.0' > "$HOME/.nzbhydra2.pending"
  local target="$5"
  case "${STUB_FETCH_MODE:-ok}" in
    fail) return 22 ;;
    bad) printf '#!/bin/sh\\nexit 1\\n' > "$target/core"; chmod +x "$target/core"; printf '#!/bin/sh\\nexit 0\\n' > "$target/nzbhydra2wrapperPy3.py"; chmod +x "$target/nzbhydra2wrapperPy3.py"; return 0 ;;
    missing) return 0 ;;
    generic_missing_jar) printf '#!/bin/sh\\nexit 0\\n' > "$target/nzbhydra2wrapperPy3.py"; chmod +x "$target/nzbhydra2wrapperPy3.py"; return 0 ;;
    generic) mkdir -p "$target/lib"; : > "$target/lib/core.jar"; printf '#!/bin/sh\\nexit 0\\n' > "$target/nzbhydra2wrapperPy3.py"; chmod +x "$target/nzbhydra2wrapperPy3.py"; return 0 ;;
    *) printf '#!/bin/sh\\necho "9.9.9"\\n' > "$target/core"; chmod +x "$target/core"; printf '#!/bin/sh\\nexit 0\\n' > "$target/nzbhydra2wrapperPy3.py"; chmod +x "$target/nzbhydra2wrapperPy3.py"; return 0 ;;
  esac
}
__UPDATE_SCRIPT__
( update_script )
echo "exit:$?" >> "$LOG"
"""


class NZBHydra2StaticTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct_source = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install_source = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.json_data = json.loads(JSON_FILE.read_text(encoding="utf-8"))

    def test_first_lines_fixed(self) -> None:
        lines = self.ct_source.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertEqual(
            lines[2],
            '_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"',
        )
        self.assertEqual(lines[3], "# shellcheck disable=SC1090")
        self.assertEqual(
            lines[4],
            "source \"$_cs_boot\" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \"${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func\")",
        )

    def test_nsapp_only_assigned_by_variables_after_header_info(self) -> None:
        # variables() derives NSAPP from APP after header_info; the ct
        # script must never assign NSAPP itself before that point.
        lines = self.ct_source.splitlines()
        header_at = next(
            i for i, l in enumerate(lines) if l.strip() == 'header_info "$APP"'
        )
        variables_at = next(i for i, l in enumerate(lines) if l.strip() == "variables")
        self.assertLess(header_at, variables_at)
        for i, line in enumerate(lines):
            if "NSAPP=" in line and not line.strip().startswith("#"):
                self.assertGreaterEqual(
                    i, variables_at, f"NSAPP assigned before variables(): {line}"
                )
        self.assertIn('APP="NZBHydra2"', self.ct_source)

    def test_no_banner_or_agent_ready(self) -> None:
        for source in (self.ct_source, self.install_source):
            self.assertNotIn("agent:ready", source)
            self.assertNotIn("NOSONAR", source)
        # No ASCII banner function call in the ct script.
        self.assertNotIn("show_banner", self.ct_source)
        self.assertNotIn(
            "ascii", self.ct_source.lower().split("function update_script")[0]
        )

    def test_json_os_is_debian_capitalised(self) -> None:
        resources = self.json_data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(self.json_data["slug"], "nzbhydra2")
        self.assertEqual(self.json_data["interface_port"], 5076)
        self.assertEqual(self.json_data["type"], "ct")
        self.assertFalse(self.json_data["privileged"])

    def test_json_matches_ct_resources(self) -> None:
        resources = self.json_data["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 8)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct_source)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct_source)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct_source)
        self.assertIn('var_os="${var_os:-debian}"', self.ct_source)
        self.assertIn('var_version="${var_version:-13}"', self.ct_source)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct_source)

    def test_install_selects_per_arch_zip_and_verifies(self) -> None:
        self.assertIn('"nzbhydra2-*-${asset_arch}-linux.zip"', self.install_source)
        self.assertIn(
            'fetch_and_deploy_gh_release "nzbhydra2" "theotherp/nzbhydra2" "prebuild"',
            self.install_source,
        )
        self.assertIn("/opt/nzbhydra2/core --version", self.install_source)
        self.assertIn(
            "Downloaded NZBHydra2 payload has no Python wrapper", self.install_source
        )
        # Java 17 only for the generic arm64 JAR payload, never implicitly.
        self.assertIn('JAVA_VERSION="17" setup_java', self.install_source)
        self.assertIn("/opt/nzbhydra2/lib", self.install_source)

    def test_install_creates_user_and_hardened_service(self) -> None:
        self.assertIn("useradd --system --no-create-home", self.install_source)
        self.assertIn(
            "/usr/bin/python3 /opt/nzbhydra2/nzbhydra2wrapperPy3.py --nobrowser --datafolder /opt/nzbhydra2/data",
            self.install_source,
        )
        self.assertIn("User=nzbhydra2", self.install_source)
        self.assertIn("ProtectSystem=strict", self.install_source)
        self.assertIn("ReadWritePaths=/opt/nzbhydra2", self.install_source)
        self.assertIn("NoNewPrivileges=true", self.install_source)

    def test_update_stages_and_verifies_before_stopping(self) -> None:
        update = _extract_update_script(self.ct_source)
        fetch_at = update.index("fetch_and_deploy_gh_release")
        verify_at = update.index('"$staged_dir/core" --version')
        stop_at = update.index('systemctl stop "${NZBHYDRA2_SERVICE}"')
        self.assertLess(fetch_at, stop_at)
        self.assertLess(verify_at, stop_at)
        executable = _executable_lines(update)
        backup_at = next(
            i for i, line in enumerate(executable) if line.startswith("create_backup ")
        )
        stop_line = next(
            i
            for i, line in enumerate(executable)
            if line.startswith('systemctl stop "${NZBHYDRA2_SERVICE}"')
        )
        self.assertLess(backup_at, stop_line)
        # create_backup exits the script itself on failure, so the recorded
        # version must be restored from the EXIT cleanup until the swap.
        self.assertIn("restore_version_file", update)
        trap_line = next(line for line in executable if line.startswith("trap '"))
        self.assertIn("EXIT", trap_line)
        self.assertIn("restore_version_file", trap_line)
        self.assertIn("payload_swapped", trap_line)
        self.assertIn("payload_swapped=1", update)

    def test_update_never_replaces_data_dir(self) -> None:
        update = _extract_update_script(self.ct_source)
        self.assertIn('cp -a "${staged_dir}/." "${NZBHYDRA2_DIR}/"', update)
        self.assertNotIn('rm -rf "${NZBHYDRA2_DATA_DIR}"', update)
        self.assertIn('create_backup "${NZBHYDRA2_DATA_DIR}"', update)
        # The retained tree's data directory is renamed into the new
        # install (never copied over or deleted), and the .pending
        # marker is cleared from exactly one call site: the verified
        # success path (definition + that single call).
        self.assertIn('mv "${backup_dir}/payload/data" "${NZBHYDRA2_DATA_DIR}"', update)
        self.assertIn("trap 'cleanup_on_exit' EXIT", update)
        self.assertEqual(update.count("clear_pending_marker"), 2)

    def test_sonar_s5332_s6506_scheme_less_banner_and_https_bootstrap(self) -> None:
        # shell:S5332: banner is scheme-less host:port (plain HTTP on
        # 5076). shell:S6506: the bootstrap curl pins HTTPS proto and
        # redirects.
        self.assertNotIn("http://${IP}:5076", self.ct_source)
        self.assertIn("${IP}:5076", self.ct_source)
        self.assertIn("--proto '=https' --proto-redir '=https'", self.ct_source)
        self.assertNotIn("NOSONAR", self.ct_source)
        self.assertNotIn("NOSONAR", self.install_source)

    def test_scripts_pass_bash_syntax_check(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            proc = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(proc.returncode, 0, f"{script}: {proc.stderr}")


class NZBHydra2UpdateFlowTest(unittest.TestCase):
    """Drive the real update_script with stubbed core helpers."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="nzbhydra2-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

        self.opt_dir = self.tmp / "opt" / "nzbhydra2"
        self.opt_dir.mkdir(parents=True)
        (self.opt_dir / "data").mkdir()
        (self.opt_dir / "data" / "nzbhydra.yml").write_text(
            "keepme: true\n", encoding="utf-8"
        )
        self.wrapper = self.opt_dir / "nzbhydra2wrapperPy3.py"
        self.wrapper.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        self.wrapper.chmod(0o755)
        self.core = self.opt_dir / "core"
        self.core.write_text("#!/bin/sh\necho '1.0.0'\n", encoding="utf-8")
        self.core.chmod(0o755)

        self.home = self.tmp / "home"
        self.home.mkdir()
        (self.home / ".nzbhydra2").write_text("1.0.0\n", encoding="utf-8")

        self.stage_tmp = self.tmp / "stagetmp"
        self.stage_tmp.mkdir()
        self.log = self.tmp / "calls.log"

        source = CT_SCRIPT.read_text(encoding="utf-8")
        update_script = _extract_update_script(source)
        harness_text = HARNESS_TEMPLATE.replace(
            "__OPT_DIR__", str(self.opt_dir)
        ).replace("__UPDATE_SCRIPT__", update_script)
        harness = self.home / "harness.sh"
        harness.write_text(harness_text, encoding="utf-8")
        self.harness = harness

    def _run_update(
        self,
        mode: str,
        backup_fail: bool = False,
        cp_fail: bool = False,
        chown_fail: bool = False,
    ) -> tuple[int, list[str]]:
        env = {
            **os.environ,
            "HOME": str(self.home),
            "LOG": str(self.log),
            "TMPDIR": str(self.stage_tmp),
            "STUB_FETCH_MODE": mode,
            "STUB_BACKUP_FAIL": "1" if backup_fail else "0",
            "STUB_CP_FAIL": "1" if cp_fail else "0",
            "STUB_CHOWN_FAIL": "1" if chown_fail else "0",
        }
        proc = subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
            check=False,
        )
        log_text = self.log.read_text(encoding="utf-8") if self.log.exists() else ""
        lines = log_text.splitlines()
        exit_lines = [line for line in lines if line.startswith("exit:")]
        rc = int(exit_lines[-1].split(":", 1)[1]) if exit_lines else proc.returncode
        return rc, lines

    def _assert_service_untouched(self, mode: str) -> None:
        rc, lines = self._run_update(mode)
        self.assertNotEqual(rc, 0, f"update mode={mode} must fail, log={lines}")
        self.assertIn("fetch_and_deploy", lines)
        self.assertNotIn("systemctl stop nzbhydra2", lines)
        self.assertNotIn("systemctl start nzbhydra2", lines)
        self.assertEqual(
            (self.home / ".nzbhydra2").read_text(encoding="utf-8"), "1.0.0\n"
        )
        self.assertIn("1.0.0", self.core.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.opt_dir / "data" / "nzbhydra.yml").read_text(encoding="utf-8"),
            "keepme: true\n",
        )
        # A failed run keeps the .pending marker so the next run redoes it.
        self.assertTrue((self.home / ".nzbhydra2.pending").exists())
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def test_fetch_failure_leaves_service_running(self) -> None:
        self._assert_service_untouched("fail")

    def test_unrunnable_staged_binary_leaves_service_running(self) -> None:
        self._assert_service_untouched("bad")

    def test_missing_staged_payload_leaves_service_running(self) -> None:
        self._assert_service_untouched("missing")

    def test_generic_payload_without_jar_leaves_service_running(self) -> None:
        self._assert_service_untouched("generic_missing_jar")

    def test_backup_failure_restores_version_and_leaves_service_running(self) -> None:
        rc, lines = self._run_update("ok", backup_fail=True)
        self.assertNotEqual(rc, 0, f"log={lines}")
        self.assertIn("create_backup", lines)
        self.assertNotIn("systemctl stop nzbhydra2", lines)
        self.assertNotIn("systemctl start nzbhydra2", lines)
        self.assertEqual(
            (self.home / ".nzbhydra2").read_text(encoding="utf-8"), "1.0.0\n"
        )
        self.assertIn("1.0.0", self.core.read_text(encoding="utf-8"))
        self.assertTrue((self.home / ".nzbhydra2.pending").exists())
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def _assert_no_retained_tree_leftovers(self) -> None:
        leftovers = [
            p.name
            for p in self.opt_dir.parent.iterdir()
            if p.name.startswith(".nzbhydra2-old-")
        ]
        self.assertEqual(leftovers, [])

    def test_successful_update_swaps_payload_between_stop_and_start(self) -> None:
        rc, lines = self._run_update("ok")
        self.assertEqual(rc, 0, f"log={lines}")
        fetch_at = lines.index("fetch_and_deploy")
        backup_at = lines.index("create_backup")
        stop_at = lines.index("systemctl stop nzbhydra2")
        start_at = lines.index("systemctl start nzbhydra2")
        self.assertLess(fetch_at, backup_at)
        self.assertLess(backup_at, stop_at)
        self.assertLess(stop_at, start_at)
        self.assertIn("9.9.9", self.core.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.home / ".nzbhydra2").read_text(encoding="utf-8"), "9.9.9\n"
        )
        # Data is never replaced by the payload swap.
        self.assertEqual(
            (self.opt_dir / "data" / "nzbhydra.yml").read_text(encoding="utf-8"),
            "keepme: true\n",
        )
        # A successful (exit-0) update clears the .pending deploy marker
        # so the next check does not redo this update.
        self.assertFalse((self.home / ".nzbhydra2.pending").exists())
        self._assert_no_retained_tree_leftovers()
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def test_generic_payload_update_succeeds(self) -> None:
        rc, lines = self._run_update("generic")
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertTrue((self.opt_dir / "lib" / "core.jar").exists())
        self.assertEqual(
            (self.opt_dir / "data" / "nzbhydra.yml").read_text(encoding="utf-8"),
            "keepme: true\n",
        )
        self.assertFalse((self.home / ".nzbhydra2.pending").exists())
        self._assert_no_retained_tree_leftovers()

    def test_staged_copy_failure_restores_previous_payload(self) -> None:
        # cp -a of the staged payload into the fresh install dir fails:
        # the retained previous tree (payload + data) must be restored
        # whole and the service restarted on it, never on partial files.
        rc, lines = self._run_update("ok", cp_fail=True)
        self.assertNotEqual(rc, 0, f"log={lines}")
        self.assertIn("systemctl stop nzbhydra2", lines)
        self.assertIn("systemctl start nzbhydra2", lines)
        self.assertEqual(
            (self.home / ".nzbhydra2").read_text(encoding="utf-8"), "1.0.0\n"
        )
        self.assertIn("1.0.0", self.core.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.opt_dir / "data" / "nzbhydra.yml").read_text(encoding="utf-8"),
            "keepme: true\n",
        )
        self.assertTrue((self.home / ".nzbhydra2.pending").exists())
        self._assert_no_retained_tree_leftovers()
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def test_chown_failure_restarts_service_with_new_payload(self) -> None:
        # Ownership fails after the swap: the new payload is installed,
        # so the new version marker stays, the service is restarted
        # (not stranded stopped), and the .pending marker is kept for
        # the retry because this run exits non-zero.
        rc, lines = self._run_update("ok", chown_fail=True)
        self.assertNotEqual(rc, 0, f"log={lines}")
        self.assertIn("systemctl stop nzbhydra2", lines)
        self.assertIn("systemctl start nzbhydra2", lines)
        self.assertIn("9.9.9", self.core.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.home / ".nzbhydra2").read_text(encoding="utf-8"), "9.9.9\n"
        )
        self.assertEqual(
            (self.opt_dir / "data" / "nzbhydra.yml").read_text(encoding="utf-8"),
            "keepme: true\n",
        )
        self.assertTrue((self.home / ".nzbhydra2.pending").exists())
        self._assert_no_retained_tree_leftovers()


if __name__ == "__main__":
    unittest.main()
