"""R3/R4: lock, side-by-side build, version gate, atomic swap, and rollback."""

from __future__ import annotations

import os
from pathlib import Path
import re

from support import (
    ContractCase,
    HOST_SCRIPT,
    LIBOSMOS_SHA256,
    LIBOSMOS_VERSION,
    PROTECTED_BASENAME,
    UPDATE_SCRIPT,
    release_target,
)


class UpdateContractTests(ContractCase):
    def run_update(self, *, env=None, args=()):
        self.assertTrue(
            UPDATE_SCRIPT.is_file(), f"missing production integration: {UPDATE_SCRIPT}"
        )
        return self.sandbox_run(
            ["/bin/bash", str(UPDATE_SCRIPT), *args],
            env=env or self.env,
            cwd=self.sandbox,
            timeout=45,
        )

    def snapshot(self):
        # Raw readlink is intentional: rollback must restore link identity, not
        # merely an equivalent path resolved against the process CWD.
        target = os.readlink(self.current)
        service = (
            self.sandbox
            / "container"
            / "etc"
            / "systemd"
            / "system"
            / "libosmos.service"
        ).read_bytes()
        config = (self.base / "libosmos.env").read_bytes()
        protected = (self.base / "models" / PROTECTED_BASENAME).read_bytes()
        return target, service, config, protected

    def assert_no_service_mutation(self) -> None:
        self.assertFalse(
            any(
                call["command"] == "systemctl"
                and any(
                    action in call["argv"] for action in ("stop", "start", "restart")
                )
                for call in self.events()
            )
        )

    def test_lock_refuses_concurrent_update_without_mutation(self):
        self.update_fixture()
        before = self.snapshot()
        lock = self.base / ".update.lock"
        with lock.open("w") as handle:
            import fcntl

            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertRegex(
            result.output().lower(), r"(lock|another update|already running|concurrent)"
        )
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(self.calls("make"))
        self.assert_no_service_mutation()

    def test_build_failure_preserves_current_service_and_previous_release(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "make",
            contains=["-j"],
            action="build-in-place",
            exit=42,
            stderr="mock compile failure\n",
            repeat=True,
        )
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertTrue(self.previous.exists())
        self.assert_no_service_mutation()

    def test_wrong_binary_version_prevents_swap_and_service_restart(self):
        self.update_fixture()
        before = self.snapshot()
        self.env["MOCK_BUILT_VERSION"] = "v9.9.9"
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertIn("osmos 9.9.9", result.output())
        self.assertEqual(self.snapshot(), before)
        self.assert_no_service_mutation()

    def test_unavailable_release_preserves_current_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "curl",
            contains=["-o"],
            exit=22,
            stderr="mock release unavailable\n",
            repeat=True,
        )
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(self.calls("make"))
        self.assert_no_service_mutation()

    def test_source_checksum_mismatch_preserves_current_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "sha256sum",
            stdin_contains=[LIBOSMOS_SHA256],
            exit=1,
            stderr="checksum FAILED\n",
            repeat=True,
        )
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(
            any(
                LIBOSMOS_SHA256 in call["stdin_preview"]
                and any(flag in call["argv"] for flag in ("-c", "--check"))
                for call in self.calls("sha256sum")
            )
        )
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(self.calls("make"))
        self.assert_no_service_mutation()

    def test_insufficient_disk_preserves_current_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "df",
            contains=[str(self.sandbox / "container")],
            exit=0,
            stdout=f"Filesystem 1K-blocks Used Available Use% Mounted on\nfixture 1048576 0 4096 99% {self.sandbox / 'container'}\n",
            repeat=True,
        )
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(self.calls("make"))
        self.assert_no_service_mutation()

    def test_missing_pack_preserves_current_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.env["LIBOSMOS_PACK"] = "missing-pack"
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assert_no_service_mutation()

    def test_unknown_version_is_not_in_the_test_pin_map_and_refuses_early(self):
        self.update_fixture()
        before = self.snapshot()
        self.env["LIBOSMOS_VERSION"] = "v9.9.9"
        self.env["MOCK_BUILT_VERSION"] = "v9.9.9"
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(self.calls("curl"))
        self.assertFalse(self.calls("make"))
        self.assert_no_service_mutation()

    def test_installed_version_is_a_successful_noop_before_download(self):
        self.update_fixture(version=LIBOSMOS_VERSION)
        before = self.snapshot()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(self.calls("curl"))
        self.assertFalse(self.calls("make"))
        self.assert_no_service_mutation()

    def test_success_builds_side_by_side_verifies_swaps_restarts_and_retains_previous(
        self,
    ):
        self.update_fixture()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.output())
        self.assertTrue(self.current.is_symlink())
        target = release_target(self.current)
        self.assertIn(self.target_version.removeprefix("v"), target.name)
        self.assertEqual(target.parent.resolve(), self.previous.parent.resolve())
        self.assertTrue(self.previous.is_dir(), "previous release was deleted")
        self.assertTrue(
            (target / "build" / "built").is_file(), "new release was not built"
        )
        self.assertIn(f"osmos {self.target_version.removeprefix('v')}", result.output())
        self.assertTrue(
            any(
                LIBOSMOS_SHA256 in call["stdin_preview"]
                and any(flag in call["argv"] for flag in ("-c", "--check"))
                for call in self.calls("sha256sum")
            )
        )
        for binary in ("osmos-api", "osmos-serve"):
            self.assertTrue(
                any(
                    call["command"] == binary and "--version" in call["argv"]
                    for call in self.events()
                ),
                f"{binary} version was not checked",
            )
        names = self.command_names()
        self.assertBefore("make", "systemctl", names)
        self.assertTrue((target / "configs" / "osmos1.7b.json").is_file())
        env = (self.base / "libosmos.env").read_text(encoding="utf-8")
        self.assertIn(f"LIBOSMOS_VERSION={self.target_version}", env)
        self.assertIn("LIBOSMOS_BIND=127.0.0.1", env)
        self.assertFalse(self.calls("git"), "archive mode must not clone or rev-parse")
        self.assertFalse(
            any(
                call["command"] in {"pct", "pvesh", "lxc-attach"}
                for call in self.events()
            ),
            "the in-container helper must run directly, not through pct exec",
        )

    def test_activation_failure_restores_previous_symlink_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "systemctl",
            argv=["restart", "libosmos.service"],
            exit=1,
            stderr="mock activation failure\n",
            repeat=True,
        )
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertTrue(self.previous.is_dir())
        self.assertTrue((self.base / "models" / PROTECTED_BASENAME).is_file())
        restarts = [
            call for call in self.calls("systemctl") if "restart" in call["argv"]
        ]
        self.assertTrue(restarts, "previous service was not restarted again")
        self.assertRegex(result.output().lower(), r"(rollback|previous|restored)")

    def test_absolute_current_link_rollback_restores_raw_identity(self):
        self.update_fixture()
        self.current.unlink()
        self.current.symlink_to(self.previous, target_is_directory=True)
        before = self.snapshot()
        self.assertEqual(release_target(self.current), self.previous)
        self.rule(
            "systemctl",
            argv=["restart", "libosmos.service"],
            exit=1,
            stderr="mock activation failure\n",
            repeat=True,
        )
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(release_target(self.current), self.previous)

    def test_post_swap_health_failure_rolls_back(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "curl",
            contains=["/health"],
            exit=22,
            stderr="mock health unavailable\n",
            repeat=True,
        )
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertTrue(self.previous.is_dir())
        self.assertTrue(
            any(
                call["command"] == "systemctl" and "restart" in call["argv"]
                for call in self.events()
            )
        )

    def test_previous_release_is_retained_across_multiple_successful_updates(self):
        self.update_fixture(version="v0.20.2")
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.output())
        second = release_target(self.current)
        self.env["LIBOSMOS_VERSION"] = "v0.20.3"
        self.env["LIBOSMOS_ARCHIVE_URL"] = "https://fixture.invalid/osmos-0.20.3.tar.gz"
        self.env["MOCK_BUILT_VERSION"] = "v0.20.3"
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.output())
        self.assertTrue(second.is_dir())
        self.assertTrue(self.previous.is_dir(), "the known-good fallback was pruned")
        self.assertNotEqual(release_target(self.current), second)

    def test_ct_update_entry_calls_helper_directly_without_a_second_lock(self):
        self.assertTrue(
            HOST_SCRIPT.is_file(), f"missing production integration: {HOST_SCRIPT}"
        )
        source = HOST_SCRIPT.read_text(encoding="utf-8")
        start = source.find("function update_script()")
        self.assertGreaterEqual(start, 0, "update_script is missing")
        end = source.find("\nfunction ", start + 1)
        if end < 0:
            end = source.find("\nstart", start)
        update = source[start : end if end >= 0 else len(source)]
        self.assertIn("libosmos-update", update)
        self.assertNotIn("pct exec", update)
        self.assertNotRegex(update, r"\bflock\b")

    def test_update_helper_is_the_single_nonblocking_flock_owner(self):
        self.assertTrue(
            UPDATE_SCRIPT.is_file(), f"missing production integration: {UPDATE_SCRIPT}"
        )
        source = UPDATE_SCRIPT.read_text(encoding="utf-8")
        executable = "\n".join(line.split("#", 1)[0] for line in source.splitlines())
        flock_lines = [
            line for line in executable.splitlines() if re.search(r"\bflock\b", line)
        ]
        self.assertEqual(len(flock_lines), 1, flock_lines)
        self.assertIn("-n", flock_lines[0])
        self.assertIn(".update.lock", source)
        self.assertNotIn("pct exec", source)
