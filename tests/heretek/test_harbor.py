#!/usr/bin/env python3
"""Static contract tests for the Harbor LXC installer (issue #590) and
the CodeRabbit remediation round on PR #848.

Pin the load-bearing contracts without a Proxmox host, root, network,
or a running Harbor:

- Guest installer keeps the COMMUNITY_SCRIPTS_URL default before the
  FUNCTIONS_FILE_PATH load.
- The generated harbor-update serializes concurrent runs with flock,
  reads the staged version from docker-compose.yml independently of
  the .harbor-version marker, refuses downgrades, verifies component
  health via /api/v2.0/health, and preserves should-run intent across
  a failed update.
- Certificate SAN type is recomputed from the restored hostname, and
  the Docker certs.d directory carries ca.crt only (no client .cert).
- The frontend JSON renewal note includes the Harbor restart.
"""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
HARBOR_CT = REPO_ROOT / "ct" / "harbor.sh"
HARBOR_INSTALL = REPO_ROOT / "install" / "harbor-install.sh"
HARBOR_JSON = REPO_ROOT / "frontend" / "public" / "json" / "harbor.json"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def updater_body(inst: str) -> str:
    start = inst.index("cat <<'UPDATER_EOF'")
    body_start = inst.index("\n", start) + 1
    body_end = inst.index("\nUPDATER_EOF", body_start)
    return inst[body_start:body_end]


class TestHarborCr848(unittest.TestCase):
    def setUp(self) -> None:
        self.inst = read(HARBOR_INSTALL)
        self.updater = updater_body(self.inst)

    def test_guest_url_default_before_functions_load(self) -> None:
        default_at = self.inst.index('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-')
        load_at = self.inst.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, load_at)

    def test_updater_heredoc_is_valid_bash(self) -> None:
        with tempfile.NamedTemporaryFile(
            "w", suffix=".sh", delete=False, encoding="utf-8"
        ) as fh:
            fh.write(self.updater)
            fh.write("\n")
            name = fh.name
        try:
            proc = subprocess.run(
                ["bash", "-n", name], capture_output=True, text=True, timeout=30
            )
        finally:
            Path(name).unlink(missing_ok=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_update_serialized_with_flock_before_reading_versions(self) -> None:
        lock_at = self.updater.index('exec 9>"${install_dir}/.harbor-update.lock"')
        staged_at = self.updater.index('staged="$(grep -oP')
        marker_at = self.updater.index('marker="$(tr -d')
        self.assertLess(lock_at, staged_at)
        self.assertLess(lock_at, marker_at)
        self.assertIn("flock -n 9", self.updater)

    def test_staged_version_read_from_compose_independently_of_marker(self) -> None:
        self.assertIn(
            "goharbor/harbor-core:", self.updater.split("staged=")[1].split("\n")[0]
        )
        self.assertIn('current="${staged}"', self.updater)
        self.assertNotIn('current="$(tr -d', self.updater)

    def test_downgrade_rejected_with_staged_identified(self) -> None:
        self.assertIn('version_lt "${version}" "${staged}"', self.updater)
        self.assertIn("refusing to downgrade", self.updater)
        self.assertIn("staged files are ${staged}", self.updater)

    def test_health_requires_component_endpoint_healthy_200(self) -> None:
        self.assertGreaterEqual(self.inst.count("/api/v2.0/health"), 2)
        self.assertIn('\'"status":"healthy"\'', self.updater)
        self.assertIn('"status":"healthy"', self.inst)
        self.assertNotIn('!= "000"', self.inst)

    def test_should_run_intent_preserved_across_failed_update(self) -> None:
        self.assertIn(".harbor-should-run", self.updater)
        self.assertIn("mark_should_run", self.updater)
        self.assertIn("clear_should_run", self.updater)
        # Both inactive-service branches consult the intent.
        self.assertGreaterEqual(self.updater.count("should_run_intent"), 2)
        # A failed start in the update path records intent before exit.
        branch_at = self.updater.index('if [[ "${harbor_should_run}" -eq 1 ]]; then')
        start_at = self.updater.index("systemctl start harbor", branch_at)
        mark_at = self.updater.index("mark_should_run", start_at)
        fail_at = self.updater.index("failed to start harbor", start_at)
        self.assertLess(start_at, mark_at)
        self.assertLess(mark_at, fail_at)

    def test_repair_success_writes_marker(self) -> None:
        # Repair path and update path both record the successful version;
        # the marker alone never selects the repair path (staged does).
        self.assertGreaterEqual(
            self.updater.count('>"${install_dir}/.harbor-version"'), 3
        )
        self.assertIn('if [[ "${staged}" == "${version}" ]]', self.updater)

    def test_ip_flag_recomputed_after_hostname_restore(self) -> None:
        restored_at = self.inst.index('HARBOR_HOSTNAME_VALUE="${existing_hostname}"')
        recompute_at = self.inst.index("HARBOR_HOSTNAME_IS_IPV4=0", restored_at)
        san_at = self.inst.index("IP.1=%s", restored_at)
        self.assertLess(restored_at, recompute_at)
        self.assertLess(recompute_at, san_at)

    def test_docker_certs_d_carries_ca_only(self) -> None:
        self.assertNotIn("openssl x509 -inform PEM", self.inst)
        self.assertIn(
            'install -m 0644 "${HARBOR_DATA_DIR}/cert/ca.crt" '
            '"/etc/docker/certs.d/${HARBOR_HOSTNAME_VALUE}/ca.crt"',
            self.inst,
        )
        self.assertIn(
            'rm -f "/etc/docker/certs.d/${HARBOR_HOSTNAME_VALUE}/${HARBOR_HOSTNAME_VALUE}.cert"',
            self.inst,
        )

    def test_existing_installer_contracts_kept(self) -> None:
        self.assertIn("amd64", self.inst)
        self.assertIn("harbor-offline-installer", self.inst)
        self.assertRegex(self.inst, r"PINNED_OFFLINE_SHA256=")
        self.assertIn("443:8443", self.inst)

    def test_sonar_s4790_no_weak_hash_and_s7684_env_names(self) -> None:
        # S4790: installer and generated updater verify SHA-256, never MD5.
        self.assertNotIn("md5sum", self.inst)
        self.assertIn("sha256sum -c", self.inst)
        self.assertIn("sha256sum -c", self.updater)
        # S7684: exported env vars reaching the install script are ALL_CAPS.
        self.assertNotIn("var_harbor_hostname", self.inst)
        self.assertNotIn("var_harbor_version", self.inst)

    def test_sonar_s131_default_cases_present(self) -> None:
        # S131: both hostname gate and trace-state case have a default arm.
        self.assertIn("*)\n  ;;\nesac", self.inst)
        self.assertIn("*) ;;\nesac", self.inst)


class TestHarborFrontendJsonCr848(unittest.TestCase):
    def test_renewal_note_includes_restart(self) -> None:
        data = json.loads(read(HARBOR_JSON))
        text = " ".join(n["text"] for n in data["notes"])
        self.assertIn("re-run prepare, then run systemctl restart harbor", text)


if __name__ == "__main__":
    unittest.main()
