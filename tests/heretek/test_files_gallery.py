#!/usr/bin/env python3
"""Regression tests for the Files Gallery installer (issue #234).

Files Gallery (mjau-mjau/files.photo.gallery) is a single-file PHP app
with no database and no GitHub releases, so the interesting logic is the
embedded ``files-gallery-update`` helper that ``/usr/bin/update`` calls:
it resolves the newest version from jsDelivr/npm, verifies the npm
tarball against the registry sha512 integrity, refuses downgrades,
snapshots the live install, swaps index.php + assets behind a stopped
nginx, health-checks the new version's asset path on loopback, and
restores the snapshot when the new release never becomes healthy.

These tests extract that helper verbatim from
``install/files-gallery-install.sh`` and drive it with stubbed
``curl``/``jq``/``systemctl``/``flock``/``chown`` binaries. Covered
behaviours:

* happy path (latest): index.php/assets updated, config and user files
  preserved, snapshot retained, nginx stopped before the swap;
* already-current: exit 0, tarball never downloaded;
* downgrade refused, invalid version refused, lock held refused;
* integrity mismatch: refused before any deployment;
* unhealthy new release: snapshot restored, exit 1.

Static tests additionally pin the documented installer contract: fixed
first lines, no banner, pinned commit + SHA256, PHP-FPM/nginx on port
80 with only /index.php executing PHP, self-hosted assets and content
root locked via _filesconfig.php, no default credentials, and the
catalogue JSON shape (including the honest E2E waiver note).

Requires: bash, openssl, GNU tar/base64 (CI ubuntu-latest provides all).
"""

from __future__ import annotations

import base64
import hashlib
import io
import json
import os
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "files-gallery.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "files-gallery-install.sh"
JSON_SCRIPT = REPO_ROOT / "frontend" / "public" / "json" / "files-gallery.json"

OLD_VERSION = "0.15.3"
NEW_VERSION = "0.15.4"


def extract_updater() -> str:
    """Return the embedded files-gallery-update script body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = __import__("re").search(
        r"<<'FUPDATE' >.*/files-gallery-update\n(.*?)\nFUPDATE\n",
        text,
        __import__("re").S,
    )
    if not match:
        raise AssertionError("embedded files-gallery-update heredoc not found")
    return match.group(1)


def build_package_tarball(version: str) -> bytes:
    """Fabricate an npm-style package tarball for the given version."""
    files = {
        "package/index.php": (
            "<?php\nclass Config { public static $version = '%s'; }\n" % version
        ).encode(),
        "package/css/files.css": b"new css\n",
        "package/js/files.js": b"new js\n",
        "package/lang/en.json": b"{}\n",
        "package/misc/blank.mp4": b"\x00\x00\x00\x18ftypmp42",
        "package/_files/assets/files.photo.gallery@%s/css/files.css"
        % version: b"asset css\n",
        "package/_files/assets/files.photo.gallery@%s/js/files.js"
        % version: b"asset js\n",
    }
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mtime = 0
            tf.addfile(info, io.BytesIO(data))
    return buf.getvalue()


class FilesGalleryStaticTests(unittest.TestCase):
    def test_ct_first_lines_fixed(self) -> None:
        lines = CT_SCRIPT.read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith("_cs_boot="))
        self.assertIn("community-scripts/core/main}/core/build.func", lines[3])
        self.assertIn("--proto '=https'", lines[3])

    def test_no_banner_no_agent_ready_no_local_paths(self) -> None:
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            text = path.read_text(encoding="utf-8")
            self.assertNotIn("figlet", text)
            self.assertNotIn("agent:ready", text)
            self.assertNotIn("/home/", text)

    def test_install_pins_upstream_commit_and_sha256(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('FG_VERSION="0.15.3"', text)
        self.assertIn('FG_COMMIT="82fb6c5878f34e9ef357abf8ea27f8339078aa21"', text)
        self.assertIn(
            'FG_TARBALL_SHA256="f231c33d9a2623ec9d789a1319b4fe59f70ab638fa4e2dfa4cc33d7a80fda435"',
            text,
        )
        self.assertIn("sha256sum -c", text)
        self.assertIn("codeload.github.com/mjau-mjau/files.photo.gallery", text)

    def test_native_php_fpm_nginx_port_80(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('export PHP_VERSION="8.4"', text)
        self.assertIn('PHP_FPM="YES"', text)
        self.assertIn("setup_php", text)
        self.assertIn("get_php_fpm_socket", text)
        self.assertIn("nginx_enable_site files-gallery", text)
        self.assertIn("listen 80;", text)
        # Optional-feature CLIs/modules documented upstream.
        for needle in ("ffmpeg", "imagemagick", "ghostscript", "nginx"):
            self.assertIn(needle, text)

    def test_only_index_php_executes_and_storage_not_served(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("location = /index.php", text)
        self.assertIn("location ~ \\.php$ {", text)
        self.assertIn("return 404;", text)
        for needle in (
            "location ^~ /_files/config/ { deny all; }",
            "location ^~ /_files/cache/ { deny all; }",
            "location ^~ /_files/users/ { deny all; }",
            "location ^~ /_files/plugins/ { deny all; }",
        ):
            self.assertIn(needle, text)

    def test_locked_root_and_self_hosted_assets(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("'root' => '/opt/files-gallery/files'", text)
        self.assertIn("'assets' => '_files/assets'", text)
        self.assertIn('mkdir -p "${FG_DIR}/files"', text)

    def test_no_default_credentials_in_installer(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        # The installer must not invent a login: no username/password
        # config values are written (the app config stays upstream-empty).
        self.assertNotIn("'username' =>", text)
        self.assertNotIn("'password' =>", text)

    def test_ct_update_uses_helper_not_gh_release(self) -> None:
        text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("/usr/local/bin/files-gallery-update", text)
        # Upstream has no GitHub releases; the ct must not pretend otherwise.
        # (The word may appear in the explanatory comment, never as a call.)
        code = "\n".join(
            line for line in text.splitlines() if not line.lstrip().startswith("#")
        )
        self.assertNotIn("check_for_gh_release", code)
        self.assertIn('NSAPP="files-gallery"', text)

    def test_json_catalogue(self) -> None:
        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "files-gallery")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(data["interface_port"], 80)
        self.assertEqual(data["install_methods"][0]["script"], "ct/files-gallery.sh")
        self.assertEqual(
            data["install_methods"][0]["resources"],
            {"cpu": 1, "ram": 1024, "hdd": 8, "os": "Debian", "version": "13"},
        )
        self.assertFalse(data["privileged"])
        self.assertTrue(data["updateable"])
        self.assertEqual(
            data["default_credentials"], {"username": None, "password": None}
        )
        self.assertEqual(
            data["config_path"], "/opt/files-gallery/_files/config/config.php"
        )
        notes = "\n".join(n["text"] for n in data["notes"])
        self.assertIn("E2E waiver", notes)
        self.assertIn("not run end-to-end locally (not verified)", notes)


class FilesGalleryUpdaterTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmpdir.cleanup)
        self.root = Path(self._tmpdir.name)
        self.app_dir = self.root / "opt" / "files-gallery"
        (self.app_dir / "_files" / "config").mkdir(parents=True)
        (self.app_dir / "_files" / "cache").mkdir(parents=True)
        (self.app_dir / "_files" / "assets").mkdir(parents=True)
        (self.app_dir / "css").mkdir(parents=True)
        (self.app_dir / "js").mkdir(parents=True)
        (self.app_dir / "lang").mkdir(parents=True)
        (self.app_dir / "files").mkdir(parents=True)
        (self.app_dir / "index.php").write_text(
            "<?php\nclass Config { public static $version = '%s'; }\n" % OLD_VERSION,
            encoding="utf-8",
        )
        (self.app_dir / "_files" / "config" / "config.php").write_text(
            "SENTINEL CONFIG\n", encoding="utf-8"
        )
        (self.app_dir / "_filesconfig.php").write_text(
            "SENTINEL LOCAL CONFIG\n", encoding="utf-8"
        )
        (self.app_dir / "_files" / "assets" / "old.css").write_text(
            "old asset\n", encoding="utf-8"
        )
        (self.app_dir / "files" / "user.txt").write_text(
            "USER FILE\n", encoding="utf-8"
        )

        self.fixture_dir = self.root / "fixtures"
        self.fixture_dir.mkdir()
        self.tgz = build_package_tarball(NEW_VERSION)
        (self.fixture_dir / "pkg.tgz").write_bytes(self.tgz)
        self.integrity = (
            "sha512-" + base64.b64encode(hashlib.sha512(self.tgz).digest()).decode()
        )
        self.write_meta(self.integrity)

        self.bindir = self.root / "bin"
        self.bindir.mkdir()
        self.log = self.root / "calls.log"
        self.log.write_text("", encoding="utf-8")
        self._install_stubs()

        self.updater = self.root / "files-gallery-update"
        self.updater.write_text(extract_updater(), encoding="utf-8")
        self.updater.chmod(0o755)

    def write_meta(self, integrity: str) -> None:
        meta = {
            "dist": {
                "integrity": integrity,
                "tarball": (
                    "https://registry.npmjs.org/files.photo.gallery/-/files.photo.gallery-%s.tgz"
                    % NEW_VERSION
                ),
            }
        }
        (self.fixture_dir / "meta.json").write_text(json.dumps(meta), encoding="utf-8")

    def _stub(self, name: str, body: str) -> None:
        path = self.bindir / name
        path.write_text(body, encoding="utf-8")
        path.chmod(0o755)

    def _install_stubs(self) -> None:
        self._stub(
            "curl",
            """\
#!/usr/bin/env bash
echo "curl $*" >> "$CALL_LOG"
url=""; out=""
prev=""
for a in "$@"; do
  if [[ "$prev" == "-o" ]]; then out="$a"; fi
  case "$a" in http*) url="$a";; esac
  prev="$a"
done
case "$url" in
  *data.jsdelivr.com*)
    printf '{"versions":["%s","%s"]}\\n' "${STUB_LATEST_VERSION:-0.15.4}" "0.15.3"
    ;;
  *registry.npmjs.org/files.photo.gallery/latest*)
    printf '{"version":"%s"}\\n' "${STUB_LATEST_VERSION:-0.15.4}"
    ;;
  *registry.npmjs.org/files.photo.gallery/-/*)
    if [[ -n "$out" ]]; then cat "${FG_FIXTURE_DIR}/pkg.tgz" > "$out"; else cat "${FG_FIXTURE_DIR}/pkg.tgz"; fi
    ;;
  *registry.npmjs.org/files.photo.gallery/*)
    cat "${FG_FIXTURE_DIR}/meta.json"
    ;;
  *127.0.0.1*)
    if [[ "${STUB_HEALTH_FAIL:-0}" == "1" ]]; then exit 7; fi
    printf '<html><link href="_files/assets/files.photo.gallery@%s/css/files.css">\\n' "${STUB_HEALTH_VERSION:-0.15.4}"
    ;;
  *) echo "unexpected curl url: $url" >&2; exit 22;;
esac
exit 0
""",
        )
        self._stub(
            "jq",
            """\
#!/usr/bin/env python3
import json, sys
data = json.load(sys.stdin)
filt = sys.argv[-1]
out = ""
if filt.startswith(".versions"):
    versions = data.get("versions") or []
    out = versions[0] if versions else ""
elif filt.startswith(".dist"):
    out = (data.get("dist") or {}).get("integrity", "")
elif filt.startswith(".version"):
    out = data.get("version", "")
if out:
    print(out)
""",
        )
        self._stub(
            "systemctl",
            """\
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALL_LOG"
exit 0
""",
        )
        self._stub(
            "flock",
            """\
#!/usr/bin/env bash
if [[ "${STUB_LOCK_HELD:-0}" == "1" ]]; then
  exit 1
fi
exit 0
""",
        )
        self._stub(
            "chown",
            """\
#!/usr/bin/env bash
echo "chown $*" >> "$CALL_LOG"
exit 0
""",
        )

    def run_updater(
        self, *args: str, env_extra: dict | None = None
    ) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        env["PATH"] = f"{self.bindir}:{env.get('PATH', '')}"
        env["CALL_LOG"] = str(self.log)
        env["FG_DIR"] = str(self.app_dir)
        env["FG_FIXTURE_DIR"] = str(self.fixture_dir)
        env["FILES_GALLERY_LOCK_FILE"] = str(self.root / "files-gallery-update.lock")
        env.setdefault("FILES_GALLERY_HEALTH_TRIES", "2")
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.updater), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def calls(self) -> str:
        return self.log.read_text(encoding="utf-8")

    def installed_version(self) -> str:
        text = (self.app_dir / "index.php").read_text(encoding="utf-8")
        self.assertIn("$version = '", text)
        return text.split("$version = '", 1)[1].split("'", 1)[0]

    def snapshots(self) -> list[Path]:
        backups = self.app_dir / "backups"
        if not backups.is_dir():
            return []
        return sorted(p for p in backups.iterdir() if p.is_dir())

    def test_happy_path_latest_updates_and_preserves_state(self) -> None:
        result = self.run_updater("latest")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.installed_version(), NEW_VERSION)
        # Config (app-managed and local override) and user content survive.
        self.assertEqual(
            (self.app_dir / "_files" / "config" / "config.php").read_text(
                encoding="utf-8"
            ),
            "SENTINEL CONFIG\n",
        )
        self.assertEqual(
            (self.app_dir / "_filesconfig.php").read_text(encoding="utf-8"),
            "SENTINEL LOCAL CONFIG\n",
        )
        self.assertEqual(
            (self.app_dir / "files" / "user.txt").read_text(encoding="utf-8"),
            "USER FILE\n",
        )
        # New assets deployed; old asset tree replaced.
        self.assertTrue(
            (
                self.app_dir
                / "_files"
                / "assets"
                / f"files.photo.gallery@{NEW_VERSION}"
                / "css"
                / "files.css"
            ).is_file()
        )
        self.assertFalse((self.app_dir / "_files" / "assets" / "old.css").exists())
        # Snapshot retained with the pre-update release + configs.
        snaps = self.snapshots()
        self.assertEqual(len(snaps), 1, self.calls())
        self.assertIn(f"pre-update-{OLD_VERSION}-", snaps[0].name)
        self.assertTrue((snaps[0] / "index.php").is_file())
        self.assertTrue((snaps[0] / "_files" / "config" / "config.php").is_file())
        self.assertTrue((snaps[0] / "assets" / "old.css").is_file())
        # nginx stopped before the swap and started after.
        self.assertIn("systemctl stop nginx", self.calls())
        self.assertIn("systemctl start nginx", self.calls())
        self.assertLess(
            self.calls().index("systemctl stop nginx"),
            self.calls().index("systemctl start nginx"),
        )

    def test_explicit_version_and_v_prefix(self) -> None:
        result = self.run_updater(f"v{NEW_VERSION}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.installed_version(), NEW_VERSION)

    def test_already_current_is_noop_without_download(self) -> None:
        result = self.run_updater(OLD_VERSION)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already current", result.stdout)
        self.assertEqual(self.installed_version(), OLD_VERSION)
        self.assertNotIn(".tgz", self.calls())
        self.assertEqual(self.snapshots(), [])

    def test_downgrade_refused(self) -> None:
        result = self.run_updater("0.15.2")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("refusing downgrade", result.stderr)
        self.assertEqual(self.installed_version(), OLD_VERSION)
        self.assertEqual(self.snapshots(), [])

    def test_invalid_version_refused(self) -> None:
        result = self.run_updater("0.15")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(self.installed_version(), OLD_VERSION)

    def test_integrity_mismatch_refused_before_deploy(self) -> None:
        self.write_meta("sha512-" + base64.b64encode(b"\x00" * 64).decode())
        result = self.run_updater("latest")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("integrity mismatch", result.stderr)
        self.assertEqual(self.installed_version(), OLD_VERSION)
        self.assertEqual(self.snapshots(), [])
        self.assertNotIn("systemctl stop nginx", self.calls())

    def test_unhealthy_release_rolls_back_snapshot(self) -> None:
        result = self.run_updater(
            "latest", env_extra={"STUB_HEALTH_VERSION": OLD_VERSION}
        )
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("restored", result.stderr)
        self.assertEqual(self.installed_version(), OLD_VERSION)
        # Assets rolled back too.
        self.assertTrue((self.app_dir / "_files" / "assets" / "old.css").is_file())
        self.assertEqual(
            (self.app_dir / "_files" / "config" / "config.php").read_text(
                encoding="utf-8"
            ),
            "SENTINEL CONFIG\n",
        )

    def test_concurrent_run_refused(self) -> None:
        result = self.run_updater("latest", env_extra={"STUB_LOCK_HELD": "1"})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("already running", result.stderr)
        self.assertEqual(self.installed_version(), OLD_VERSION)


if __name__ == "__main__":
    unittest.main()
