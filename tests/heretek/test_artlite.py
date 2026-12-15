#!/usr/bin/env python3
"""Metadata and validator coverage for the Artlite LXC installer.

Covers ct/artlite.sh host preflight (amd64 + exactly one XDNA 2 accel node,
loopback-by-default bind validation, opt-in seeding flag), the install
script's tap/source branch and service unit, and the frontend catalog entry.
No Proxmox host, NPU, or network is required.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "artlite.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "artlite-install.sh"
CATALOG_PATH = REPO_ROOT / "frontend" / "public" / "json" / "artlite.json"
SHELLCHECK = "/tmp/sc-extract/shellcheck-v0.12.0/shellcheck"


def run_bash(body: str, env: dict | None = None) -> subprocess.CompletedProcess:
    full_env = dict(os.environ)
    full_env.update({
        "ARTLITE_TEST_STUB_FUNCTIONS": "1",
        "COMMUNITY_SCRIPTS_CORE_DIR": "/nonexistent-core",
    })
    if env:
        full_env.update(env)
    return subprocess.run(
        ["bash", "-c", body], capture_output=True, text=True, env=full_env, timeout=60,
    )


def stub_ct() -> str:
    # Source the ct script with core functions stubbed out, so only the
    # Heretek validators and preflight helpers are defined.
    return (
        'header_info() { :; }; variables() { :; }; color() { :; }; '
        'catch_errors() { :; }; curl() { return 1; }; msg_ok() { printf "OK:%s\\n" "$*"; }; '
        'msg_error() { printf "ERR:%s\\n" "$*" >&2; }; '
        f'source "{CT_SCRIPT}"\n'
    )


class CatalogTests(unittest.TestCase):
    def metadata(self) -> dict:
        self.assertTrue(CATALOG_PATH.is_file(), f"missing catalog: {CATALOG_PATH}")
        return json.loads(CATALOG_PATH.read_text(encoding="utf-8"))

    def test_catalog_shape_and_resources(self):
        data = self.metadata()
        self.assertEqual(data["slug"], "artlite")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(data["categories"], [20])
        self.assertFalse(data["privileged"])
        self.assertTrue(data["updateable"])
        self.assertEqual(data["interface_port"], 8080)
        self.assertEqual(data["config_path"], "/opt/artlite/artlite.env")
        self.assertEqual(
            data["default_credentials"], {"username": None, "password": None}
        )
        method = data["install_methods"][0]
        self.assertEqual(method["script"], "ct/artlite.sh")
        res = method["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (4, 16384, 32))
        self.assertEqual(res["os"], "debian")
        self.assertEqual(res["version"], "13")
        self.assertTrue(CT_SCRIPT.is_file())
        self.assertTrue(INSTALL_SCRIPT.is_file())

    def test_catalog_matches_ct_defaults(self):
        data = self.metadata()
        res = data["install_methods"][0]["resources"]
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        for key, var in (("cpu", "var_cpu"), ("ram", "var_ram"), ("hdd", "var_disk")):
            m = re.search(rf'{var}="\$\{{{var}:-([0-9]+)\}}"', ct_text)
            self.assertIsNotNone(m, var)
            self.assertEqual(res[key], int(m.group(1)), var)
        self.assertIn('var_os="${var_os:-debian}"', ct_text)
        self.assertIn('var_version="${var_version:-13}"', ct_text)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', ct_text)

    def test_catalog_documents_passthrough_and_loopback(self):
        data = self.metadata()
        text = (
            data["description"] + " "
            + " ".join(n["text"] for n in data.get("notes", []))
        ).lower()
        for fragment in ("accel0", "gid=992", "manual", "loopback", "no api key", "router"):
            self.assertIn(fragment, text)

    def test_no_credentials_or_local_paths(self):
        raw = CATALOG_PATH.read_text(encoding="utf-8")
        install_raw = INSTALL_SCRIPT.read_text(encoding="utf-8")
        for bad in ("/home/", "/Users/", "C:\\"):
            self.assertNotIn(bad, raw)
            self.assertNotIn(bad, install_raw)


class CtScriptTests(unittest.TestCase):
    def test_first_three_lines_fixed(self):
        lines = CT_SCRIPT.read_text(encoding="utf-8").splitlines()[:3]
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("core/build.func", lines[2])

    def test_preflight_requires_pveversion(self):
        r = run_bash(stub_ct() + "artlite_preflight")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("pveversion", r.stderr + r.stdout)

    def test_preflight_requires_accel_node(self):
        # Fake host root without any accel node: PATH stub for pveversion/dpkg.
        body = (
            'pveversion() { :; }; dpkg() { printf "amd64\\n"; }; '
            + stub_ct()
            + 'ARTLITE_HOST_ROOT="$(mktemp -d)"; mkdir -p "$ARTLITE_HOST_ROOT/dev/accel"; '
              'ARTLITE_DEVICE="$ARTLITE_HOST_ROOT/dev/accel/accel0"; artlite_preflight'
        )
        r = run_bash(body)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("accel", (r.stderr + r.stdout).lower())
        self.assertIn("gid=992", r.stderr + r.stdout)

    def test_preflight_passes_with_one_node(self):
        body = (
            'pveversion() { :; }; dpkg() { printf "amd64\\n"; }; '
            + stub_ct()
            + 'ARTLITE_HOST_ROOT="$(mktemp -d)"; mkdir -p "$ARTLITE_HOST_ROOT/dev/accel"; '
              'touch "$ARTLITE_HOST_ROOT/dev/accel/accel0"; '
              'ARTLITE_DEVICE="$ARTLITE_HOST_ROOT/dev/accel/accel0"; artlite_preflight'
        )
        r = run_bash(body)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_preflight_rejects_two_nodes(self):
        body = (
            'pveversion() { :; }; dpkg() { printf "amd64\\n"; }; '
            + stub_ct()
            + 'ARTLITE_HOST_ROOT="$(mktemp -d)"; mkdir -p "$ARTLITE_HOST_ROOT/dev/accel"; '
              'touch "$ARTLITE_HOST_ROOT/dev/accel/accel0" "$ARTLITE_HOST_ROOT/dev/accel/accel1"; '
              'ARTLITE_DEVICE="$ARTLITE_HOST_ROOT/dev/accel/accel0"; artlite_preflight'
        )
        r = run_bash(body)
        self.assertNotEqual(r.returncode, 0)

    def test_bind_and_port_validators(self):
        body = stub_ct() + (
            'artlite_validate_inputs 127.0.0.1 ARTLITE_BIND && '
            'artlite_validate_inputs 8080 ARTLITE_PORT && '
            'artlite_validate_inputs yes ARTLITE_SEED_MODELS; '
            'echo rc=$?'
        )
        r = run_bash(body)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("rc=0", r.stdout)
        body_bad = stub_ct() + 'artlite_validate_inputs 999.1.1.1 ARTLITE_BIND; echo rc=$?'
        r2 = run_bash(body_bad)
        self.assertIn("rc=1", r2.stdout)
        body_port = stub_ct() + 'artlite_validate_inputs 70000 ARTLITE_PORT; echo rc=$?'
        r3 = run_bash(body_port)
        self.assertIn("rc=1", r3.stdout)

    def test_update_script_uses_generated_updater(self):
        text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("/usr/local/bin/artlite-update", text)
        self.assertIn("function update_script()", text)


class InstallScriptTests(unittest.TestCase):
    def validators(self) -> str:
        return (
            f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
        )

    def test_install_validators_default_loopback(self):
        r = run_bash(self.validators() + "artlite_validate_inputs; echo rc=$?")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("rc=0", r.stdout)

    def test_install_rejects_lan_bind_without_optin(self):
        r = run_bash(
            self.validators()
            + "export ARTLITE_BIND=192.168.1.10; artlite_validate_inputs; echo rc=$?"
        )
        self.assertIn("rc=1", r.stdout)
        r2 = run_bash(
            self.validators()
            + "export ARTLITE_BIND=192.168.1.10 ARTLITE_ALLOW_LAN=yes; artlite_validate_inputs; echo rc=$?"
        )
        self.assertIn("rc=0", r2.stdout)

    def test_install_branch_and_service_contract(self):
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("tap_pkg_install", text)
        self.assertIn("tap_pkg_update", text)
        self.assertIn("uv sync --no-dev", text)
        self.assertIn("artlite_tap_available", text)
        self.assertIn("LimitMEMLOCK=infinity", text)
        self.assertIn("SupplementaryGroups=render", text)
        self.assertIn("ARTLITE_MODELS_DIR", text)
        self.assertIn("artlite-probe", text)
        self.assertIn("libdrm-dev", text)
        self.assertIn("g++-14", text)
        # No model downloads by default.
        self.assertIn('ARTLITE_SEED_MODELS="${ARTLITE_SEED_MODELS:-no}"', text)
        self.assertIn('ARTLITE_BIND="${ARTLITE_BIND:-127.0.0.1}"', text)

    def test_shellcheck_severity_warning(self):
        exe = SHELLCHECK if Path(SHELLCHECK).is_file() else None
        if exe is None:
            import shutil
            exe = shutil.which("shellcheck")
        if exe is None:
            self.skipTest("shellcheck not installed")
        r = subprocess.run(
            [exe, "--severity=warning", "--exclude=SC1090", str(CT_SCRIPT), str(INSTALL_SCRIPT)],
            capture_output=True, text=True, timeout=120,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
