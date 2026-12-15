#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the etcd PR (#698).

Covers: the update stopping etcd before downloading (a failed transfer
left the service stopped), extraction overwriting the installed binaries
in place (a write failure could truncate them), the catalog's missing
``etcdctl member update`` / ``member add`` steps, IPv6-only containers
producing unservable unbracketed URLs, and the unbounded health-check
curl that could defeat the 30-second polling budget. Order assertions
pin the update sequence: download, verify, stage-extract, stop, swap,
start (with rollback to the previous binaries on start failure).
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "etcd.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "etcd-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "etcd.json"


class EtcdCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_update_downloads_and_verifies_before_stopping(self) -> None:
        download = self.ct.index("curl -fsSL -o")
        checksum = self.ct.index("sha256sum -c")
        staged_extract = self.ct.index(
            'tar -xzf "${ETCD_TMP}/${ETCD_TARBALL}" -C "${ETCD_STAGED}"'
        )
        stop = self.ct.index("systemctl stop etcd")
        self.assertLess(download, stop)
        self.assertLess(checksum, stop)
        self.assertLess(staged_extract, stop)

    def test_update_extracts_to_staging_not_installed_dir(self) -> None:
        self.assertIn('local ETCD_STAGED="${ETCD_TMP}/staged"', self.ct)
        self.assertIn('[[ ! -x "${ETCD_STAGED}/${binary}" ]]', self.ct)
        self.assertNotIn("-C /opt/etcd --strip-components", self.ct)

    def test_update_keeps_previous_binaries_until_activation(self) -> None:
        backup = self.ct.index(
            'cp -a "/opt/etcd/${binary}" "${ETCD_PREVIOUS}/${binary}"'
        )
        swap = self.ct.index('install -m 0755 "${ETCD_STAGED}/${binary}"')
        self.assertLess(backup, swap)
        self.assertIn("restoring previous binaries", self.ct)
        rollback = self.ct.index('install -m 0755 "${ETCD_PREVIOUS}/${binary}"')
        self.assertLess(swap, rollback)

    def test_install_rejects_ipv6_only_hosts_before_service(self) -> None:
        self.assertIn("grep -oE '([0-9]{1,3}\\.){3}[0-9]{1,3}'", self.install)
        self.assertNotIn('ETCD_IP="127.0.0.1"', self.install)
        self.assertNotIn("hostname -I 2>/dev/null | awk", self.install)
        reject = self.install.index("IPv6-only containers are not supported")
        service = self.install.index("cat <<EOF >/etc/systemd/system/etcd.service")
        self.assertLess(reject, service)

    def test_health_check_bounds_each_request_and_total_time(self) -> None:
        self.assertIn("--connect-timeout 2", self.install)
        self.assertIn('--max-time "${ETCD_CURL_MAX_TIME}"', self.install)
        self.assertIn("ETCD_HEALTH_DEADLINE=$((SECONDS + 30))", self.install)
        self.assertIn("while ((SECONDS < ETCD_HEALTH_DEADLINE))", self.install)

    def test_catalog_documents_member_update_and_add(self) -> None:
        notes = "\n".join(
            note["text"] for note in json.loads(CATALOG.read_text())["notes"]
        )
        self.assertIn("etcdctl member list", notes)
        self.assertIn(
            "member update <member-id> --peer-urls=http://<new-IP>:2380", notes
        )
        self.assertIn(
            "member add <unique-name> --peer-urls=http://<this-IP>:2380", notes
        )
        self.assertIn("--initial-cluster-state=existing", notes)
        self.assertIn("discards this node's existing single-node store", notes)

    def test_scripts_syntax_and_catalog_valid_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
