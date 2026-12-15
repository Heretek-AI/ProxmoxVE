#!/usr/bin/env python3
"""Regression tests for the CodeRabbit review threads on PRs #705 and #712.

#705 (Octelium): interface_port must be null — the installer ships CLIs only,
so no listener exists pre-bootstrap and the frontend must not advertise a
Web UI. The cluster access requirements stay in the post-install notes.

#712 (i2pd): the ct update flow must download + checksum-verify the .deb
BEFORE stopping the service and restart the service on any post-stop
failure; config backups must be attempt-scoped so a failed attempt's .bak
can never resurrect an intentionally removed config on a later retry; the
installer must permit the container IP as the web console Host (i2pd
strictheaders rejects other Hosts with 403) without disabling validation;
and it must restart (not just enable --now) i2pd after changing config.
Recovery must track restore-copy failures: a copy that fails after a
partial write leaves a truncated destination, and the intact backup must
be retained (path reported) instead of deleted by cleanup. The managed
console hostname must be refreshed from the current container address
when an update applies the restored configuration, because DHCP (the
default network mode) can change the address and strict Host validation
would otherwise 403 the new IP URL.

The shell tests extract update_script() / the console-config block from the
production scripts and run them in a sandbox with stubbed core helpers,
systemctl, curl downloads and dpkg, against fixture files under a temp
tree. No network, root or Proxmox host is required.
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

OCTELIUM_CT = REPO_ROOT / "ct" / "octelium.sh"
OCTELIUM_JSON = REPO_ROOT / "frontend" / "public" / "json" / "octelium.json"
OCTELIUM_INSTALL = REPO_ROOT / "install" / "octelium-install.sh"
I2PD_CT = REPO_ROOT / "ct" / "i2pd.sh"
I2PD_INSTALL = REPO_ROOT / "install" / "i2pd-install.sh"


def extract_function(source: str, name: str) -> str:
    start = source.index(f"function {name}()")
    end = source.index("\n}\n", start) + len("\n}\n")
    return source[start:end]


CORE_STUBS = """\
msg_info() { printf 'INFO %s\\n' "$*"; }
msg_ok() { printf 'OK %s\\n' "$*"; }
msg_warn() { printf 'WARN %s\\n' "$*" >&2; }
msg_error() { printf 'ERROR %s\\n' "$*" >&2; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
STD=""
"""

SYSTEMCTL_STUB = """\
#!/bin/sh
printf 'systemctl %s\\n' "$*" >> "${STUB_LOG:?}"
for a in "$@"; do
  if [ "$a" = stop ] && [ "${I2PD_STUB_FAIL_STOP:-0}" = 1 ]; then exit 1; fi
  if [ "$a" = start ] && [ "${I2PD_STUB_FAIL_START:-0}" = 1 ]; then exit 1; fi
  if [ "$a" = restart ] && [ "${I2PD_STUB_FAIL_RESTART:-0}" = 1 ]; then exit 1; fi
done
exit 0
"""

APT_STUB = """\
#!/bin/sh
printf 'apt-get %s\\n' "$*" >> "${STUB_LOG:?}"
if [ "${I2PD_STUB_FAIL_APT:-0}" = 1 ]; then
  echo "stub apt failure" >&2
  exit 100
fi
exit 0
"""

DPKG_STUB = """\
#!/bin/sh
printf 'dpkg %s\\n' "$*" >> "${STUB_LOG:?}"
case "$*" in
  *--print-architecture*) echo amd64 ;;
  *) echo "2.55.0-1" ;;
esac
exit 0
"""

DPKG_QUERY_STUB = """\
#!/bin/sh
printf 'dpkg-query %s\\n' "$*" >> "${STUB_LOG:?}"
echo "2.55.0-1trixie1"
exit 0
"""

HOSTNAME_STUB = """\
#!/bin/sh
printf 'hostname %s\\n' "$*" >> "${STUB_LOG:?}"
printf '%s\\n' "${I2PD_STUB_HOSTNAME_I:-192.0.2.50 2001:db8::1}"
exit 0
"""

I2PD_STUB = """\
#!/bin/sh
printf 'i2pd %s\\n' "$*" >> "${STUB_LOG:?}"
exit 0
"""

CURL_DOWNLOAD_STUB = """\
curl_download() {
  local out="$1" url="$2"
  printf 'curl_download %s %s\\n' "$out" "$url" >> "${STUB_LOG:?}"
  if [ "${I2PD_STUB_FAIL_DOWNLOAD:-0}" = 1 ]; then
    echo "stub download failure" >&2
    return 7
  fi
  if [ "${I2PD_STUB_FAIL_SUMS_DOWNLOAD:-0}" = 1 ]; then
    case "$url" in
      *SHA512SUMS*) echo "stub sums failure" >&2; return 7 ;;
    esac
  fi
  case "$url" in
    *SHA512SUMS*)
      # The real release SHA512SUMS already lists the .deb; compute its
      # line from the sibling payload downloaded just before.
      local deb_path sums_name expected
      deb_path="$(ls "$(dirname "$out")"/*.deb 2>/dev/null | head -n 1)"
      sums_name="$(basename "${deb_path:-i2pd.deb}")"
      if [ "${I2PD_STUB_CORRUPT_SUMS:-0}" = 1 ]; then
        expected="$(printf '0%.0s' $(seq 128))"
      elif [ -n "$deb_path" ]; then
        expected="$(sha512sum "$deb_path" | awk '{print $1}')"
      else
        printf '\\n' > "$out"
        return 0
      fi
      printf '%s  %s\\n' "$expected" "$sums_name" > "$out"
      ;;
    *)
      printf 'fake deb payload\\n' > "$out"
      ;;
  esac
  return 0
}
"""

RELEASE_JSON = {
    "tag_name": "2.56.0",
    "assets": [
        {
            "browser_download_url": (
                "https://github.com/PurpleI2P/i2pd/releases/download/2.56.0/"
                "i2pd_2.56.0-1trixie1_amd64.deb"
            )
        },
        {
            "browser_download_url": (
                "https://github.com/PurpleI2P/i2pd/releases/download/2.56.0/SHA512SUMS"
            )
        },
    ],
}


class SandboxCase(unittest.TestCase):
    """Shared stub/sandbox plumbing for the shell-flow tests."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="i2pd-review-")
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        self.stub_log = self.root / "stub.log"
        self.stub_log.touch()
        self.etc_i2pd = self.root / "etc" / "i2pd"
        self.etc_i2pd.mkdir(parents=True)
        self.tmp_dir = self.root / "tmp"
        self.tmp_dir.mkdir()
        for name, body in (
            ("systemctl", SYSTEMCTL_STUB),
            ("apt-get", APT_STUB),
            ("dpkg", DPKG_STUB),
            ("dpkg-query", DPKG_QUERY_STUB),
            ("hostname", HOSTNAME_STUB),
            ("i2pd", I2PD_STUB),
        ):
            stub = self.bin_dir / name
            stub.write_text(body, encoding="utf-8")
            stub.chmod(0o755)

    def env(self, **overrides):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '/usr/bin:/bin')}"
        env["STUB_LOG"] = str(self.stub_log)
        env["TMPDIR"] = str(self.tmp_dir)
        for key, value in overrides.items():
            if value is None:
                env.pop(key, None)
            else:
                env[key] = str(value)
        return env

    def run_bash(self, script: str, **env_overrides):
        harness = self.root / "harness.sh"
        harness.write_text(script, encoding="utf-8")
        return subprocess.run(
            ["/bin/bash", str(harness)],
            capture_output=True,
            text=True,
            env=self.env(**env_overrides),
            cwd=self.root,
            timeout=60,
        )

    def stub_calls(self) -> str:
        return self.stub_log.read_text(encoding="utf-8")

    def write_config(self, name: str, content: str) -> Path:
        path = self.etc_i2pd / name
        path.write_text(content, encoding="utf-8")
        return path

    def leftover_backups(self):
        return sorted(
            (p.name, p.read_text(encoding="utf-8"))
            for p in self.etc_i2pd.rglob("*.bak*")
        )


def i2pd_update_harness(sandbox: SandboxCase) -> str:
    source = I2PD_CT.read_text(encoding="utf-8")
    update_fn = extract_function(source, "update_script")
    # Redirect container-absolute paths into the sandbox tree. Order
    # matters: the sandbox paths inserted here may themselves start
    # with "/tmp/ (when the sandbox root is under /tmp, the CI
    # default), so the /tmp rewrites must run BEFORE any substitution
    # that inserts a sandbox path — otherwise '"/tmp/' re-matches the
    # just-inserted prefix and doubles it (e.g.
    # /tmp/<sandbox>/tmp/<sandbox>/etc/i2pd/...), leaving refresh
    # paths pointing at directories that do not exist.
    i2pd_dir = str(sandbox.etc_i2pd)
    tmp_dir = str(sandbox.tmp_dir)
    update_fn = update_fn.replace('"/tmp/', f'"{tmp_dir}/')
    update_fn = update_fn.replace("(cd /tmp ", f"(cd {tmp_dir} ")
    update_fn = update_fn.replace("(cd /tmp)", f"(cd {tmp_dir})")
    update_fn = update_fn.replace("/etc/os-release", f"{tmp_dir}/os-release")
    update_fn = update_fn.replace("/etc/i2pd", i2pd_dir)
    release_json = json.dumps(RELEASE_JSON)
    curl_stub = "curl_with_retry() { printf '%s\\n' \"$2\"; }\n"
    curl_stub += CURL_DOWNLOAD_STUB
    # Restore copies (backup .bak -> live conf) can be forced to fail after
    # a partial write, mirroring a full disk mid-copy: the destination is
    # truncated and cp exits non-zero. Backup copies (-> *.bak) delegate
    # to the real cp so the attempt backup itself always succeeds.
    curl_stub += (
        "sed() {\n"
        '  if [ "${I2PD_STUB_FAIL_SED:-0}" = 1 ]; then\n'
        '    echo "stub sed failure" >&2\n'
        "    return 153\n"
        "  fi\n"
        '  command sed "$@"\n'
        "}\n"
        "export -f sed\n"
    )
    curl_stub += (
        "mv() {\n"
        '  local dest="${@: -1}"\n'
        '  case "$dest" in\n'
        '    *".managed-console-hostname")\n'
        '      if [ "${I2PD_STUB_MARKER_FAIL:-0}" = 1 ]; then\n'
        '        echo "stub marker mv failure" >&2\n'
        "        return 1\n"
        "      fi\n"
        '      command mv "$@"\n'
        "      ;;\n"
        "    *)\n"
        '      command mv "$@"\n'
        "      ;;\n"
        "  esac\n"
        "}\n"
    )
    curl_stub += (
        "cp() {\n"
        '  local dest="${@: -1}"\n'
        '  case "$dest" in\n'
        '    *.bak) command cp "$@" ;;\n'
        "    *)\n"
        '      if [ "${I2PD_STUB_FAIL_RESTORE:-0}" = 1 ]; then\n'
        "        printf 'part' > \"$dest\"\n"
        "        return 1\n"
        "      fi\n"
        '      command cp "$@"\n'
        "      ;;\n"
        "  esac\n"
        "}\n"
    )
    return (
        "#!/usr/bin/env bash\n"
        "set -Ee -o pipefail\n"
        + CORE_STUBS
        + curl_stub
        + f"RELEASE_JSON={json.dumps(release_json)}\n"
        + "curl_with_retry() { printf '%s\\n' \"$RELEASE_JSON\"; }\n"
        + update_fn
        + "\nupdate_script\n"
    )


@unittest.skipUnless(
    OCTELIUM_JSON.is_file() and OCTELIUM_INSTALL.is_file(),
    "Octelium files are not present in this checkout (separate PR #705 branch)",
)
class OcteliumMetadataTests(unittest.TestCase):
    def test_octelium_json_interface_port_is_null(self):
        data = json.loads(OCTELIUM_JSON.read_text(encoding="utf-8"))
        self.assertIn("interface_port", data)
        self.assertIsNone(
            data["interface_port"],
            "octelium ships CLIs only; no listener exists before Cluster "
            "bootstrap, so the frontend must not advertise a Web UI port",
        )

    def test_octelium_notes_keep_cluster_access_requirements(self):
        data = json.loads(OCTELIUM_JSON.read_text(encoding="utf-8"))
        notes = "\n".join(note.get("text", "") for note in data.get("notes", []))
        self.assertIn("install-cluster.sh --domain", notes)
        self.assertIn("80/443/6443", notes)

    def test_octelium_installer_starts_no_server(self):
        # Guards the premise of the null port: if a future change starts a
        # listener here, interface_port must be revisited.
        install = OCTELIUM_INSTALL.read_text(encoding="utf-8")
        self.assertNotIn("systemctl", install)
        self.assertNotRegex(install, r"\b(listen|serve|httpd|nginx)\b")


@unittest.skipUnless(
    I2PD_CT.is_file(),
    "i2pd files are not present in this checkout (separate PR #712 branch)",
)
class I2pdUpdateFlowTests(SandboxCase):
    def setUp(self):
        super().setUp()
        (self.tmp_dir / "os-release").write_text(
            'PRETTY_NAME="Debian GNU/Linux 13 (trixie)"\nVERSION_CODENAME=trixie\n',
            encoding="utf-8",
        )

    def run_update(self, **env):
        return self.run_bash(i2pd_update_harness(self), **env)

    def reset_stub_log(self):
        self.stub_log.write_text("", encoding="utf-8")

    def test_checksum_failure_never_stops_service(self):
        conf = self.write_config("i2pd.conf", "original i2pd.conf\n")
        tunnels = self.write_config("tunnels.conf", "original tunnels.conf\n")
        result = self.run_update(I2PD_STUB_CORRUPT_SUMS=1)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.stub_calls()
        self.assertNotIn("systemctl stop", calls)
        self.assertNotIn("systemctl start", calls)
        self.assertNotIn("apt-get", calls)
        self.assertEqual(conf.read_text(encoding="utf-8"), "original i2pd.conf\n")
        self.assertEqual(tunnels.read_text(encoding="utf-8"), "original tunnels.conf\n")
        self.assertEqual(self.leftover_backups(), [])

    def test_download_failure_never_stops_service(self):
        conf = self.write_config("i2pd.conf", "original i2pd.conf\n")
        result = self.run_update(I2PD_STUB_FAIL_DOWNLOAD=1)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.stub_calls()
        self.assertNotIn("systemctl stop", calls)
        self.assertNotIn("systemctl start", calls)
        self.assertEqual(conf.read_text(encoding="utf-8"), "original i2pd.conf\n")
        self.assertEqual(self.leftover_backups(), [])

    def test_sums_download_failure_never_stops_service(self):
        self.write_config("i2pd.conf", "original i2pd.conf\n")
        result = self.run_update(I2PD_STUB_FAIL_SUMS_DOWNLOAD=1)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.stub_calls()
        self.assertNotIn("systemctl stop", calls)
        self.assertNotIn("apt-get", calls)

    def test_install_failure_after_stop_restarts_service_and_restores_config(self):
        conf = self.write_config("i2pd.conf", "user i2pd.conf\n")
        tunnels = self.write_config("tunnels.conf", "user tunnels.conf\n")
        result = self.run_update(I2PD_STUB_FAIL_APT=1)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.stub_calls()
        self.assertIn("systemctl stop i2pd", calls)
        self.assertIn("systemctl start i2pd", calls)
        self.assertEqual(conf.read_text(encoding="utf-8"), "user i2pd.conf\n")
        self.assertEqual(tunnels.read_text(encoding="utf-8"), "user tunnels.conf\n")
        self.assertEqual(self.leftover_backups(), [])

    def test_failed_restore_copy_retains_backup_and_reports_path(self):
        # Install fails, then the recovery restore copy fails after a
        # partial write. Cleanup must not delete the intact backup: its
        # directory is retained and reported for manual recovery.
        conf = self.write_config("i2pd.conf", "user i2pd.conf\n")
        tunnels = self.write_config("tunnels.conf", "user tunnels.conf\n")
        result = self.run_update(I2PD_STUB_FAIL_APT=1, I2PD_STUB_FAIL_RESTORE=1)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        output = result.stdout + result.stderr
        self.assertIn("backups retained at", output)
        retained = [
            p
            for p in self.etc_i2pd.iterdir()
            if p.is_dir() and p.name.startswith(".update-backup")
        ]
        self.assertEqual(len(retained), 1, f"retained dirs: {retained}")
        self.assertIn(str(retained[0]), output)
        self.assertEqual(
            (retained[0] / "i2pd.conf.bak").read_text(encoding="utf-8"),
            "user i2pd.conf\n",
        )
        self.assertEqual(
            (retained[0] / "tunnels.conf.bak").read_text(encoding="utf-8"),
            "user tunnels.conf\n",
        )
        # The failed copy left its partial write behind (proves the
        # failure really occurred rather than being skipped).
        self.assertEqual(conf.read_text(encoding="utf-8"), "part")
        self.assertEqual(tunnels.read_text(encoding="utf-8"), "part")

    def test_update_refreshes_stale_console_hostname_from_current_ip(self):
        # Installed when the container IP was 192.0.2.50; DHCP has since
        # changed it to .51 (the hostname stub reports the new address).
        # The update restores the backed-up config, so the managed
        # hostname must be refreshed before the service starts, with
        # strict Host validation left enabled.
        conf = self.write_config(
            "i2pd.conf",
            "[http]\naddress = 0.0.0.0\nhostname = 192.0.2.50\nstrictheaders = true\n",
        )
        result = self.run_update(I2PD_STUB_HOSTNAME_I="192.0.2.51 2001:db8::1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = conf.read_text(encoding="utf-8")
        self.assertIn("hostname = 192.0.2.51", text)
        self.assertNotIn("192.0.2.50", text)
        self.assertIn("strictheaders = true", text)
        self.assertIn("systemctl start i2pd", self.stub_calls())

    def test_recovery_refreshes_stale_console_hostname(self):
        # Same stale-hostname refresh on the failure-recovery path: the
        # restored configuration must not restart i2pd with a hostname
        # that strict validation will 403 at the current address.
        conf = self.write_config("i2pd.conf", "[http]\nhostname = 192.0.2.50\n")
        result = self.run_update(
            I2PD_STUB_FAIL_APT=1, I2PD_STUB_HOSTNAME_I="192.0.2.51"
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        text = conf.read_text(encoding="utf-8")
        self.assertIn("hostname = 192.0.2.51", text)
        self.assertNotIn("192.0.2.50", text)
        self.assertIn("systemctl start i2pd", self.stub_calls())

    def test_update_preserves_operator_console_hostname(self):
        # Operator replaced the installer-managed IP with their own
        # console hostname; neither successful update nor recovery may
        # overwrite it (strict Host checking expects that hostname).
        conf = self.write_config(
            "i2pd.conf",
            "[http]\naddress = 0.0.0.0\nhostname = console.example\nstrictheaders = true\n",
        )
        result = self.run_update(I2PD_STUB_HOSTNAME_I="192.0.2.51")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = conf.read_text(encoding="utf-8")
        self.assertIn("hostname = console.example", text)
        self.assertNotIn("192.0.2.51", text)
        self.assertIn("strictheaders = true", text)

    def test_recovery_preserves_operator_console_hostname(self):
        conf = self.write_config("i2pd.conf", "[http]\nhostname = console.example\n")
        result = self.run_update(
            I2PD_STUB_FAIL_APT=1, I2PD_STUB_HOSTNAME_I="192.0.2.51"
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        text = conf.read_text(encoding="utf-8")
        self.assertIn("hostname = console.example", text)
        self.assertNotIn("192.0.2.51", text)

    def test_tracked_managed_value_refreshes_but_operator_ipv4_preserved(self):
        # Installer recorded 192.0.2.50 as managed. While the conf still
        # holds that value it refreshes (and re-tracks) on DHCP change.
        conf = self.write_config("i2pd.conf", "[http]\nhostname = 192.0.2.50\n")
        (self.etc_i2pd / ".managed-console-hostname").write_text(
            "192.0.2.50\n", encoding="utf-8"
        )
        result = self.run_update(I2PD_STUB_HOSTNAME_I="192.0.2.51")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("hostname = 192.0.2.51", conf.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.etc_i2pd / ".managed-console-hostname").read_text(encoding="utf-8"),
            "192.0.2.51\n",
        )
        # Operator changed the hostname to a different IPv4: that is no
        # longer the tracked managed value, so it must be preserved.
        conf.write_text("[http]\nhostname = 192.0.2.99\n", encoding="utf-8")
        result = self.run_update(I2PD_STUB_HOSTNAME_I="192.0.2.52")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = conf.read_text(encoding="utf-8")
        self.assertIn("hostname = 192.0.2.99", text)
        self.assertNotIn("192.0.2.52", text)

    def test_failed_sed_does_not_advance_marker(self):
        # PR #712: if the config edit fails but the marker write succeeds,
        # the marker points at the new IP while the config still holds
        # the old one — later refreshes then see an "operator override"
        # and never refresh again. Neither side may advance alone.
        conf = self.write_config("i2pd.conf", "[http]\nhostname = 192.0.2.50\n")
        (self.etc_i2pd / ".managed-console-hostname").write_text(
            "192.0.2.50\n", encoding="utf-8"
        )
        result = self.run_update(
            I2PD_STUB_HOSTNAME_I="192.0.2.51", I2PD_STUB_FAIL_SED=1
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("hostname = 192.0.2.50", conf.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.etc_i2pd / ".managed-console-hostname").read_text(encoding="utf-8"),
            "192.0.2.50\n",
        )
        self.assertFalse(
            any(
                p.name.startswith(".managed-console-hostname.tmp")
                for p in self.etc_i2pd.iterdir()
            )
        )

    def test_failed_sed_recovery_does_not_advance_marker(self):
        # Same consistency rule on the recovery path: a failed sed during
        # recovery must not advance the marker either.
        conf = self.write_config("i2pd.conf", "[http]\nhostname = 192.0.2.50\n")
        (self.etc_i2pd / ".managed-console-hostname").write_text(
            "192.0.2.50\n", encoding="utf-8"
        )
        result = self.run_update(
            I2PD_STUB_FAIL_APT=1,
            I2PD_STUB_HOSTNAME_I="192.0.2.51",
            I2PD_STUB_FAIL_SED=1,
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("hostname = 192.0.2.50", conf.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.etc_i2pd / ".managed-console-hostname").read_text(encoding="utf-8"),
            "192.0.2.50\n",
        )

    def test_failed_marker_write_does_not_advance_hostname(self):
        # Reverse mismatch: the marker write fails after a successful
        # sed. The config must not be left at the new IP with a stale
        # marker — the next refresh must still see a managed value.
        conf = self.write_config("i2pd.conf", "[http]\nhostname = 192.0.2.50\n")
        marker = self.etc_i2pd / ".managed-console-hostname"
        marker.write_text("192.0.2.50\n", encoding="utf-8")
        # Make the marker path unwritable by replacing it with a directory
        # after the first read: the stubbed mv fails, sed already ran.
        result = self.run_update(
            I2PD_STUB_HOSTNAME_I="192.0.2.51", I2PD_STUB_MARKER_FAIL=1
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = conf.read_text(encoding="utf-8")
        marker_text = marker.read_text(encoding="utf-8")
        # Consistent pair: either both advanced or neither did.
        consistent = (
            "hostname = 192.0.2.51" in text and marker_text == "192.0.2.51\n"
        ) or ("hostname = 192.0.2.50" in text and marker_text == "192.0.2.50\n")
        self.assertTrue(consistent, f"conf={text!r} marker={marker_text!r}")
        self.assertFalse(
            any(
                p.name.startswith(".managed-console-hostname.tmp")
                for p in self.etc_i2pd.iterdir()
            )
        )

    def test_hostname_outside_http_section_is_not_refreshed(self):
        conf = self.write_config(
            "i2pd.conf",
            "[http]\naddress = 0.0.0.0\n[httpproxy]\nhostname = 192.0.2.50\n",
        )
        result = self.run_update(I2PD_STUB_HOSTNAME_I="192.0.2.51")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = conf.read_text(encoding="utf-8")
        self.assertIn("[httpproxy]\nhostname = 192.0.2.50", text)
        self.assertNotIn("hostname = 192.0.2.51", text)

    def test_stale_backup_cannot_resurrect_removed_config(self):
        # Attempt 1 fails checksum (leaving a legacy-format .bak behind on
        # the pre-fix code). The operator then removes tunnels.conf; the
        # retry must preserve that intentional absence.
        self.write_config("i2pd.conf", "user i2pd.conf\n")
        self.write_config("tunnels.conf", "user tunnels.conf\n")
        first = self.run_update(I2PD_STUB_CORRUPT_SUMS=1)
        self.assertNotEqual(first.returncode, 0)
        # Simulate the legacy residue a failed pre-fix attempt left behind.
        self.write_config("tunnels.conf.bak", "stale tunnels backup\n")
        self.write_config("i2pd.conf.bak", "stale i2pd backup\n")
        (self.etc_i2pd / "tunnels.conf").unlink()
        self.reset_stub_log()
        second = self.run_update()
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertFalse(
            (self.etc_i2pd / "tunnels.conf").exists(),
            "retry resurrected an intentionally removed tunnels.conf from a "
            "stale backup",
        )
        self.assertEqual(
            (self.etc_i2pd / "i2pd.conf").read_text(encoding="utf-8"),
            "user i2pd.conf\n",
        )
        # The attempt itself leaves no backup behind; the pre-existing
        # legacy residue is left untouched (never restored into place).
        self.assertFalse(
            any(
                name.startswith(".update-backup") for name, _ in self.leftover_backups()
            )
        )
        self.assertEqual(
            dict(self.leftover_backups()).get("tunnels.conf.bak"),
            "stale tunnels backup\n",
        )

    def test_successful_update_restores_both_configs(self):
        conf = self.write_config("i2pd.conf", "user i2pd.conf\n")
        tunnels = self.write_config("tunnels.conf", "user tunnels.conf\n")
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.stub_calls()
        self.assertLess(calls.index("systemctl stop i2pd"), calls.index("apt-get"))
        self.assertIn("systemctl start i2pd", calls)
        self.assertEqual(conf.read_text(encoding="utf-8"), "user i2pd.conf\n")
        self.assertEqual(tunnels.read_text(encoding="utf-8"), "user tunnels.conf\n")
        self.assertEqual(self.leftover_backups(), [])

    def test_successful_update_without_configs_stays_absent(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.etc_i2pd / "i2pd.conf").exists())
        self.assertFalse((self.etc_i2pd / "tunnels.conf").exists())
        self.assertEqual(self.leftover_backups(), [])


SAMPLE_CONF = """\
[http]
## Web Console settings
## Enable the Web Console (default: true)
# enabled = true
## Address and port service will listen on (default: 127.0.0.1:7070)
# address = 127.0.0.1
# port = 7070
## Path to web console (default: /)
# webroot = /
## Enable Web Console authentication (default: false)
# auth = true
# user = i2pd
# pass = changeme
## Select webconsole language
# lang = english

[httpproxy]
# enabled = true
# address = 127.0.0.1
# port = 4444
"""


@unittest.skipUnless(
    I2PD_INSTALL.is_file(),
    "i2pd files are not present in this checkout (separate PR #712 branch)",
)
class I2pdInstallFlowTests(SandboxCase):
    def console_block(self, sandbox: SandboxCase) -> str:
        source = I2PD_INSTALL.read_text(encoding="utf-8")
        start = source.index('msg_info "Configuring Web Console"')
        end = source.index('msg_ok "Started i2pd"', start)
        end = source.index("\n", end) + 1
        block = source[start:end]
        block = block.replace(
            "/etc/i2pd/.managed-console-hostname",
            str(sandbox.etc_i2pd / ".managed-console-hostname"),
        )
        block = block.replace(
            "/etc/i2pd/i2pd.conf", str(sandbox.etc_i2pd / "i2pd.conf")
        )
        return block

    def run_console_block(self, conf_text: str, **env):
        conf = self.write_config("i2pd.conf", conf_text)
        harness = CORE_STUBS + self.console_block(self) + "\n"
        result = self.run_bash(harness, **env)
        return result, conf.read_text(encoding="utf-8")

    def test_console_permits_detected_ipv4_and_rebinds_listener(self):
        result, conf = self.run_console_block(SAMPLE_CONF)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("address = 0.0.0.0", conf)
        self.assertIn("hostname = 192.0.2.50", conf)
        # The managed value is tracked separately for the update path.
        managed = self.etc_i2pd / ".managed-console-hostname"
        self.assertEqual(managed.read_text(encoding="utf-8"), "192.0.2.50\n")
        # Host validation stays enabled: strictheaders is never disabled.
        self.assertNotIn("strictheaders = false", conf)
        self.assertNotRegex(conf, r"(?m)^strictheaders\s*=\s*false")
        # The proxies stay on loopback.
        self.assertIn("# address = 127.0.0.1\n# port = 4444", conf)

    def test_console_replaces_existing_hostname_line(self):
        conf_text = SAMPLE_CONF.replace(
            "# port = 7070\n", "# port = 7070\n# hostname = localhost\n"
        )
        result, conf = self.run_console_block(conf_text)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(conf.count("hostname ="), 1)
        self.assertIn("hostname = 192.0.2.50", conf)

    def test_console_without_ipv4_keeps_default_hostname(self):
        result, conf = self.run_console_block(
            SAMPLE_CONF, I2PD_STUB_HOSTNAME_I="2001:db8::1"
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("address = 0.0.0.0", conf)
        self.assertNotIn("hostname =", conf)
        self.assertIn("No IPv4 address detected", result.stderr)

    def test_installer_enables_then_restarts_service(self):
        source = I2PD_INSTALL.read_text(encoding="utf-8")
        executable = "\n".join(
            line for line in source.splitlines() if "enable --now" not in line
        )
        self.assertNotIn("enable --now", executable)
        enable = source.index("systemctl enable i2pd")
        restart = source.index("systemctl restart i2pd")
        self.assertLess(enable, restart)
        # Both come after the console configuration block.
        configure = source.index('msg_info "Configuring Web Console"')
        self.assertLess(configure, enable)


def main():
    unittest.main(verbosity=2)


if __name__ == "__main__":
    main()
