#!/usr/bin/env python3
"""Regression tests for the CodeRabbit round on Initiative (PR #860).

initiative-update (embedded in install/initiative-install.sh) runs as
root inside the container against apt/dpkg/systemd/PostgreSQL, so the
helper is driven here with its absolute prefixes rewritten into a
temp sandbox and curl/apt-get/systemctl/dpkg/pg_dump replaced by
fakes. Covered:

  * An update whose service was inactive at helper start must still
    be restarted and pass the readiness gate before the installed
    version marker is written (no unchecked success on retry).
  * A fresh initial install (no prior package/config) keeps the
    skip-readiness path; the installer starts and probes later.
  * A persistent pre-update backup (server.env copy + PostgreSQL
    dump under /var/backups/initiative) is taken before apt runs,
    survives the helper EXIT trap, and a backup failure stops the
    update before the package manager is invoked.
  * The packaged SECRET_KEY=empty placeholder is treated as
    unconfigured while an operator-set key is kept.
  * Static contract: guest COMMUNITY_SCRIPTS_URL default, nginx
    installed before its configuration is written and restarted
    after, marker written only after the readiness gate.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_INITIATIVE = REPO_ROOT / "install" / "initiative-install.sh"

TOOLS = ("bash", "jq", "sha256sum", "curl")


def _have_tools() -> bool:
    return all(shutil.which(t) for t in TOOLS)


def extract_updater(source: str) -> str:
    marker = "cat <<'INITIATIVE_UPDATE_EOF' >/usr/local/bin/initiative-update\n"
    start = source.find(marker)
    if start < 0:
        raise AssertionError("initiative-update heredoc not found")
    start += len(marker)
    end = source.find("\nINITIATIVE_UPDATE_EOF\n", start)
    if end < 0:
        raise AssertionError("initiative-update heredoc terminator not found")
    return source[start : end + 1]


FAKE_CURL = r"""#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_STATE/calls.log"
out=""
url=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then
    out="$arg"
  fi
  prev="$arg"
  if [[ "$arg" == *"://"* ]]; then
    url="$arg"
  fi
done
case "$url" in
  *127.0.0.1:8173*)
    if [[ "${FAKE_READY:-ok}" == "ok" ]]; then
      printf '{"status":"ok"}'
    else
      printf '{"status":"starting"}'
    fi
    ;;
  *releases/latest*|*releases/tags/*)
    printf '{"tag_name":"v0.84.0","assets":[{"name":"initiative-server_0.84.0-1_amd64.deb"}]}' > "$out"
    ;;
  *_amd64.deb)
    cp "$FAKE_STATE/fake.deb" "$out"
    ;;
  *initiative-server-deb-amd64.sha256)
    printf '%s  initiative-server_0.84.0-1_amd64.deb\n' \
      "$(sha256sum "$FAKE_STATE/fake.deb" | cut -d' ' -f1)" > "$out"
    ;;
  *)
    printf 'fake\n' > "$out"
    ;;
esac
"""

FAKE_DPKG = r"""#!/usr/bin/env bash
if [[ "$*" == *"print-architecture"* ]]; then
  echo amd64
  exit 0
fi
exec /usr/bin/dpkg "$@"
"""

FAKE_DPKG_QUERY = r"""#!/usr/bin/env bash
if [[ "${FAKE_PRIOR:-0}" == "1" ]]; then
  echo "install ok installed"
  exit 0
fi
exit 1
"""

FAKE_APT_GET = r"""#!/usr/bin/env bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
exit 0
"""

FAKE_SYSTEMCTL = r"""#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_STATE/calls.log"
if [[ "$*" == *"is-active"* ]]; then
  if [[ "${FAKE_ACTIVE:-0}" == "1" ]]; then
    exit 0
  fi
  exit 3
fi
if [[ "$*" == *"restart"* && "${FAKE_RESTART_FAIL:-0}" == "1" ]]; then
  exit 1
fi
exit 0
"""

FAKE_PG_DUMP = r"""#!/usr/bin/env bash
if [[ "${FAKE_PG_FAIL:-0}" == "1" ]]; then
  echo "fake pg_dump failure" >&2
  exit 1
fi
printf 'fake-pg-dump\n'
"""

FAKE_RUNUSER = r"""#!/usr/bin/env bash
while [[ $# -gt 0 && "$1" != "--" ]]; do
  shift
done
shift
exec "$@"
"""

FAKE_SLEEP = "#!/usr/bin/env bash\nexit 0\n"


class InitiativeUpdateSandbox(unittest.TestCase):
    """Drive initiative-update in a temp sandbox with faked tools."""

    def setUp(self) -> None:
        if not _have_tools():
            self.skipTest("required tools missing")
        self.tmp = Path(tempfile.mkdtemp(prefix="initiative-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.state = self.tmp / "state"
        self.bin = self.tmp / "bin"
        self.home = self.tmp / "home"
        for directory in (self.state, self.bin, self.home):
            directory.mkdir(parents=True)
        (self.state / "fake.deb").write_bytes(b"fake initiative deb\n")
        (self.state / "calls.log").write_text("")

        self.server_env = self.tmp / "etc" / "initiative" / "server.env"
        self.server_env.parent.mkdir(parents=True)
        self.backup_root = self.tmp / "var" / "backups" / "initiative"

        fakes = {
            "curl": FAKE_CURL,
            "dpkg": FAKE_DPKG,
            "dpkg-query": FAKE_DPKG_QUERY,
            "apt-get": FAKE_APT_GET,
            "systemctl": FAKE_SYSTEMCTL,
            "pg_dump": FAKE_PG_DUMP,
            "runuser": FAKE_RUNUSER,
            "sleep": FAKE_SLEEP,
        }
        for name, body in fakes.items():
            path = self.bin / name
            path.write_text(body)
            path.chmod(0o755)

        source = INSTALL_INITIATIVE.read_text(encoding="utf-8")
        helper = extract_updater(source)
        helper = helper.replace("/etc/initiative/server.env", str(self.server_env))
        helper = helper.replace("/var/backups/initiative", str(self.backup_root))
        # Sandbox adaptation only: the test user cannot chown to
        # root/initiative; ownership flags are not under test here.
        helper = helper.replace(
            "install -m 0640 -o root -g initiative", "install -m 0640"
        )
        self.helper_path = self.tmp / "initiative-update"
        self.helper_path.write_text(helper)
        self.helper_path.chmod(0o755)
        self.env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ.get('PATH', '')}",
            "FAKE_STATE": str(self.state),
            "HOME": str(self.home),
        }

    def run_helper(self, **extra_env: str):
        env = {**self.env, **extra_env}
        return subprocess.run(
            ["bash", str(self.helper_path), "latest"],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    def seed_prior_install(self) -> None:
        self.server_env.write_text(
            "SECRET_KEY=operator-secret\n"
            "DATABASE_URL=postgresql+asyncpg://initiative:pw@127.0.0.1:5432/initiative\n"
        )

    def marker_path(self) -> Path:
        return self.home / ".initiative"

    def calls_log(self) -> str:
        return (self.state / "calls.log").read_text()

    def backup_files(self) -> list[Path]:
        if not self.backup_root.exists():
            return []
        return sorted(p for p in self.backup_root.rglob("*") if p.is_file())

    def test_update_retry_inactive_service_requires_readiness(self) -> None:
        self.seed_prior_install()
        result = self.run_helper(FAKE_PRIOR="1", FAKE_ACTIVE="0", FAKE_READY="starting")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.marker_path().exists())
        self.assertIn("apt-get", self.calls_log())

    def test_update_inactive_prior_install_restarts_then_succeeds(self) -> None:
        self.seed_prior_install()
        result = self.run_helper(FAKE_PRIOR="1", FAKE_ACTIVE="0", FAKE_READY="ok")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.marker_path().read_text().strip(), "0.84.0")
        self.assertIn("systemctl restart initiative-server", self.calls_log())

    def test_fresh_install_skips_readiness_gate(self) -> None:
        result = self.run_helper(FAKE_PRIOR="0", FAKE_ACTIVE="0", FAKE_READY="starting")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.marker_path().read_text().strip(), "0.84.0")

    def test_was_active_update_still_requires_readiness(self) -> None:
        self.seed_prior_install()
        result = self.run_helper(FAKE_PRIOR="1", FAKE_ACTIVE="1", FAKE_READY="starting")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.marker_path().exists())

    def test_backup_failure_stops_before_apt(self) -> None:
        self.seed_prior_install()
        result = self.run_helper(
            FAKE_PRIOR="1", FAKE_ACTIVE="1", FAKE_READY="ok", FAKE_PG_FAIL="1"
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("apt-get", self.calls_log())
        self.assertFalse(self.marker_path().exists())

    def test_successful_update_retains_persistent_backup(self) -> None:
        self.seed_prior_install()
        result = self.run_helper(FAKE_PRIOR="1", FAKE_ACTIVE="1", FAKE_READY="ok")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        files = self.backup_files()
        self.assertTrue(files, "expected a retained pre-update backup")
        contents = [p.read_text(errors="replace") for p in files]
        self.assertTrue(
            any("operator-secret" in c for c in contents),
            "backup must contain a copy of server.env",
        )
        self.assertTrue(
            any("fake-pg-dump" in c for c in contents),
            "backup must contain the PostgreSQL dump",
        )


class InitiativeCr860StaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_INITIATIVE.read_text(encoding="utf-8")
        cls.helper = extract_updater(cls.install)

    def test_guest_repository_default_before_contract_load(self) -> None:
        lines = self.install.splitlines()
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            lines,
        )
        self.assertLess(
            self.install.index("COMMUNITY_SCRIPTS_URL="),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        self.assertNotIn("core/build.func", self.install)

    def test_nginx_dependency_and_restart_after_config(self) -> None:
        deps_at = self.install.index("apt-get install -y")
        deps_end = self.install.index('msg_ok "Installed Dependencies"', deps_at)
        self.assertIn("nginx", self.install[deps_at:deps_end])
        self.assertIn("/etc/nginx/sites-available", self.install)
        write_at = self.install.index("/etc/nginx/sites-available/initiative")
        restart_at = self.install.index("systemctl restart nginx")
        self.assertLess(write_at, restart_at)

    def test_backup_before_apt_and_marker_after_gate(self) -> None:
        dump_at = self.helper.index("pg_dump")
        apt_at = self.helper.index("apt-get install")
        self.assertLess(dump_at, apt_at)
        self.assertIn("/var/backups/initiative", self.helper)
        gate_at = self.helper.index("did not become ready after the update")
        marker_at = self.helper.index("${HOME:-/root}/.initiative")
        self.assertLess(gate_at, marker_at)

    def test_secret_key_placeholder_treated_as_unconfigured(self) -> None:
        guard_lines = [
            line
            for line in self.install.splitlines()
            if line.startswith("if [[ -f /etc/initiative/server.env ]]")
            and "SECRET_KEY" in line
        ]
        self.assertEqual(len(guard_lines), 1, guard_lines)
        guard = guard_lines[0].strip()
        self.assertTrue(guard.startswith("if "))
        self.assertTrue(guard.endswith("; then"))
        condition = guard[3 : -len("; then")]

        tmp = Path(tempfile.mkdtemp(prefix="initiative-secret-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        env_file = tmp / "server.env"
        condition = condition.replace("/etc/initiative/server.env", str(env_file))
        harness = f"if {condition}; then echo keep; else echo generate; fi\n"
        cases = (
            ("SECRET_KEY=empty\n", "generate"),
            ("SECRET_KEY=operator-set-key\n", "keep"),
            ("SECRET_KEY=\n", "generate"),
            (None, "generate"),
        )
        for content, expected in cases:
            with self.subTest(content=content):
                if content is None:
                    env_file.unlink(missing_ok=True)
                else:
                    env_file.write_text(content, encoding="utf-8")
                result = subprocess.run(
                    ["bash", "-c", harness],
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(result.stdout.strip(), expected)


if __name__ == "__main__":
    unittest.main()
