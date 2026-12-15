#!/usr/bin/env python3
"""Static contract tests for the GitHub self-hosted runner LXC (issue #389).

Invariants under test:
1. ct script keeps the fixed Heretek first three lines and exports the
   var_github_runner_* inputs so they reach the container via lxc-attach.
2. The registration token is declared secret in the frontend JSON
   (app_vars, type password) and is never load-bearing in logs: the
   install script must not echo/print it or run with xtrace. It is passed
   to config.sh via the ACTIONS_RUNNER_INPUT_TOKEN env input (upstream
   Runner.Listener env-arg fallback), never as a process argument, and
   the ct script marks it VAR_RESERVED so core's app-defaults saver never
   persists it.
3. Unattended registration happens in the install script via
   config.sh --unattended; the systemd unit is written by the root
   installer (upstream bin/actions.runner.service.template) and
   driven via systemctl — root never executes the runner-writable
   service script, at install time or in the updater. With no
   URL/token (offline E2E) the install skips registration gracefully
   instead of failing/hanging.
4. Runner credentials are tightened to 0600 after registration.
5. The runner dir is writable by the `runner` user, so a workflow can
   plant a symlinked `.credentials` pointing outside the install dir.
   Root must refuse to back up / restore / chmod symlinked credential
   files (chmod would follow the link and retarget an external file).
6. Post-wipe recovery may restore only the registration files while the
   release payload (bin/, run.sh) is still missing. The backup must be
   kept and recovery must not be reported until the payload is present
   and the unit is confirmed active after start (Type=simple start
   success only means runsvc.sh forked).
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SLUG = "github-self-hosted-runner"
CT_PATH = REPO_ROOT / "ct" / f"{SLUG}.sh"
INSTALL_PATH = REPO_ROOT / "install" / f"{SLUG}-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / f"{SLUG}.json"

TOKEN_VAR = "var_github_runner_token"


def var_default(ct_text: str, name: str) -> str:
    match = re.search(
        rf'^{re.escape(name)}="\$\{{{re.escape(name)}:-(.*?)\}}"', ct_text, re.M
    )
    return match.group(1) if match else ""


class GithubRunnerCtTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_ct_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"), lines[0])
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/',
            lines[1],
        )
        self.assertIn("_cs_boot=", lines[2])
        self.assertTrue(lines[3].startswith("source "), lines[3])

    def test_ct_exports_runner_vars(self):
        for name in (
            "var_github_runner_url",
            TOKEN_VAR,
            "var_github_runner_name",
            "var_github_runner_labels",
            "var_github_runner_workdir",
        ):
            self.assertRegex(
                self.ct,
                rf"(?m)^export {re.escape(name)}=",
                f"ct script must export {name} or it never reaches the container",
            )

    def test_token_marked_reserved_never_saved_to_app_defaults(self):
        # Core's saver collects exported var_* env vars except
        # whitelisted/reserved/per-run keys; the script-declared
        # VAR_RESERVED mechanism keeps the per-run token out of the
        # saved app defaults (and out of later loads from such a file).
        self.assertRegex(
            self.ct,
            r"(?m)^VAR_RESERVED\+=\(var_github_runner_token\)$",
        )
        # Reusable runner settings must stay savable defaults.
        reserved_line = next(
            line for line in self.ct.splitlines() if line.startswith("VAR_RESERVED+=")
        )
        for name in (
            "var_github_runner_url",
            "var_github_runner_name",
            "var_github_runner_labels",
            "var_github_runner_workdir",
        ):
            self.assertNotIn(name, reserved_line)

    def test_token_unset_after_build_container(self):
        # Host process drops the token once the container install has it.
        build_at = self.ct.index("\nbuild_container\n")
        unset_at = self.ct.index(f"\nunset {TOKEN_VAR}\n", build_at)
        self.assertGreater(unset_at, build_at)

    def test_update_preserves_generated_service_files(self):
        # svc.sh/runsvc.sh/.service are generated at registration, absent
        # from the release tarball, and wiped by the clean deploy; backup
        # and restore must both carry them or ./svc.sh start fails.
        for name in (".service", "runsvc.sh", "svc.sh"):
            self.assertIn(name, self.ct)
        self.assertIn("RUNNER_BACKUP_FILES=(", self.ct)
        self.assertGreaterEqual(self.ct.count('"${RUNNER_BACKUP_FILES[@]}"'), 2)

    def test_update_restarts_runner_on_deploy_failure(self):
        # A download/extract failure precedes replacement of the target
        # dir; the stopped previous install must be restarted, not left
        # offline by the error-handler exit. A placement failure after
        # the wipe must instead restore the registration files from the
        # backup before restarting, and keep the backup until then.
        self.assertRegex(
            self.ct,
            r"if ! CLEAN_INSTALL=1 fetch_and_deploy_gh_release",
        )
        fail_at = self.ct.index("if ! CLEAN_INSTALL=1 fetch_and_deploy_gh_release")
        block = self.ct[fail_at : self.ct.index("exit 1", fail_at)]
        self.assertIn("restarting existing runner", block)
        self.assertIn('systemctl start "$runner_unit"', block)
        self.assertIn("restoring runner configuration", block)
        self.assertNotIn("./svc.sh", block)
        wipe_at = block.index("restoring runner configuration")
        self.assertLess(
            block.index('cp -a "$BACKUP_DIR/$f"', wipe_at),
            block.index('rm -rf "$BACKUP_DIR"', wipe_at),
        )

    def test_update_never_executes_svc_sh_as_root(self):
        # svc.sh lives in the runner-owned install dir; a workflow as
        # `runner` could replace it, so the root updater must drive the
        # trusted systemd unit via systemctl only. The unit *identity*
        # must also be root-controlled: `.service` in the runner dir is
        # runner-writable (svc.sh install chowns it to the runner user),
        # so reading the unit name from it would let a workflow point
        # root's systemctl at an arbitrary unit. Resolve the name from
        # the unit file in root-owned /etc/systemd/system instead.
        start = self.ct.index("function update_script()")
        body = self.ct[start : self.ct.index("\n}\n", start)]
        self.assertNotIn("./svc.sh", body)
        self.assertIn('systemctl stop "$runner_unit"', body)
        self.assertGreaterEqual(body.count('systemctl start "$runner_unit"'), 2)
        self.assertIn("/etc/systemd/system/actions.runner.", body)
        self.assertIn("WorkingDirectory=/opt/actions-runner", body)
        self.assertNotIn("head -n 1 /opt/actions-runner/.service", body)

    def test_backup_kept_until_restored_runner_starts(self):
        rest = self.ct.index('msg_info "Restoring runner configuration"')
        start_at = self.ct.index('systemctl start "$runner_unit"', rest)
        rm_at = self.ct.index('rm -rf "$BACKUP_DIR"', rest)
        self.assertLess(start_at, rm_at)
        self.assertIn("backup kept at", self.ct)

    def test_no_local_paths_or_agent_ready(self):
        for label, text in (("ct", self.ct), ("install", self.install)):
            self.assertNotIn("/home/", text, label)
            self.assertNotIn("agent:ready", text, label)


class GithubRunnerMetadataTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_slug_and_install_method_match_ct(self):
        self.assertEqual(self.data["slug"], SLUG)
        methods = self.data["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["script"], f"ct/{SLUG}.sh")
        self.assertTrue((REPO_ROOT / methods[0]["script"]).is_file())

    def test_interface_port_is_null(self):
        self.assertIsNone(
            self.data["interface_port"],
            "a runner has no web UI; frontend must not render http://<ip>:<port>",
        )

    def test_resources_match_ct_defaults(self):
        res = self.data["install_methods"][0]["resources"]
        self.assertEqual(res["cpu"], int(var_default(self.ct, "var_cpu")))
        self.assertEqual(res["ram"], int(var_default(self.ct, "var_ram")))
        self.assertEqual(res["hdd"], int(var_default(self.ct, "var_disk")))
        self.assertEqual(res["os"].lower(), var_default(self.ct, "var_os").lower())
        self.assertEqual(res["version"], var_default(self.ct, "var_version"))

    def test_token_declared_secret(self):
        app_vars = {v["name"]: v for v in self.data.get("app_vars", [])}
        token = app_vars.get(TOKEN_VAR)
        self.assertIsNotNone(token, "registration token must be a declared app var")
        self.assertEqual(token.get("type"), "password")
        self.assertTrue(token.get("secret"), "token var must be secret:true")
        for name in (
            "var_github_runner_url",
            "var_github_runner_name",
            "var_github_runner_labels",
            "var_github_runner_workdir",
        ):
            self.assertIn(name, app_vars, f"{name} missing from app_vars")


class GithubRunnerInstallTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_unattended_registration_via_config_and_systemd_unit(self):
        self.assertIn("./config.sh", self.install)
        # actions/runner reads --work (not --workdir): the latter is
        # warned about as unknown and _work is used instead.
        for flag in ("--unattended", "--url", "--name", "--work"):
            self.assertIn(flag, self.install, f"config.sh flag missing: {flag}")
        self.assertNotIn("--workdir", self.install)
        # Root must never execute the runner-writable service script:
        # the installer writes the root-owned unit itself (upstream
        # template) and drives it via systemctl.
        self.assertNotIn("./svc.sh install", self.install)
        self.assertNotIn("./svc.sh start", self.install)
        self.assertIn(
            'runner_unit="actions.runner.${RUNNER_USER}.${var_github_runner_name}.service"',
            self.install,
        )
        self.assertIn('cat >"/etc/systemd/system/${runner_unit}"', self.install)
        self.assertIn("ExecStart=${RUNNER_DIR}/runsvc.sh", self.install)
        self.assertIn("WorkingDirectory=${RUNNER_DIR}", self.install)
        self.assertIn("User=${RUNNER_USER}", self.install)
        self.assertIn(
            'cp "$RUNNER_DIR/bin/runsvc.sh" "$RUNNER_DIR/runsvc.sh"', self.install
        )
        self.assertIn("systemctl daemon-reload", self.install)
        self.assertIn('systemctl enable "$runner_unit"', self.install)
        self.assertIn('systemctl start "$runner_unit"', self.install)

    def test_no_root_svc_sh_guidance_anywhere(self):
        # Manual-register instructions (install warn + ct echo) and
        # the frontend catalog must not tell anyone to run the
        # runner-writable service script under sudo either.
        ct = CT_PATH.read_text(encoding="utf-8")
        for label, text in (("ct", ct), ("install", self.install)):
            self.assertNotIn("sudo ./svc.sh", text, label)
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertNotIn("./svc.sh", data["description"])
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertNotIn("./svc.sh", notes)

    def test_token_passed_via_env_not_process_args(self):
        # Upstream Runner.Listener reads ACTIONS_RUNNER_INPUT_* env args
        # (secret-masked, then removed from its env); a token flag would
        # sit in /proc/<pid>/cmdline, readable by every local user.
        # Actual registration invocations only (runuser ... config.sh);
        # the printed manual-register instructions use a <TOKEN> placeholder.
        config_lines = [
            line
            for line in self.install.splitlines()
            if "./config.sh" in line and "runuser" in line
        ]
        self.assertTrue(config_lines, "config.sh invocation missing")
        for line in config_lines:
            self.assertNotIn("--token", line, f"token in process args: {line}")
        # Both registration branches (with/without labels) use the env input.
        self.assertGreaterEqual(self.install.count("ACTIONS_RUNNER_INPUT_TOKEN="), 2)
        self.assertIn("export ACTIONS_RUNNER_INPUT_TOKEN=", self.install)

    def test_install_bootstrap_matches_ztnet(self):
        # Installer scripts run inside the container with the helper
        # library injected via FUNCTIONS_FILE_PATH — the same prescribed
        # prefix ztnet's installer uses. The ct three-line core bootstrap
        # does not apply to install/*.sh headers.
        ztnet = (REPO_ROOT / "install" / "ztnet-install.sh").read_text(encoding="utf-8")
        bootstrap = [
            line
            for line in ztnet.splitlines()
            if "FUNCTIONS_FILE_PATH" in line and line.startswith("source ")
        ]
        self.assertTrue(bootstrap, "ztnet bootstrap line not found")
        for line in bootstrap:
            self.assertIn(line, self.install)

    def test_prompt_pattern_reads_var_first(self):
        # CONTRIBUTING: read the var first, prompt only when unset.
        self.assertRegex(self.install, r'if \[\[ -z "\$\{var_github_runner_url:-\}"')
        self.assertRegex(self.install, r'if \[\[ -z "\$\{var_github_runner_token:-\}"')
        # Prompts only on a TTY so unattended/E2E installs never block.
        self.assertIn("-t 0", self.install)

    def test_token_never_echoed_and_no_xtrace(self):
        self.assertNotIn("set -x", self.install)
        leak = re.compile(
            r"(echo|printf|msg_info|msg_ok|msg_warn|msg_error)[^\n]*\$(\{)?" + TOKEN_VAR
        )
        for line in self.install.splitlines():
            self.assertIsNone(
                leak.search(line), f"token must never be printed: {line.strip()}"
            )

    def test_credentials_tightened_and_token_dropped(self):
        self.assertIn("chmod 600", self.install)
        self.assertIn(".credentials", self.install)
        self.assertRegex(self.install, rf"\bunset {TOKEN_VAR}\b")

    def test_offline_skip_without_url_or_token(self):
        # E2E/offline waiver: empty URL/token skips registration, no failure.
        self.assertRegex(
            self.install,
            r'if \[\[ -z "\$\{var_github_runner_url:-\}" \|\| -z "\$\{var_github_runner_token:-\}" \]',
        )
        self.assertIn("skipping registration", self.install)

    def test_input_validation_present(self):
        # URL must be a github.com repo/org URL; workdir pinned under install dir.
        self.assertIn(r"https://github\.com/", self.install)
        self.assertIn("/opt/actions-runner/", self.install)


FAKE_SYSTEMCTL = """#!/usr/bin/env bash
echo "systemctl $*" >>"$FAKE_LOG"
case "$1" in
stop) exit "${FAKE_STOP_RC:-0}" ;;
start) exit "${FAKE_START_RC:-0}" ;;
is-active)
  if [[ -n "${FAKE_IS_ACTIVE_RC:-}" ]]; then exit "$FAKE_IS_ACTIVE_RC"; fi
  # Default: active only once a start was logged and the payload exists.
  # Return the predicate's status: falling through to `exit 0` would
  # report every unit as active, so the recovery poll would never see
  # an inactive unit.
  if grep -q "^systemctl start" "$FAKE_LOG" && [[ -x "$RUNNER_DIR_STUB/bin/Runner.Listener" ]]; then
    exit 0
  fi
  exit 1
  ;;
esac
exit 0
"""

FAKE_DEPLOY = """#!/usr/bin/env bash
# Wipes the runner dir like CLEAN_INSTALL, then deploys per FAKE_DEPLOY_MODE.
rm -rf "$RUNNER_DIR_STUB"
mkdir -p "$RUNNER_DIR_STUB"
case "${FAKE_DEPLOY_MODE:-full}" in
full)
  mkdir -p "$RUNNER_DIR_STUB/bin"
  printf 'listener\\n' >"$RUNNER_DIR_STUB/bin/Runner.Listener"
  chmod +x "$RUNNER_DIR_STUB/bin/Runner.Listener"
  printf 'run\\n' >"$RUNNER_DIR_STUB/run.sh"
  exit 0
  ;;
partial)
  # Registration files restored by the updater must not be mistaken for
  # a runnable payload: no bin/, no run.sh.
  exit 1
  ;;
inactive)
  # Payload IS present (bin/Runner.Listener + executable run.sh) but
  # .runner is omitted, so the updater takes the restore path, passes
  # its payload guard, and reaches the is-active poll. Exits 1 so the
  # restore branch runs.
  mkdir -p "$RUNNER_DIR_STUB/bin"
  printf 'listener\\n' >"$RUNNER_DIR_STUB/bin/Runner.Listener"
  chmod +x "$RUNNER_DIR_STUB/bin/Runner.Listener"
  printf 'run\\n' >"$RUNNER_DIR_STUB/run.sh"
  chmod +x "$RUNNER_DIR_STUB/run.sh"
  exit 1
  ;;
download) exit 1 ;;
esac
exit 1
"""

FAKE_NOOP = "#!/usr/bin/env bash\nexit 0\n"


class GithubRunnerUpdateBehaviorTests(unittest.TestCase):
    """Behavioral regression tests for update_script(): the function is
    extracted from the ct script, /opt/actions-runner* paths are pointed
    at a temp root, and systemctl/deploy/chown are faked via PATH."""

    @classmethod
    def setUpClass(cls):
        text = CT_PATH.read_text(encoding="utf-8")
        start = text.index("function update_script()")
        cls.func = text[start : text.index("\n}\n", start) + 3]

    def setUp(self):
        self._td = tempfile.TemporaryDirectory(prefix="ghrunner-test-")
        self.root = Path(self._td.name)
        self.runner = self.root / "actions-runner"
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir(parents=True)
        self.log = self.root / "fake.log"
        self.log.write_text("", encoding="utf-8")
        for name, body in (
            ("systemctl", FAKE_SYSTEMCTL),
            ("fetch_and_deploy_gh_release", FAKE_DEPLOY),
            ("chown", FAKE_NOOP),
            ("arch_resolve", FAKE_NOOP),
        ):
            script = self.bin_dir / name
            script.write_text(body, encoding="utf-8")
            script.chmod(0o755)
        # check_for_gh_release is a shell function; provide it in the driver.
        self.driver = self.root / "driver.sh"
        self._write_driver()

    def tearDown(self):
        self._td.cleanup()

    def _write_driver(self):
        func = (
            self.func.replace(
                "/opt/actions-runner.backup", str(self.root / "actions-runner.backup")
            )
            .replace("/opt/actions-runner", str(self.runner))
            .replace("/etc/systemd/system", str(self.root / "system-dir"))
        )
        preamble = (
            "#!/usr/bin/env bash\n"
            "set -u\n"
            f'RUNNER_DIR_STUB="{self.runner}"\n'
            "export RUNNER_DIR_STUB\n"
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            "msg_info() { printf 'INFO: %s\\n' \"$*\" >&2; }\n"
            "msg_ok() { printf 'OK: %s\\n' \"$*\" >&2; }\n"
            "msg_warn() { printf 'WARN: %s\\n' \"$*\" >&2; }\n"
            "msg_error() { printf 'ERROR: %s\\n' \"$*\" >&2; }\n"
            "check_for_gh_release() { return 0; }\n"
            "APP='GitHub Self-Hosted Runner'\n"
            "sleep() { :; }\n"
        )
        self.driver.write_text(preamble + func + "\nupdate_script\n", encoding="utf-8")

    def run_update(self, **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.driver)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def _seed_registered_runner(self):
        self.runner.mkdir(parents=True, exist_ok=True)
        (self.runner / "run.sh").write_text("run\n", encoding="utf-8")
        (self.runner / ".runner").write_text("registered\n", encoding="utf-8")
        cred = self.runner / ".credentials"
        cred.write_text("secret\n", encoding="utf-8")
        cred.chmod(0o644)

    def _seed_unit_file(self):
        unit_dir = self.root / "system-dir"
        unit_dir.mkdir(parents=True, exist_ok=True)
        unit = unit_dir / "actions.runner.runner.test.service"
        unit.write_text(
            f"[Service]\nWorkingDirectory={self.runner}\n", encoding="utf-8"
        )

    def test_successful_update_restores_and_chmods_credentials(self):
        self._seed_registered_runner()
        self._seed_unit_file()
        result = self.run_update(FAKE_DEPLOY_MODE="full")
        self.assertEqual(result.returncode, 0, result.stderr)
        cred = self.runner / ".credentials"
        self.assertFalse(cred.is_symlink())
        self.assertEqual(stat.S_IMODE(cred.stat().st_mode), 0o600)
        self.assertFalse((self.root / "actions-runner.backup").exists())

    def test_symlinked_credentials_abort_before_chmod(self):
        # A workflow can symlink .credentials at an external file. Root
        # must refuse the update before backup/chmod can follow the link.
        self._seed_registered_runner()
        self._seed_unit_file()
        external = self.root / "external.txt"
        external.write_text("victim\n", encoding="utf-8")
        external.chmod(0o644)
        self.runner.joinpath(".credentials").unlink()
        self.runner.joinpath(".credentials").symlink_to(external)
        result = self.run_update(FAKE_DEPLOY_MODE="full")
        self.assertNotEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual(stat.S_IMODE(external.stat().st_mode), 0o644)
        self.assertTrue(external.is_symlink() is False)

    def test_postwipe_recovery_requires_runnable_payload(self):
        # Deploy wipes the dir then fails before placing bin/run.sh. The
        # updater restores registration files and starts the unit, but
        # must not report recovery or drop the backup while the runner
        # binary payload is absent.
        self._seed_registered_runner()
        self._seed_unit_file()
        result = self.run_update(FAKE_DEPLOY_MODE="partial")
        self.assertNotEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertNotIn("Restored and restarted", result.stdout + result.stderr)
        self.assertIn("registration backup kept", result.stderr)
        self.assertTrue(
            (self.root / "actions-runner.backup" / ".credentials").is_file()
        )

    def test_postwipe_recovery_requires_active_unit(self):
        # Payload restored but the unit never becomes active: the updater
        # polls is-active up to five times and must neither report
        # recovery nor drop the registration backup. FAKE_IS_ACTIVE_RC
        # forces every is-active call to fail.
        self._seed_registered_runner()
        self._seed_unit_file()
        result = self.run_update(FAKE_DEPLOY_MODE="inactive", FAKE_IS_ACTIVE_RC="3")
        self.assertNotEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertNotIn("Restored and restarted", result.stdout + result.stderr)
        self.assertIn("registration backup kept", result.stderr)
        self.assertTrue(
            (self.root / "actions-runner.backup" / ".credentials").is_file()
        )
        log = self.log.read_text(encoding="utf-8")
        self.assertGreaterEqual(log.count("systemctl is-active"), 5)

    def test_fake_is_active_returns_predicate_status(self):
        # The fake must mirror systemctl: inactive (rc 1) until a start
        # was logged AND the payload exists. The old fake evaluated the
        # predicate then fell through to exit 0, reporting every unit
        # active and leaving the recovery poll untestable.
        env = dict(os.environ)
        env["FAKE_LOG"] = str(self.log)
        env["RUNNER_DIR_STUB"] = str(self.runner)

        def is_active():
            return subprocess.run(
                ["bash", str(self.bin_dir / "systemctl"), "is-active", "x"],
                env=env,
            ).returncode

        self.assertNotEqual(is_active(), 0)
        listener = self.runner / "bin" / "Runner.Listener"
        listener.parent.mkdir(parents=True)
        listener.write_text("listener\n", encoding="utf-8")
        listener.chmod(0o755)
        self.assertNotEqual(is_active(), 0, "no start logged yet")
        self.log.write_text("systemctl start x\n", encoding="utf-8")
        self.assertEqual(is_active(), 0)


if __name__ == "__main__":
    unittest.main()
