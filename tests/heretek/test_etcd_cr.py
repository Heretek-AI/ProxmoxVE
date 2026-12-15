#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the etcd PR (#698).

Covers: the update stopping etcd before downloading (a failed transfer
left the service stopped), extraction overwriting the installed binaries
in place (a write failure could truncate them), the catalog's missing
``etcdctl member update`` / ``member add`` steps, IPv6-only containers
producing unservable unbracketed URLs, and the unbounded health-check
curl that could defeat the 30-second polling budget. Order assertions
pin the update sequence: download, verify, stage-extract, stop, swap,
start (with rollback to the previous binaries on start failure). The
order assertions anchor on the executed activation stop (after the
"Stopping etcd Service" message), not the first ``systemctl stop etcd``
in the file, which is inside the rollback helper. Rollback behavior is
also exercised behaviorally: a failed restore must retain the saved
previous binaries instead of deleting them, and the update readiness
probe must accept a TLS-only client listener.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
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
        # Anchor on the executed activation stop after the "Stopping"
        # message: the first "systemctl stop etcd" in the file is inside
        # rollback_etcd_update, so an unanchored index would keep passing
        # even if the activation stop were deleted.
        stopping = self.ct.index('msg_info "Stopping etcd Service"')
        stop = self.ct.index("systemctl stop etcd", stopping)
        swap = self.ct.index('mv -f "/opt/etcd/.${binary}.new" "/opt/etcd/${binary}"')
        self.assertLess(download, stop)
        self.assertLess(checksum, stop)
        self.assertLess(staged_extract, stop)
        self.assertLess(stop, swap)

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
        # Sonar S5332: probe the 0.0.0.0 listener via loopback, and keep
        # the completion/healthy banners scheme-less (host:port only).
        self.assertIn('"http://127.0.0.1:2379/health"', self.install)
        self.assertNotIn('"http://${ETCD_IP}:2379/health"', self.install)
        self.assertNotIn("healthy on http://", self.install)
        self.assertNotIn("http://${IP}:2379${CL}", self.ct)

    def test_update_replacement_transaction_recovers_on_write_failure(self) -> None:
        # Previous binaries are copied out and the new ones staged next
        # to the installed ones BEFORE the service is stopped, so a
        # copy/write failure leaves the running service untouched.
        prev = self.ct.index('cp -a "/opt/etcd/${binary}" "${ETCD_PREVIOUS}/${binary}"')
        stage = self.ct.index(
            'install -m 0755 "${ETCD_STAGED}/${binary}" "/opt/etcd/.${binary}.new"'
        )
        # Anchor on the executed activation stop (see the downloads test):
        # staging must precede that stop, and that stop must precede the
        # swap. The rollback helper's own stop is checked separately in
        # test_rollback_stops_replacement_before_restoring_binaries.
        stopping = self.ct.index('msg_info "Stopping etcd Service"')
        stop = self.ct.index("systemctl stop etcd", stopping)
        swap = self.ct.index('mv -f "/opt/etcd/.${binary}.new" "/opt/etcd/${binary}"')
        self.assertLess(prev, stop)
        self.assertLess(stage, stop)
        self.assertLess(stop, swap)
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

    def _run_rollback(self, install_fails: bool):
        # Extract rollback_etcd_update and run it against a fake tree:
        # previous binaries saved, new binaries installed, systemctl and
        # (optionally failing) install stubbed.
        match = re.search(r"(rollback_etcd_update\(\) \{.*?\n  \})", self.ct, re.S)
        self.assertIsNotNone(match, "rollback_etcd_update() not found in ct/etcd.sh")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        opt_etcd = root / "opt" / "etcd"
        opt_etcd.mkdir(parents=True)
        # Production keeps ETCD_PREVIOUS under ETCD_TMP: placing it
        # beside etcd-tmp let a regression that deletes
        # ${ETCD_TMP}/previous after a failed restore pass the
        # retention test, and modeling the successful restore against
        # an empty directory never checked deletion of a directory
        # that holds backups.
        etcd_tmp = root / "etcd-tmp"
        etcd_tmp.mkdir()
        previous = etcd_tmp / "previous"
        previous.mkdir()
        for name in ("etcd", "etcdctl", "etcdutl"):
            (previous / name).write_text(f"prev-{name}\n", encoding="utf-8")
            (opt_etcd / name).write_text(f"new-{name}\n", encoding="utf-8")
        call_log = root / "calls.log"
        call_log.touch()
        helper = match.group(1).replace("/opt/etcd", str(opt_etcd))
        script = root / "run-rollback.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "set -e\n"
            f'ETCD_PREVIOUS="{previous}"\n'
            f'ETCD_TMP="{etcd_tmp}"\n'
            f'CALL_LOG="{call_log}"\n'
            'msg_info() { echo "INFO: $*"; }\n'
            'msg_warn() { echo "WARN: $*" >&2; }\n'
            'msg_error() { echo "ERROR: $*" >&2; }\n'
            'systemctl() { echo "systemctl $*" >>"$CALL_LOG"; }\n'
            "install() {\n"
            '  echo "install $*" >>"$CALL_LOG"\n'
            '  [[ "${FAKE_INSTALL_FAIL:-0}" == "1" ]] && return 1\n'
            '  command install "$@"\n'
            "}\n" + helper + "\nrollback_etcd_update\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        env["FAKE_INSTALL_FAIL"] = "1" if install_fails else "0"
        result = subprocess.run(
            ["/bin/bash", str(script)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
            check=False,
        )
        return result, root, opt_etcd, previous, etcd_tmp, call_log

    def test_rollback_retains_saved_binaries_when_restore_fails(self) -> None:
        # A failed restore write must not be suppressed and followed by
        # unconditional cleanup: the saved previous binaries stay in
        # ETCD_TMP, the recovery location is reported, and the update
        # exits non-zero without claiming a restart of a restored set.
        result, _root, opt_etcd, previous, etcd_tmp, call_log = self._run_rollback(
            install_fails=True
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("retained at", result.stderr)
        self.assertIn(str(previous), result.stderr)
        self.assertTrue(etcd_tmp.is_dir())
        self.assertTrue((previous / "etcd").is_file())
        self.assertEqual((previous / "etcd").read_text(encoding="utf-8"), "prev-etcd\n")
        self.assertEqual((opt_etcd / "etcd").read_text(encoding="utf-8"), "new-etcd\n")
        calls = call_log.read_text(encoding="utf-8")
        self.assertIn("systemctl stop etcd", calls)
        self.assertNotIn("systemctl start etcd", calls)

    def test_rollback_deletes_saved_binaries_only_after_restore(self) -> None:
        result, _root, opt_etcd, _previous, etcd_tmp, call_log = self._run_rollback(
            install_fails=False
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse(etcd_tmp.exists())
        for name in ("etcd", "etcdctl", "etcdutl"):
            self.assertEqual(
                (opt_etcd / name).read_text(encoding="utf-8"), f"prev-{name}\n"
            )
        self.assertIn("systemctl start etcd", call_log.read_text(encoding="utf-8"))
        self.assertIn("previous binaries restored", result.stderr)

    def test_update_health_probe_accepts_tls_only_client_listener(self) -> None:
        # Operators may make the client listener TLS-only. The plain-HTTP
        # probe alone could never pass there, so every retry rolled back a
        # healthy replacement. The probe must also try HTTPS (skipping
        # verification: the operator's CA is unknown to the container) and
        # accept an authentication rejection (401/403 when client
        # certificates are required) as proof the listener is up. An
        # explicit 503 is etcd reporting unhealthy (no leader / failed
        # range read), so readiness must reject it - accepting any
        # non-000 code made the updater delete the previous binaries
        # while etcd reported unhealthy.
        probe = self.ct.index("ETCD_UPDATE_HEALTHY")
        body = self.ct[probe:]
        http_at = body.index('"http://127.0.0.1:2379/health"')
        https_at = body.index('"https://127.0.0.1:2379/health"')
        self.assertLess(http_at, https_at)
        self.assertIn("--insecure", body)
        self.assertIn("%{http_code}", body)
        acceptance = body[body.index("if [[", body.index("%{http_code}")) :]
        self.assertIn('"401"', acceptance)
        self.assertIn('"403"', acceptance)
        self.assertNotIn('"503"', acceptance)
        self.assertNotIn('!= "000"', acceptance)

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
