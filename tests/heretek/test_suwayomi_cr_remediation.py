#!/usr/bin/env python3
"""Regression tests for Suwayomi installer (#746 CodeRabbit).

Covers PRRT_kwDOT3k7I87EVIEy: on rollback the previous JAR must be
restored with the replacement process stopped first and the
previously active service restarted afterwards. The old trap
restored the JAR while the replacement kept running and
service_stopped=0 suppressed the restart.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "suwayomi.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "suwayomi-install.sh"


def updater_body(install: str) -> str:
    start = install.index("cat <<'EOF' >/usr/local/bin/suwayomi-update")
    return install[start : install.index("\nEOF\n", start)]


class SuwayomiCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.updater = updater_body(cls.install)

    def test_failed_release_check_exits_nonzero(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        # 0 = update, 1 = current; any other checker status must propagate.
        self.assertIn("gh_rc", update)
        self.assertIn('exit "${gh_rc}"', update)
        self.assertLess(
            update.index('exit "${gh_rc}"'),
            update.index('[[ "${gh_rc}" -eq 0 ]]'),
        )

    def test_updater_serializes_with_persistent_lock(self) -> None:
        self.assertIn("exec 9>/var/lock/suwayomi-update.lock", self.updater)
        self.assertIn("flock -n 9", self.updater)
        self.assertLess(
            self.updater.index("flock -n 9"),
            self.updater.index("Suwayomi-Server.jar.new"),
        )
        # Lock file must never be unlinked while fd 9 holds it.
        self.assertNotIn("rm -f /var/lock/suwayomi-update.lock", self.updater)

    def test_previous_jar_retained_until_activation_succeeds(self) -> None:
        jar = "Suwayomi-Server.jar"
        # Backup taken before the swap replaces the installed jar.
        self.assertLess(
            self.updater.index(f"cp -a /opt/suwayomi/{jar} /opt/suwayomi/{jar}.prev"),
            self.updater.index(f'mv -f "/opt/suwayomi/{jar}.new"'),
        )
        # Startup is confirmed (removed) before rollback is disarmed and
        # the backup discarded: poll index sits between swap and cleanup.
        poll = self.updater.rindex("is-active")
        self.assertGreater(
            poll, self.updater.index(f'{jar}.new" "/opt/suwayomi/{jar}"')
        )
        self.assertLess(poll, self.updater.rindex("swapped=0"))
        self.assertLess(poll, self.updater.index(f"rm -f /opt/suwayomi/{jar}.prev"))
        # Failure path restores the backup before recording success.
        self.assertIn(
            f"mv -f /opt/suwayomi/{jar}.prev /opt/suwayomi/{jar}", self.updater
        )

    def test_rollback_stops_replacement_before_restore_and_restarts(self) -> None:
        # Static order: stop -> mv prev -> start inside the trap, and
        # the not-ready path must not pre-set service_stopped=1.
        trap = self.updater[
            self.updater.index("rollback_on_failure() {") : self.updater.index(
                "trap rollback_on_failure EXIT"
            )
        ]
        stop_at = trap.index("systemctl stop suwayomi")
        restore_at = trap.index(
            "mv -f /opt/suwayomi/Suwayomi-Server.jar.prev "
            "/opt/suwayomi/Suwayomi-Server.jar"
        )
        # Rollback may restart only a service that was active before the
        # update: the restart flag comes from was_active, never an
        # unconditional service_stopped=1 (which would start a service
        # the operator had deliberately stopped).
        mark_at = trap.index('service_stopped="${was_active}"', restore_at)
        self.assertNotIn("service_stopped=1", trap)
        start_at = trap.index("systemctl start suwayomi", mark_at)
        self.assertLess(stop_at, restore_at)
        self.assertLess(restore_at, mark_at)
        self.assertLess(mark_at, start_at)
        # Normal commit path unchanged: service_stopped cleared after
        # the successful start, swapped=0 only after the poll.
        self.assertIn("systemctl start suwayomi\n  service_stopped=0", self.updater)
        not_ready = self.updater[self.updater.index("did not stay running") :]
        self.assertNotIn("service_stopped=1", not_ready.split("swapped=0")[0])

    def _run_updater(self, script, env, opt, log):
        # Shared by both rollback behaviour tests: run the extracted
        # updater, fail on hang, and assert the previous JAR content
        # was restored. Returns (output, systemctl call log).
        proc = subprocess.Popen(
            ["bash", str(script)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            env=env,
        )
        try:
            out, _ = proc.communicate(timeout=60)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, _ = proc.communicate()
            self.fail(f"updater hung (interrupt never fired): {out}")
        jar_now = (opt / "Suwayomi-Server.jar").read_text(encoding="utf-8")
        calls = log.read_text(encoding="utf-8") if log.exists() else ""
        self.assertEqual(jar_now, "old-jar\n", out + calls)
        return out, calls

    def test_rollback_restarts_previous_release_behavior(self) -> None:
        # Behaviour: extract the updater heredoc body, retarget
        # /opt/suwayomi and the lock at temp paths, fake
        # systemctl/curl/jq/sleep, and SIGTERM the updater during the
        # startup poll (after swap+start). The EXIT trap must stop
        # the replacement, restore the previous JAR and restart it,
        # leaving JAR and process state agreeing on the OLD release.
        # The fake systemctl records which JAR content the running
        # process loaded: a start stamps the currently installed JAR
        # content into FAKE_RUNNING; a stop clears it. The pre-fix
        # trap left the replacement running after restoring the old
        # JAR, so FAKE_RUNNING would still hold the NEW jar content
        # while the file held the old one -- a mismatch the assertion
        # catches. (A plain active/inactive flag cannot: any later
        # start would just re-mark it active.)
        fake_systemctl = r"""#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$FAKE_LOG"
case "$*" in
  *is-active*)
    n=0; [[ -f "$FAKE_COUNT" ]] && n=$(cat "$FAKE_COUNT")
    n=$((n + 1)); printf '%s' "$n" >"$FAKE_COUNT"
    if [[ -f "$FAKE_RUNNING" && "$n" -eq 1 ]]; then exit 0; fi
    exit 1 ;;
  *stop*) rm -f "$FAKE_RUNNING"; exit 0 ;;
  *start*) cat "$FAKE_JAR" >"$FAKE_RUNNING" 2>/dev/null || : >"$FAKE_RUNNING"; exit 0 ;;
  *) exit 0 ;;
esac
"""
        fake_jq = "#!/usr/bin/env bash\ncat >/dev/null\nprintf 'v9.9.9\\n'\n"
        fake_curl = r"""#!/usr/bin/env bash
out='' url=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == *"api.github.com"* ]]; then
  printf '{"tag_name":"v9.9.9"}\n'; exit 0
fi
if [[ "$out" == *Checksums* ]]; then
  d="$(dirname "$out")"; jar="$(ls "$d"/*.jar 2>/dev/null | head -n 1)"
  printf '%s  %s\n' "$(sha256sum "$jar" | awk '{print $1}')" "$(basename "$jar")" >"$out"
  exit 0
fi
printf 'new-jar\n' >"$out"
"""
        fake_sleep = (
            '#!/usr/bin/env bash\nkill -TERM "$PPID" 2>/dev/null || true\nexit 0\n'
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            opt = root / "opt-suwayomi"
            opt.mkdir(parents=True)
            (opt / "Suwayomi-Server.jar").write_text("old-jar\n", encoding="utf-8")
            bindir = root / "bin"
            bindir.mkdir()
            log = root / "systemctl.log"
            active = root / "running"
            active.write_text("old-jar\n", encoding="utf-8")
            count = root / "is-active.count"
            for name, body in (
                ("systemctl", fake_systemctl),
                ("jq", fake_jq),
                ("curl", fake_curl),
                ("sleep", fake_sleep),
            ):
                p = bindir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)
            # Drop the leading `cat <<'EOF' ...` line of the heredoc.
            body = self.updater.split("\n", 1)[1]
            body = body.replace("/opt/suwayomi", str(opt))
            body = body.replace(
                "/var/lock/suwayomi-update.lock", str(root / "upd.lock")
            )
            script = root / "updater.sh"
            script.write_text(body, encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["FAKE_LOG"] = str(log)
            env["FAKE_RUNNING"] = str(active)
            env["FAKE_JAR"] = str(opt / "Suwayomi-Server.jar")
            env["FAKE_COUNT"] = str(count)
            env["HOME"] = str(root)
            out, calls = self._run_updater(script, env, opt, log)
            # The running process must be the restored previous
            # release: it loaded the old JAR content and is running.
            self.assertTrue(active.exists(), f"nothing running: {calls}")
            self.assertEqual(
                active.read_text(encoding="utf-8"),
                "old-jar\n",
                f"running process is not the restored release: {calls}",
            )
            lines = calls.splitlines()
            stops = [i for i, l in enumerate(lines) if l.endswith("stop suwayomi")]
            starts = [i for i, l in enumerate(lines) if l.endswith("start suwayomi")]
            self.assertTrue(stops and starts, calls)
            # Replacement was started, then stopped, then the previous
            # release restarted: last start follows the last stop.
            self.assertGreater(max(starts), max(stops), calls)

    def test_rollback_leaves_stopped_service_stopped(self) -> None:
        # Behaviour: same harness as the active-service case, but the
        # service is NOT running before the update (was_active=0) and the
        # updater is interrupted right after the JAR swap (injected TERM
        # after the swap mv; with was_active=0 there is no startup poll
        # to interrupt). Rollback must restore the previous JAR and
        # leave the service stopped -- no `systemctl start`. Pre-fix the
        # trap set service_stopped=1 unconditionally and started it.
        fake_systemctl = r"""#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$FAKE_LOG"
case "$*" in
  *is-active*) exit 1 ;;
  *stop*) rm -f "$FAKE_RUNNING"; exit 0 ;;
  *start*) cat "$FAKE_JAR" >"$FAKE_RUNNING" 2>/dev/null || : >"$FAKE_RUNNING"; exit 0 ;;
  *) exit 0 ;;
esac
"""
        fake_jq = "#!/usr/bin/env bash\ncat >/dev/null\nprintf 'v9.9.9\\n'\n"
        fake_curl = r"""#!/usr/bin/env bash
out='' url=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == *"api.github.com"* ]]; then
  printf '{"tag_name":"v9.9.9"}\n'; exit 0
fi
if [[ "$out" == *Checksums* ]]; then
  d="$(dirname "$out")"; jar="$(ls "$d"/*.jar 2>/dev/null | head -n 1)"
  printf '%s  %s\n' "$(sha256sum "$jar" | awk '{print $1}')" "$(basename "$jar")" >"$out"
  exit 0
fi
printf 'new-jar\n' >"$out"
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            opt = root / "opt-suwayomi"
            opt.mkdir(parents=True)
            (opt / "Suwayomi-Server.jar").write_text("old-jar\n", encoding="utf-8")
            bindir = root / "bin"
            bindir.mkdir()
            log = root / "systemctl.log"
            running = root / "running"  # absent: service stopped before update
            for name, body in (
                ("systemctl", fake_systemctl),
                ("jq", fake_jq),
                ("curl", fake_curl),
                ("sleep", "#!/usr/bin/env bash\nexit 0\n"),
            ):
                p = bindir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)
            body = self.updater.split("\n", 1)[1]
            body = body.replace("/opt/suwayomi", str(opt))
            body = body.replace(
                "/var/lock/suwayomi-update.lock", str(root / "upd.lock")
            )
            swap = (
                f'mv -f "{opt}/Suwayomi-Server.jar.new" "{opt}/Suwayomi-Server.jar"\n'
            )
            self.assertIn(swap, body)
            body = body.replace(swap, swap + "kill -TERM $$\n", 1)
            script = root / "updater.sh"
            script.write_text(body, encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["FAKE_LOG"] = str(log)
            env["FAKE_RUNNING"] = str(running)
            env["FAKE_JAR"] = str(opt / "Suwayomi-Server.jar")
            env["HOME"] = str(root)
            out, calls = self._run_updater(script, env, opt, log)
            self.assertFalse(
                running.exists(), f"rollback started a stopped service: {calls}"
            )
            self.assertNotIn("start suwayomi", calls)

    def test_sonar_s5332_s6506_scheme_less_banner_and_https_curls(self) -> None:
        # shell:S5332: banner is scheme-less host:port (plain HTTP on
        # 4567). shell:S6506: bootstrap + updater curls pin HTTPS
        # proto and redirects.
        self.assertNotIn("http://${IP}:4567", self.ct)
        self.assertIn("${IP}:4567", self.ct)
        self.assertIn("--proto '=https' --proto-redir '=https'", self.ct)
        self.assertIn("--proto '=https' --proto-redir '=https'", self.install)
        self.assertNotIn("NOSONAR", self.ct)
        self.assertNotIn("NOSONAR", self.install)

    def test_syntax(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
