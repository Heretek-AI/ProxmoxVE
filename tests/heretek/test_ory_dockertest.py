#!/usr/bin/env python3
"""Regression tests for the Ory Dockertest LXC installer (issue #424).

Ory Dockertest is a Go integration-test library, not a daemon or CLI, so the
installer contract is intentionally honest:
  * the ct script's first three lines stay fixed and NSAPP is pinned after
    ``variables()`` so the hyphenated slug matches the install script;
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install ory-dockertest`` with a pin variable defaulting to
    4.0.1 (the formula-pinned version) and the per-package release base,
    failing closed until the release is published;
  * Docker Engine (core ``setup_docker``) and the Go toolchain (core
    ``setup_go`` using the packaged go.mod's go directive) are provisioned;
  * there is no systemd unit, no listening socket, no generated secret and
    no editable config file (tap port 18132 is reserved-only);
  * install and update gate on a bounded probe (timeout 15 docker info plus
    timeout 300 offline vendored ``ory-dockertest verify``) and the updater
    pins the exact version, rolls back core conditionally on activation,
    and re-probes the rolled-back version.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the ct script, installer
and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "ory-dockertest-install.sh"
CT = REPO_ROOT / "ct" / "ory-dockertest.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "ory-dockertest.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions whose
    bodies contain heredoc templates intact.
    """
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}() {{"))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


def restricted_path_with(tmp: Path, *names: str) -> str:
    """Directory exposing only symlinks to the named host tools."""
    bindir = tmp / "path-bin"
    bindir.mkdir(parents=True, exist_ok=True)
    for name in names:
        target = shutil.which(name)
        assert target is not None, f"required host tool not found: {name}"
        link = bindir / name
        if not link.exists():
            link.symlink_to(target)
    return str(bindir)


class OryDockertestInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(
        self, script: str, env: dict | None = None
    ) -> subprocess.CompletedProcess:
        full_env = dict(os.environ)
        if env:
            full_env.update(env)
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            env=full_env,
            timeout=60,
        )

    # --- behavioral: version validator --------------------------------

    def test_version_validation_accepts_exact_and_rejects_latest_or_traversal(
        self,
    ) -> None:
        fn = _extract_function(self.installer, "ory_dockertest_version_valid")
        valid = ["4.0.1", "4.0.0", "4.0.0-beta.1", "10.20.30", "1.2.3-rc_4"]
        invalid = [
            "latest",
            "Latest",
            "",
            "4..0.1",
            "4/0/1",
            "4.0.1;id",
            "4.0.1 $(id)",
            "a b",
            "-4.0.1",
            "..",
            "x" * 65,
        ]
        lines = [
            "while IFS= read -r v; do",
            '  if ory_dockertest_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi',
            "done",
        ]
        script = fn + "\n" + "\n".join(lines)
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = proc.stdout.splitlines()
        for version in valid:
            self.assertIn(f"OK {version}", out)
        for version in invalid:
            self.assertIn(f"BAD {version}", out)

    # --- behavioral: bounded Docker probe -----------------------------

    def test_docker_ready_is_bounded_and_honours_command_status(self) -> None:
        fn = _extract_function(self.installer, "ory_dockertest_docker_ready")
        self.assertIn("timeout 15 docker info", fn)
        self.assertIn("command -v docker", fn)
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            bindir = tmp / "bin"
            bindir.mkdir()
            docker = bindir / "docker"
            docker.write_text(
                '#!/bin/sh\n[ "${1:-}" = "info" ] || exit 2\nexit "${FAKE_DOCKER_STATUS:-0}"\n',
                encoding="utf-8",
            )
            docker.chmod(0o755)
            path = restricted_path_with(tmp, "timeout") + os.pathsep + str(bindir)
            script = (
                f'PATH="{path}"\n'
                + fn
                + "\nif ory_dockertest_docker_ready; then echo READY; else echo DOWN; fi\n"
            )
            ok = self.run_bash(script)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn("READY", ok.stdout)
            down = self.run_bash(script, env={"FAKE_DOCKER_STATUS": "1"})
            self.assertEqual(down.returncode, 0, down.stderr)
            self.assertIn("DOWN", down.stdout)

    # --- behavioral: package verification probe -----------------------

    def test_verify_package_checks_module_and_runs_bounded_verify(self) -> None:
        fn = _extract_function(self.installer, "ory_dockertest_verify_package")
        self.assertIn('"$ORY_DOCKERTEST_BIN" path', fn)
        self.assertIn(
            'ORY_DOCKERTEST_GOCACHE="$ORY_DOCKERTEST_CACHE_DIR" timeout 300', fn
        )
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            module = tmp / "module"
            (module / "vendor").mkdir(parents=True)
            (module / "go.mod").write_text(
                "module github.com/ory/dockertest/v4\n\ngo 1.25.5\n", encoding="utf-8"
            )
            (module / "vendor" / "modules.txt").write_text("", encoding="utf-8")
            fake_ory = tmp / "ory-dockertest"
            fake_ory.write_text(
                """#!/bin/sh
case "${1:-}" in
  path)
    printf '%s\\n' "$FAKE_MODULE_DIR"
    ;;
  verify)
    printf '%s\\n' "${ORY_DOCKERTEST_GOCACHE:-}" >"$FAKE_VERIFY_LOG"
    exit "${FAKE_VERIFY_STATUS:-0}"
    ;;
esac
exit 2
""",
                encoding="utf-8",
            )
            fake_ory.chmod(0o755)
            fake_go = tmp / "go"
            fake_go.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_go.chmod(0o755)
            fake_docker = tmp / "docker"
            fake_docker.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_docker.chmod(0o755)
            path = restricted_path_with(tmp, "timeout", "mkdir")
            # Put the fake go/docker on the same PATH directory.
            bindir = Path(path)
            (bindir / "go").symlink_to(fake_go)
            (bindir / "docker").symlink_to(fake_docker)
            cache = tmp / "cache"
            log = tmp / "verify.log"
            base = (
                f'PATH="{path}"\n'
                f'ORY_DOCKERTEST_BIN="{fake_ory}"\n'
                f'ORY_DOCKERTEST_CACHE_DIR="{cache}"\n'
                f'FAKE_MODULE_DIR="{module}"\n'
                f'FAKE_VERIFY_LOG="{log}"\n'
                "export FAKE_MODULE_DIR FAKE_VERIFY_LOG\n"
                + fn
                + "\nif ory_dockertest_verify_package; then echo VERIFIED; else echo FAILED; fi\n"
            )
            ok = self.run_bash(base)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn("VERIFIED", ok.stdout)
            self.assertEqual(log.read_text(encoding="utf-8").strip(), str(cache))

            verify_fail = self.run_bash(base, env={"FAKE_VERIFY_STATUS": "1"})
            self.assertEqual(verify_fail.returncode, 0, verify_fail.stderr)
            self.assertIn("FAILED", verify_fail.stdout)

            # Missing vendored modules.txt fails before running verify.
            (module / "vendor" / "modules.txt").unlink()
            missing = self.run_bash(base)
            self.assertEqual(missing.returncode, 0, missing.stderr)
            self.assertIn("FAILED", missing.stdout)

    def test_wait_for_ready_waits_for_docker_then_verifies(self) -> None:
        fn = _extract_function(self.installer, "ory_dockertest_wait_for_ready")
        self.assertIn("deadline=$((SECONDS + 120))", fn)
        self.assertIn("sleep 3", fn)
        self.assertIn("ory_dockertest_docker_ready", fn)
        self.assertIn("ory_dockertest_verify_package", fn)

        success_script = (
            "sleep() { echo SLEPT; }\n"
            "ory_dockertest_docker_ready() { return 0; }\n"
            "ory_dockertest_verify_package() { echo VERIFY; return 0; }\n"
            + fn
            + "\nif ory_dockertest_wait_for_ready; then echo READY; else echo DOWN; fi\n"
        )
        ok = self.run_bash(success_script)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("READY", ok.stdout)
        self.assertIn("VERIFY", ok.stdout)
        self.assertNotIn("SLEPT", ok.stdout)

        # Force the deadline branch without real sleeping: fake sleep advances
        # SECONDS past the 120s deadline so the loop exits once and fails.
        timeout_script = (
            "sleep() { SECONDS=$((SECONDS + 200)); }\n"
            "ory_dockertest_docker_ready() { return 1; }\n"
            "ory_dockertest_verify_package() { echo VERIFY; return 0; }\n"
            + fn
            + "\nif ory_dockertest_wait_for_ready; then echo READY; else echo DOWN; fi\n"
        )
        down = self.run_bash(timeout_script)
        self.assertEqual(down.returncode, 0, down.stderr)
        self.assertIn("DOWN", down.stdout)
        self.assertNotIn("VERIFY", down.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_version_override(self) -> None:
        self.assertIn('NSAPP="ory-dockertest"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_ory_dockertest_version=", self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn("Docker-in-LXC", self.ct)

    def test_ct_update_uses_pinned_version_conditional_rollback_and_probe(self) -> None:
        self.assertIn('ORY_DOCKERTEST_VERSION_PIN="4.0.1"', self.ct)
        self.assertIn(
            'tap_pkg_update ory-dockertest "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("ory-dockertest-latest", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback ory-dockertest", self.ct)
        self.assertIn("releases-shaped manifest", self.ct)
        # verify call in update path + rollback path + definition.
        self.assertGreaterEqual(self.ct.count("ory_dockertest_wait_for_ready"), 3)

    def test_no_agent_ready_or_banner_or_machine_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'ORY_DOCKERTEST_VERSION="${ORY_DOCKERTEST_VERSION:-${var_ory_dockertest_version:-4.0.1}}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install ory-dockertest "$ORY_DOCKERTEST_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("ory-dockertest-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=ory-dockertest", self.installer)
        self.assertIn("ln -sf", self.installer)
        self.assertIn(
            'readonly ORY_DOCKERTEST_BIN="/usr/local/bin/ory-dockertest"',
            self.installer,
        )

    def test_go_toolchain_and_docker_provisioned_with_bounded_probe(self) -> None:
        self.assertIn("setup_docker", self.installer)
        self.assertIn("systemctl enable --now docker", self.installer)
        self.assertIn('module_dir="$("$ORY_DOCKERTEST_BIN" path)"', self.installer)
        self.assertIn("grep -m1 '^go ' \"$module_dir/go.mod\"", self.installer)
        self.assertIn(
            'GO_VERSION="$ORY_DOCKERTEST_GO_VERSION" setup_go', self.installer
        )
        self.assertIn(
            'ORY_DOCKERTEST_CACHE_DIR="/var/cache/ory-dockertest/gocache"',
            self.installer,
        )
        self.assertIn(
            'ORY_DOCKERTEST_GOCACHE="$ORY_DOCKERTEST_CACHE_DIR" timeout 300',
            self.installer,
        )
        self.assertIn("timeout 15 docker info", self.installer)
        self.assertIn("ory_dockertest_wait_for_ready", self.installer)
        self.assertIn('"$ORY_DOCKERTEST_BIN" verify', self.installer)

    def test_no_service_listening_port_or_generated_secrets(self) -> None:
        # Library-only installer: no app service unit, no secrets/config.
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("ory-dockertest.service", text, name)
            self.assertNotIn("ExecStart=", text, name)
            self.assertNotIn("EnvironmentFile=", text, name)
            self.assertNotIn("openssl rand", text, name)
            self.assertNotIn("setup_postgresql", text, name)
            self.assertNotIn("PG_DB_", text, name)
            self.assertNotIn("http://", text, name)
        self.assertNotIn("systemctl enable -q ory-dockertest", self.installer)
        meta_text = META.read_text(encoding="utf-8")
        self.assertIn("no listening port", meta_text.lower())
        self.assertIn("reserved-only", meta_text.lower())

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["name"], "Ory Dockertest")
        self.assertEqual(self.meta["slug"], "ory-dockertest")
        self.assertEqual(self.meta["categories"], [3, 20])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        # Assigned tap port (reserved-only: the library opens no socket;
        # notes explain that nothing listens on it).
        self.assertEqual(self.meta["interface_port"], 18132)
        self.assertEqual(
            self.meta["documentation"], "https://github.com/ory/dockertest"
        )
        self.assertEqual(self.meta["website"], "https://github.com/ory/dockertest")
        self.assertEqual(
            self.meta["config_path"],
            "/opt/ory-dockertest/current/share/ory-dockertest/module",
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/ory-dockertest.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertEqual(self.meta["categories"], [3, 20])
        notes = "\n".join(note["text"] for note in self.meta["notes"]).lower()
        for needle in (
            "18132",
            "reserved-only",
            "no listening port",
            "docker",
            "go",
            "nesting",
            "apache-2.0",
            "4.0.1",
            "tap_pkg_update",
            "library",
            "no default credentials",
            "no secrets",
        ):
            self.assertIn(needle, notes, needle)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning", "error", "success"})

    def test_catalog_resources_match_ct_defaults(self) -> None:
        resources = self.meta["install_methods"][0]["resources"]
        for key, var in (("cpu", "var_cpu"), ("ram", "var_ram"), ("hdd", "var_disk")):
            match = re.search(rf'{var}="\$\{{{var}:-([0-9]+)\}}"', self.ct)
            self.assertIsNotNone(match, var)
            self.assertEqual(resources[key], int(match.group(1)), var)


if __name__ == "__main__":
    unittest.main()
