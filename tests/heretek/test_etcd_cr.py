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
        swap = self.ct.index('mv -f "/opt/etcd/.${binary}.new" "/opt/etcd/${binary}"')
        self.assertLess(backup, swap)
        self.assertIn("restoring previous binaries", self.ct)
        rollback = self.ct.index('install -m 0755 "${ETCD_PREVIOUS}/${rb_binary}"')
        # The rollback helper is defined before the swap loop but only
        # invoked after it; pin the invocation ordering instead.
        self.assertLess(swap, self.ct.index("rollback_etcd_update\n  fi"))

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
        # SECONDS can advance between the loop guard and the budget
        # computation; a non-positive budget must stop the loop instead
        # of handing curl --max-time 0 (timeout disabled).
        guard = self.install.index("while ((SECONDS < ETCD_HEALTH_DEADLINE))")
        stop = self.install.index("break", guard)
        curl_at = self.install.index("curl -fsS", guard)
        self.assertLess(guard, stop)
        self.assertLess(stop, curl_at)
        self.assertIn("if ((ETCD_TIME_LEFT <= 0))", self.install)

    def test_update_replacement_transaction_recovers_on_write_failure(self) -> None:
        # Previous binaries are copied out and the new ones staged next
        # to the installed ones BEFORE the service is stopped, so a
        # copy/write failure leaves the running service untouched.
        prev = self.ct.index('cp -a "/opt/etcd/${binary}" "${ETCD_PREVIOUS}/${binary}"')
        stage = self.ct.index(
            'install -m 0755 "${ETCD_STAGED}/${binary}" "/opt/etcd/.${binary}.new"'
        )
        stop = self.ct.index("systemctl stop etcd")
        self.assertLess(prev, stop)
        self.assertLess(stage, stop)
        # Every write in the transaction is guarded; a failure rolls
        # back (previous binaries restored, service restarted) instead
        # of exiting via catch_errors with etcd stopped.
        install_lines = [
            line
            for line in self.ct.splitlines()
            if 'install -m 0755 "${ETCD_STAGED}/${binary}"' in line
        ]
        self.assertEqual(len(install_lines), 1)
        self.assertTrue(
            install_lines[0].strip().startswith("if ! install"),
            f"replacement write must be failure-guarded: {install_lines[0]!r}",
        )
        self.assertIn("rollback_etcd_update", self.ct)
        self.assertIn('install -m 0755 "${ETCD_PREVIOUS}/${rb_binary}"', self.ct)
        self.assertIn("systemctl start etcd", self.ct)

    def test_update_checks_readiness_before_deleting_previous_binaries(self) -> None:
        # Type=simple: systemctl start can succeed before etcd is ready,
        # so a bounded /health probe must pass before ETCD_TMP (holding
        # the previous binaries) is deleted; on timeout the previous
        # version is rolled back instead of reporting success.
        start = self.ct.index("systemctl start etcd")
        probe = self.ct.index("ETCD_UPDATE_HEALTHY", start)
        cleanup = self.ct.index('rm -rf "$ETCD_TMP"', probe)
        self.assertLess(probe, cleanup)
        self.assertIn("/health", self.ct)
        self.assertIn("rollback_etcd_update", self.ct[probe : cleanup + 200])

    def test_rollback_stops_replacement_before_restoring_binaries(self) -> None:
        # A started-but-unhealthy replacement must be stopped before the
        # previous binaries are restored: overwriting the binaries of a
        # running (Type=simple, Restart=on-failure retrying) replacement
        # neither applies nor stops its retry loop. The rollback helper
        # must stop etcd before the restore loop, and the readiness
        # failure path must reach that helper.
        helper_start = self.ct.index("rollback_etcd_update() {")
        helper_end = self.ct.index("exit 1", helper_start)
        helper = self.ct[helper_start:helper_end]
        stop_at = helper.index("systemctl stop etcd")
        restore_at = helper.index('install -m 0755 "${ETCD_PREVIOUS}/${rb_binary}"')
        self.assertLess(stop_at, restore_at)
        unhealthy = self.ct.index("did not become healthy within 30 seconds")
        self.assertIn("rollback_etcd_update", self.ct[unhealthy : unhealthy + 200])

    def test_update_health_probe_bounds_each_request(self) -> None:
        # The updater's own readiness probe mirrors the installer's: each
        # request is capped and a non-positive remaining budget stops the
        # loop instead of handing curl --max-time 0 (timeout disabled).
        probe = self.ct.index("ETCD_UPDATE_HEALTHY")
        self.assertIn("--connect-timeout 2", self.ct[probe:])
        self.assertIn('--max-time "${ETCD_UPDATE_MAX_TIME}"', self.ct[probe:])
        self.assertIn("if ((ETCD_UPDATE_LEFT <= 0))", self.ct[probe:])

    def test_install_overrides_upstream_update_url_for_this_fork(self) -> None:
        # customize() (misc/install.func) writes /usr/bin/update with a
        # fixed community-scripts URL; this fork's installer must
        # rewrite it to Heretek-AI so containers run this PR's updater.
        override = self.install.index("raw.githubusercontent.com/Heretek-AI/ProxmoxVE")
        self.assertIn("/usr/bin/update", self.install[override - 500 : override + 500])
        self.assertIn("ct/etcd.sh", self.install)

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
