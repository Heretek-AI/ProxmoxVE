"""Checked-in conforming fake flows prove the fixture harness end to end."""

from __future__ import annotations

import os
from pathlib import Path

from support import (
    ContractCase,
    LIBOSMOS_SHA256,
    PROTECTED_BASENAME,
    ROCM_SHA256,
    release_target,
)


FAKE_INSTALL = Path(__file__).with_name("fakes") / "libosmos-install.sh"
FAKE_UPDATE = Path(__file__).with_name("fakes") / "libosmos-update.sh"


def assert_clean_version_events(case, result):
    case.assertEqual(result.stderr, "", "successful fake flow emitted stderr")
    for binary in ("osmos-api", "osmos-serve"):
        events = [
            event
            for event in case.events()
            if event["command"] == binary and "--version" in event["argv"]
        ]
        case.assertEqual(len(events), 1, f"expected one {binary} event: {events}")
        case.assertIn("--version", events[0]["argv"])


class FakeInstallerFlowTests(ContractCase):
    def run_fake_install(self, env):
        self.assertTrue(
            FAKE_INSTALL.is_file(), f"missing fake installer: {FAKE_INSTALL}"
        )
        return self.sandbox_run(
            ["/bin/bash", str(FAKE_INSTALL)],
            env=env,
            cwd=self.sandbox,
            timeout=45,
        )

    def test_success_uses_complete_fixture_and_activates_only_after_checks(self):
        result = self.run_fake_install(self.install_fixture())
        self.assertEqual(result.returncode, 0, result.output())
        assert_clean_version_events(self, result)
        names = self.command_names()
        self.assertBefore("apt-get", "pip", names)
        self.assertAllBefore("pip", "curl")
        self.assertAllBefore("pip", "make")
        self.assertBefore("make", "systemctl", names)
        for pin in (ROCM_SHA256, LIBOSMOS_SHA256):
            self.assertTrue(
                any(
                    pin in call["stdin_preview"] and "--check" in call["argv"]
                    for call in self.calls("sha256sum")
                )
            )
        self.assertFalse(self.calls("git"))
        current = self.sandbox / "container" / "opt" / "libosmos" / "current"
        self.assertTrue(current.is_symlink())
        self.assertEqual(release_target(current).name, "v0.20.1")
        self.assertTrue((self.sandbox / "pack-installed").is_file())
        self.assertIn("osmos 0.20.1", result.output())

    def test_checksum_failure_stops_before_build_or_activation(self):
        env = self.install_fixture()
        self.rule(
            "sha256sum",
            stdin_contains=[LIBOSMOS_SHA256],
            exit=1,
            stderr="fixture checksum mismatch\n",
            repeat=True,
        )
        result = self.run_fake_install(env)
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(self.calls("sha256sum"))
        self.assertIn("fixture checksum mismatch", result.output())
        self.assertFalse(self.calls("make"))
        self.assertFalse(self.calls("systemctl"))
        self.assertFalse(
            (self.sandbox / "container" / "opt" / "libosmos" / "current").exists()
        )

    def test_build_failure_stops_before_pack_or_activation(self):
        env = self.install_fixture()
        self.rule(
            "make",
            contains=["-j"],
            action="build",
            exit=42,
            stderr="fixture compile failure\n",
            repeat=True,
        )
        result = self.run_fake_install(env)
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(self.calls("make"))
        self.assertIn("fixture compile failure", result.output())
        self.assertFalse((self.sandbox / "pack-installed").exists())
        self.assertFalse(self.calls("systemctl"))
        self.assertFalse(
            (self.sandbox / "container" / "opt" / "libosmos" / "current").exists()
        )

    def test_activation_failure_leaves_no_active_release(self):
        env = self.install_fixture()
        self.rule(
            "systemctl",
            contains=["start"],
            exit=1,
            stderr="fixture activation failure\n",
            repeat=True,
        )
        result = self.run_fake_install(env)
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(self.calls("systemctl"))
        self.assertIn("fixture activation failure", result.output())
        self.assertFalse(
            (self.sandbox / "container" / "opt" / "libosmos" / "current").exists()
        )


class FakeUpdaterFlowTests(ContractCase):
    def run_fake_update(self):
        self.assertTrue(FAKE_UPDATE.is_file(), f"missing fake updater: {FAKE_UPDATE}")
        return self.sandbox_run(
            ["/bin/bash", str(FAKE_UPDATE)],
            env=self.env,
            cwd=self.sandbox,
            timeout=45,
        )

    def snapshot(self):
        return (
            os.readlink(self.current),
            (self.base / "libosmos.env").read_bytes(),
            (self.base / "models" / PROTECTED_BASENAME).read_bytes(),
        )

    def test_success_runs_directly_and_retains_previous_release(self):
        self.update_fixture()
        result = self.run_fake_update()
        self.assertEqual(result.returncode, 0, result.output())
        assert_clean_version_events(self, result)
        target = release_target(self.current)
        self.assertEqual(target.name, "v0.20.2")
        self.assertTrue(self.previous.is_dir())
        self.assertTrue((target / "build" / "built").is_file())
        self.assertTrue((target / "configs" / "osmos1.7b.json").is_file())
        self.assertIn("osmos 0.20.2", result.output())
        self.assertFalse(self.calls("git"))
        self.assertFalse(
            any(
                call["command"] in {"pct", "pvesh", "lxc-attach"}
                for call in self.events()
            )
        )

    def test_checksum_failure_preserves_active_release_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "sha256sum",
            stdin_contains=[LIBOSMOS_SHA256],
            exit=1,
            stderr="fixture checksum mismatch\n",
            repeat=True,
        )
        result = self.run_fake_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(self.calls("sha256sum"))
        self.assertIn("fixture checksum mismatch", result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(self.calls("make"))
        self.assertFalse(
            any(
                call["command"] == "systemctl"
                and any(
                    action in call["argv"] for action in ("stop", "start", "restart")
                )
                for call in self.events()
            )
        )

    def test_build_failure_preserves_active_release_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "make",
            contains=["-j"],
            action="build-in-place",
            exit=42,
            stderr="fixture compile failure\n",
            repeat=True,
        )
        result = self.run_fake_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(self.calls("make"))
        self.assertIn("fixture compile failure", result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(
            any(
                call["command"] == "systemctl"
                and any(
                    action in call["argv"] for action in ("stop", "start", "restart")
                )
                for call in self.events()
            )
        )

    def test_activation_failure_restores_previous_symlink_config_and_service(self):
        self.update_fixture()
        before = self.snapshot()
        self.rule(
            "systemctl",
            argv=["restart", "libosmos.service"],
            exit=1,
            stderr="fixture activation failure\n",
            repeat=True,
        )
        result = self.run_fake_update()
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertIn("fixture activation failure", result.output())
        self.assertEqual(self.snapshot(), before)
        self.assertTrue(self.previous.is_dir())
        events = self.events()
        restart_indices = [
            i
            for i, call in enumerate(events)
            if call["command"] == "systemctl"
            and call["argv"] == ["restart", "libosmos.service"]
        ]
        self.assertTrue(restart_indices)
        starts_after = [
            call
            for i, call in enumerate(events)
            if i > restart_indices[0]
            and call["command"] == "systemctl"
            and "start" in call["argv"]
        ]
        self.assertTrue(
            starts_after, "previous service was not started again after restart failure"
        )
        self.assertEqual(release_target(self.current), self.previous)
        self.assertTrue(
            any(call.get("current_target") == before[0] for call in starts_after),
            "service mock did not record raw current target identifying previous release at start",
        )
