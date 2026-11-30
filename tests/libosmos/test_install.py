"""R2/R4: in-container install ordering, pins, pack capacity, and service."""

from __future__ import annotations

import json

from support import (
    ContractCase,
    INSTALL_SCRIPT,
    LIBEVT_COMMIT,
    LIBOSMOS_SHA256,
    LIBOSMOS_VERSION,
    ROCM_SHA256,
    ROCM_VERSION,
)


class InstallContractTests(ContractCase):
    def install_env(self, **extra):
        """Every install scenario starts from the complete success fixture."""
        return self.install_fixture(**extra)

    def run_install(self, env):
        self.assertTrue(
            INSTALL_SCRIPT.is_file(),
            f"missing production integration: {INSTALL_SCRIPT}",
        )
        return self.sandbox_run(
            ["/bin/bash", str(INSTALL_SCRIPT)],
            env=env,
            cwd=self.sandbox,
            timeout=45,
        )

    def assert_no_install_activation(self) -> None:
        self.assertFalse(
            (self.sandbox / "container" / "opt" / "libosmos" / "current").exists()
        )
        self.assertFalse((self.sandbox / "pack-installed").exists())
        self.assertFalse(
            (
                self.sandbox
                / "container"
                / "etc"
                / "systemd"
                / "system"
                / "libosmos.service"
            ).exists()
        )
        self.assertFalse(self.calls("systemctl"))

    def test_success_orders_dependencies_pins_build_version_pack_and_service(self):
        result = self.run_install(self.install_env())
        self.assertEqual(result.returncode, 0, result.output())
        names = self.command_names()
        self.assertBefore("apt", "pip", names)
        self.assertAllBefore("pip", "curl")
        self.assertAllBefore("pip", "make")
        self.assertBefore("curl", "make", names)
        self.assertBefore("make", "systemctl", names)
        self.assertAllBefore("apt", "systemctl")
        apt_args = self.calls("apt")[0]["argv"]
        for package in ("python3", "python3-venv", "build-essential", "git", "cmake"):
            self.assertTrue(any(package in arg for arg in apt_args), apt_args)
        venv_creations = [
            call
            for call in self.calls("python3")
            if "-m" in call["argv"] and "venv" in call["argv"]
        ]
        self.assertTrue(venv_creations, "venv was never created")
        self.assertTrue(
            any(".venv" in arg for call in venv_creations for arg in call["argv"]),
            venv_creations,
        )
        venv_dir = self.sandbox / "container" / "opt" / "libosmos" / ".venv"
        self.assertTrue((venv_dir / "bin" / "pip").exists(), "venv pip missing")
        self.assertTrue((venv_dir / "bin" / "python3").exists(), "venv python missing")
        pip_calls = self.calls("pip") + self.calls("pip3")
        self.assertTrue(pip_calls, "no pip call was recorded")
        venv_index = self.command_names().index("python3")
        pip_index = min(
            i for i, name in enumerate(self.command_names()) if name in {"pip", "pip3"}
        )
        self.assertLess(venv_index, pip_index, "pip ran before venv creation")
        self.assertTrue(
            any("huggingface_hub" in " ".join(call["argv"]) for call in pip_calls)
        )
        downloads = self.calls("curl")
        self.assertTrue(
            any(
                f"gfx1151-{ROCM_VERSION}" in " ".join(call["argv"])
                for call in downloads
            ),
            downloads,
        )
        self.assertTrue(
            any("osmos-0.20.1.tar.gz" in " ".join(call["argv"]) for call in downloads),
            downloads,
        )
        checksum_calls = self.calls("sha256sum")
        for pin in (ROCM_SHA256, LIBOSMOS_SHA256):
            self.assertTrue(
                any(
                    pin in call["stdin_preview"]
                    and any(flag in call["argv"] for flag in ("-c", "--check"))
                    for call in checksum_calls
                ),
                f"checksum pin was not supplied on stdin: {pin}",
            )
        builds = self.calls("make")
        self.assertTrue(builds, "no build was attempted")
        build_argv = [argument for call in builds for argument in call["argv"]]
        for target in ("lib/libosmos.a", "lib/libosmos_hip.a", "serve", "api"):
            self.assertIn(
                target, build_argv, f"explicit build target missing: {target}"
            )
        for call in builds:
            self.assertEqual(call["env"].get("HIP_ARCH"), "gfx1151", call)
            self.assertIn(ROCM_VERSION, call["env"].get("ROCM", ""), call)
        self.assertFalse(self.calls("git"), "archive mode must not clone or rev-parse")
        self.assertEqual(
            (self.sandbox / "staging" / "third_party" / "libevt" / ".fixture-commit")
            .read_text(encoding="utf-8")
            .strip(),
            LIBEVT_COMMIT,
        )
        self.assertIn("osmos 0.20.1", result.output())
        for binary in ("osmos-api", "osmos-serve"):
            self.assertTrue(
                any(
                    call["command"] == binary and "--version" in call["argv"]
                    for call in self.events()
                ),
                f"{binary} --version was never executed",
            )
        pack_calls = [
            call
            for call in self.calls("python3")
            if "tools/install/osmos_install.py" in " ".join(call["argv"])
        ]
        self.assertTrue(pack_calls, "pack installer was never executed")
        pack_argv = pack_calls[0]["argv"]
        self.assertIn("--no-build", pack_argv)
        self.assertIn("--models", pack_argv)
        self.assertIn("osmos1.7b", pack_argv)
        self.assertIn(".venv", pack_calls[0]["env"].get("VIRTUAL_ENV", ""))
        self.assertIn(".venv/bin", pack_calls[0]["env"].get("PATH", ""))
        self.assertTrue(
            any(
                call["command"] == "systemctl"
                and any(
                    action in call["argv"]
                    for action in ("start", "restart", "enable", "daemon-reload")
                )
                for call in self.calls("systemctl")
            ),
            self.calls("systemctl"),
        )
        self.assertNotIn("--serve", json.dumps(self.events()))
        self.assertNotIn("--upgrade", json.dumps(self.events()))

    def test_rocm_checksum_mismatch_leaves_no_release_or_service(self):
        env = self.install_env()
        self.rule(
            "sha256sum",
            stdin_contains=[ROCM_SHA256],
            exit=1,
            stderr=f"{ROCM_SHA256}: FAILED\n",
            repeat=True,
        )
        result = self.run_install(env)
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(
            any(
                ROCM_SHA256 in call["stdin_preview"] for call in self.calls("sha256sum")
            )
        )
        self.assertFalse(self.calls("make"))
        self.assert_no_install_activation()

    def test_source_checksum_mismatch_leaves_no_release_or_service(self):
        env = self.install_env()
        self.rule(
            "sha256sum",
            stdin_contains=[LIBOSMOS_SHA256],
            exit=1,
            stderr=f"{LIBOSMOS_SHA256}: FAILED\n",
            repeat=True,
        )
        result = self.run_install(env)
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertTrue(
            any(
                LIBOSMOS_SHA256 in call["stdin_preview"]
                and any(flag in call["argv"] for flag in ("-c", "--check"))
                for call in self.calls("sha256sum")
            )
        )
        self.assertFalse(self.calls("make"))
        self.assert_no_install_activation()

    def test_archive_mode_uses_bundled_libevt_without_git_rev_parse(self):
        result = self.run_install(self.install_env())
        self.assertEqual(result.returncode, 0, result.output())
        self.assertFalse(
            any(
                call["command"] == "git"
                and any(part in call["argv"] for part in ("rev-parse", "submodule"))
                for call in self.events()
            )
        )
        self.assertEqual(
            (self.sandbox / "staging" / "third_party" / "libevt" / ".fixture-commit")
            .read_text(encoding="utf-8")
            .strip(),
            LIBEVT_COMMIT,
        )

    def test_build_failure_leaves_no_active_release_or_service(self):
        env = self.install_env()
        self.rule(
            "make",
            contains=["-j"],
            action="build",
            exit=42,
            stderr="mock compile failure\n",
            repeat=True,
        )
        result = self.run_install(env)
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertFalse(self.calls("systemctl"))
        self.assert_no_install_activation()

    def test_wrong_binary_version_prevents_pack_install_and_activation(self):
        result = self.run_install(self.install_env(MOCK_BUILT_VERSION="v9.9.9"))
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertIn("osmos 9.9.9", result.output())
        self.assertFalse((self.sandbox / "pack-installed").exists())
        self.assert_no_install_activation()

    def test_unknown_pack_refuses_before_dependencies_or_download(self):
        result = self.run_install(self.install_env(LIBOSMOS_PACK="does-not-exist"))
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertEqual(self.events(), [])
        self.assert_no_install_activation()

    def test_pack_capacity_counts_fetch_derived_rocm_source_build_and_headroom(self):
        env = self.install_env()
        # 12 GiB fetched input + 20 GiB derived output + 2 GiB ROCm + 2 GiB
        # source + 4 GiB build + 8 GiB safety = 48 GiB (plus a one-byte patch).
        self.pack_manifest(available_gib=40)
        result = self.run_install(env)
        self.assertNotEqual(result.returncode, 0, result.output())
        self.assertRegex(result.output().lower(), r"(capacity|disk|space)")
        self.assertFalse(
            any(call["command"] in {"apt", "curl", "make"} for call in self.events())
        )
        self.assert_no_install_activation()

    def test_real_manifest_shape_is_accepted_with_sufficient_capacity(self):
        env = self.install_env()
        self.pack_manifest(available_gib=64)
        result = self.run_install(env)
        self.assertEqual(result.returncode, 0, result.output())

    def test_generated_unit_is_standalone_loopback_default_and_bounded(self):
        result = self.run_install(self.install_env())
        self.assertEqual(result.returncode, 0, result.output())
        unit_path = (
            self.sandbox
            / "container"
            / "etc"
            / "systemd"
            / "system"
            / "libosmos.service"
        )
        self.assertTrue(unit_path.is_file(), result.output())
        unit = unit_path.read_text(encoding="utf-8")
        for fragment in (
            "[Unit]",
            "[Service]",
            "[Install]",
            "WantedBy=multi-user.target",
            "ExecStart=/opt/libosmos/current/bin/osmos-api",
            "EnvironmentFile=/opt/libosmos/libosmos.env",
            "TimeoutStopSec=300",
            "LimitNOFILE=65535",
            "Restart=on-failure",
            "${LIBOSMOS_PACK:-osmos1.7b}",
            "${LIBOSMOS_BIND:-127.0.0.1}",
            "${LIBOSMOS_PORT:-8091}",
            "127.0.0.1",
            "8091",
            "osmos1.7b",
        ):
            self.assertIn(fragment, unit)
        self.assertIn("--host", unit)
        self.assertIn("--port", unit)
        self.assertIn("${LIBOSMOS_BIND", unit)
        self.assertIn("${LIBOSMOS_PORT", unit)
        self.assertIn("${LIBOSMOS_PACK", unit)
        self.assertNotIn("--serve", unit)
        self.assertNotIn("--upgrade", unit)
        self.assertNotIn("/home/john/", unit)
        self.assertNotIn("0.0.0.0", unit)
        env = (
            self.sandbox / "container" / "opt" / "libosmos" / "libosmos.env"
        ).read_text(encoding="utf-8")
        for fragment in (
            "LIBOSMOS_BIND=127.0.0.1",
            "LIBOSMOS_PORT=8091",
            "LIBOSMOS_PACK=osmos1.7b",
        ):
            self.assertIn(fragment, env)

    def test_runtime_scripts_do_not_reference_workstation_checkout(self):
        self.assertTrue(
            INSTALL_SCRIPT.is_file(),
            f"missing production integration: {INSTALL_SCRIPT}",
        )
        source = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("/home/john/", source)
        self.assertNotIn("review/libosmos", source)
