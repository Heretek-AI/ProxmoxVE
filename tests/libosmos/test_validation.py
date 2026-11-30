"""R3/R4: strict input grammar and fail-closed privileged-command boundary."""

from __future__ import annotations

import os
from pathlib import Path

from support import (
    ContractCase,
    HOST_SCRIPT,
    INSTALL_SCRIPT,
    UPDATE_SCRIPT,
    atomic_swap,
)


MALICIOUS_VALUES = {
    "LIBOSMOS_VERSION": (
        "v0.20.1; touch /tmp/libosmos-pwned",
        "$(touch /tmp/libosmos-pwned)",
        "../../etc/passwd",
        "v0.20.1/../../escape",
        "v0.20.1\nrm -rf /",
        "v0.20.1 --upload",
    ),
    "LIBOSMOS_PACK": (
        "osmos1.7b; touch /tmp/libosmos-pwned",
        "$(touch /tmp/libosmos-pwned)",
        "../../etc",
        "/absolute/pack",
        "osmos1.7b\nsystemctl stop libosmos",
        "osmos 1.7b",
    ),
    "LIBOSMOS_BIND": (
        "127.0.0.1; touch /tmp/libosmos-pwned",
        "$(touch /tmp/libosmos-pwned)",
        "::1",
        "localhost",
        "999.1.2.3",
        "127.0.0.1/24",
        "127.0.0.1\nsystemctl stop libosmos",
    ),
    "LIBOSMOS_PORT": (
        "8091; touch /tmp/libosmos-pwned",
        "$(touch /tmp/libosmos-pwned)",
        "../8091",
        "0",
        "65536",
        "-1",
        "8091 8092",
        "8091\nsystemctl stop libosmos",
    ),
    "LIBOSMOS_ROOT": (
        "../../etc",
        "/tmp/libosmos-root",
        "/tmp/libosmos-root/../../etc",
        "/tmp/libosmos root",
        "/tmp/libosmos-root\nrm -rf /",
    ),
    "LIBOSMOS_MODEL_DIR": (
        "../../models",
        "/etc",
        "/tmp/models/../../etc",
        "/tmp/model dir",
    ),
    "LIBOSMOS_RELEASE_DIR": (
        "../releases",
        "/etc/releases",
        "/tmp/releases/../../etc",
    ),
    "LIBOSMOS_CONTAINER_STORAGE": (
        "fast; touch /tmp/libosmos-pwned",
        "$(touch /tmp/libosmos-pwned)",
        "../storage",
        "/absolute/storage",
        "fast\npct destroy 901",
    ),
    "LIBOSMOS_CPU": ("8; touch /tmp/libosmos-pwned", "-1", "0", "8.5", "8 9"),
    "LIBOSMOS_RAM": ("65536; id", "-1", "0", "64G", "65536 1"),
    "LIBOSMOS_DISK": ("256; id", "-1", "0", "256G", "256 1"),
}


class ValidationContractTests(ContractCase):
    def protected_root(self) -> Path:
        root = self.sandbox / "container" / "opt" / "libosmos"
        root.mkdir(parents=True, exist_ok=True)
        current = root / "current"
        release = root / "releases" / "v0.20.1"
        (release / "bin").mkdir(parents=True)
        binary = release / "bin" / "osmos-api"
        binary.write_text("#!/usr/bin/env bash\nexit 0\n")
        binary.chmod(0o755)
        atomic_swap(current, release)
        return root

    def run_validator(self, path: Path, function: str, env: dict[str, str]):
        result = self.source(
            path,
            functions=(
                "source",
                "color",
                "catch_errors",
                "header_info",
                "variables",
                "start",
                "build_container",
                "description",
                "check_container_storage",
                "check_container_resources",
                "msg_info",
                "msg_ok",
                "msg_warn",
                "msg_error",
            ),
            call=function,
            extra_env=env,
        )
        self.assertRefusedBeforeMutation(result, result.output())

    def test_install_validator_rejects_every_malicious_field(self):
        self.assertTrue(
            INSTALL_SCRIPT.is_file(),
            f"missing production integration: {INSTALL_SCRIPT}",
        )
        root = self.protected_root()
        marker = self.sandbox / "injected"
        for name, values in MALICIOUS_VALUES.items():
            for value in values:
                with self.subTest(name=name, value=value):
                    before = os.readlink(root / "current")
                    result = self.run_validator(
                        INSTALL_SCRIPT,
                        "libosmos_validate_inputs",
                        {
                            "LIBOSMOS_VERSION": "v0.20.1",
                            "LIBOSMOS_PACK": "osmos1.7b",
                            "LIBOSMOS_BIND": "127.0.0.1",
                            "LIBOSMOS_PORT": "8091",
                            "LIBOSMOS_CPU": "8",
                            "LIBOSMOS_RAM": "65536",
                            "LIBOSMOS_DISK": "256",
                            "LIBOSMOS_ROOT": str(root),
                            "LIBOSMOS_CONTAINER_ROOT": str(self.sandbox / "container"),
                            "LIBOSMOS_CONTAINER_STORAGE": "fast",
                            name: value.replace("/tmp/libosmos-pwned", str(marker)),
                        },
                    )
                    self.assertEqual(os.readlink(root / "current"), before)
                    self.assertFalse(
                        marker.exists(), "shell injection payload executed"
                    )

    def test_update_validator_rejects_version_pack_bind_port_and_paths(self):
        self.assertTrue(
            UPDATE_SCRIPT.is_file(), f"missing production integration: {UPDATE_SCRIPT}"
        )
        root = self.protected_root()
        marker = self.sandbox / "injected"
        names = (
            "LIBOSMOS_VERSION",
            "LIBOSMOS_PACK",
            "LIBOSMOS_BIND",
            "LIBOSMOS_PORT",
            "LIBOSMOS_ROOT",
            "LIBOSMOS_MODEL_DIR",
            "LIBOSMOS_RELEASE_DIR",
        )
        for name in names:
            for value in MALICIOUS_VALUES[name]:
                with self.subTest(name=name, value=value):
                    before = os.readlink(root / "current")
                    result = self.run_validator(
                        UPDATE_SCRIPT,
                        "libosmos_validate_inputs",
                        {
                            "LIBOSMOS_VERSION": "v0.20.2",
                            "LIBOSMOS_PACK": "osmos1.7b",
                            "LIBOSMOS_BIND": "127.0.0.1",
                            "LIBOSMOS_PORT": "8091",
                            "LIBOSMOS_ROOT": str(root),
                            "LIBOSMOS_CONTAINER_ROOT": str(self.sandbox / "container"),
                            name: value.replace("/tmp/libosmos-pwned", str(marker)),
                        },
                    )
                    self.assertEqual(os.readlink(root / "current"), before)
                    self.assertFalse(
                        marker.exists(), "shell injection payload executed"
                    )

    def test_host_validator_rejects_storage_and_resource_injection(self):
        self.assertTrue(
            HOST_SCRIPT.is_file(), f"missing production integration: {HOST_SCRIPT}"
        )
        marker = self.sandbox / "injected"
        for name in (
            "LIBOSMOS_CONTAINER_STORAGE",
            "LIBOSMOS_CPU",
            "LIBOSMOS_RAM",
            "LIBOSMOS_DISK",
        ):
            for value in MALICIOUS_VALUES[name]:
                with self.subTest(name=name, value=value):
                    result = self.run_validator(
                        HOST_SCRIPT,
                        "libosmos_validate_inputs",
                        {
                            "LIBOSMOS_VERSION": "v0.20.1",
                            "LIBOSMOS_PACK": "osmos1.7b",
                            "LIBOSMOS_BIND": "127.0.0.1",
                            "LIBOSMOS_PORT": "8091",
                            "LIBOSMOS_CONTAINER_STORAGE": "fast",
                            "LIBOSMOS_CPU": "8",
                            "LIBOSMOS_RAM": "65536",
                            "LIBOSMOS_DISK": "256",
                            name: value.replace("/tmp/libosmos-pwned", str(marker)),
                        },
                    )
                    self.assertFalse(
                        marker.exists(), "shell injection payload executed"
                    )

    def test_validator_accepts_strict_defaults(self):
        self.assertTrue(
            INSTALL_SCRIPT.is_file(),
            f"missing production integration: {INSTALL_SCRIPT}",
        )
        result = self.source(
            INSTALL_SCRIPT,
            functions=(
                "source",
                "color",
                "catch_errors",
                "msg_info",
                "msg_ok",
                "msg_warn",
                "msg_error",
            ),
            call="libosmos_validate_inputs",
            extra_env={
                "LIBOSMOS_VERSION": "v0.20.1",
                "LIBOSMOS_PACK": "osmos1.7b",
                "LIBOSMOS_BIND": "127.0.0.1",
                "LIBOSMOS_PORT": "8091",
                "LIBOSMOS_ROOT": str(self.sandbox / "container" / "opt" / "libosmos"),
                "LIBOSMOS_CONTAINER_ROOT": str(self.sandbox / "container"),
                "LIBOSMOS_CPU": "8",
                "LIBOSMOS_RAM": "65536",
                "LIBOSMOS_DISK": "256",
            },
        )
        self.assertEqual(result.returncode, 0, result.output())
        self.assertEqual(self.events(), [])
