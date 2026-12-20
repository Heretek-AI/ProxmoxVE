#!/usr/bin/env python3
"""Unit tests for heretek/lib/tap-pkg.func.

Builds a fake homebrew-tap release (manifest.json + SHA256SUMS +
.tar.zst payloads) in a temp dir and drives the real bash helper against
it via a file:// base URL. Covers install, checksum-mismatch refusal,
atomic upgrade + rollback, flock contention, and name allowlists.
Requires: bash, tar, zstd, sha256sum, flock (util-linux), curl or wget.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
TAP_PKG = REPO_ROOT / "heretek" / "lib" / "tap-pkg.func"

TOOLS = ("bash", "tar", "zstd", "sha256sum", "flock")


def _have_tools() -> bool:
    if any(shutil.which(t) is None for t in TOOLS):
        return False
    return shutil.which("curl") is not None or shutil.which("wget") is not None


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_release(
    release_dir: Path,
    versions=("1.0.0", "2.0.0"),
    *,
    manifest_style: str = "flat",
    marker: str = "",
) -> None:
    release_dir.mkdir(parents=True, exist_ok=True)
    packages = []
    releases = {}
    sums_lines = []
    for version in versions:
        payload = release_dir.parent / f"{release_dir.name}-payload-{version}"
        payload.mkdir(parents=True, exist_ok=True)
        (payload / "mytool.txt").write_text(f"mytool {version} payload{marker}\n")
        artifact = release_dir / f"mytool-{version}-x86_64.tar.zst"
        # tar | zstd pipeline without a shell:
        with artifact.open("wb") as fh:
            tar_proc = subprocess.Popen(
                ["tar", "-cf", "-", "-C", str(payload), "."],
                stdout=subprocess.PIPE,
            )
            try:
                zstd_proc = subprocess.run(
                    ["zstd", "-q", "-c"],
                    stdin=tar_proc.stdout,
                    stdout=fh,
                    check=True,
                )
            finally:
                if tar_proc.stdout is not None:
                    tar_proc.stdout.close()
            tar_proc.wait()
            assert zstd_proc.returncode == 0
        digest = _sha256(artifact)
        sums_lines.append(f"{digest}  {artifact.name}\n")
        packages.append(
            {
                "name": "mytool",
                "version": version,
                "arch": "x86_64",
                "sha256": digest,
                "file": artifact.name,
            }
        )
        releases[version] = {
            "x86_64": {
                "filename": artifact.name,
                "sha256": digest,
            }
        }
    (release_dir / "SHA256SUMS").write_text("".join(sums_lines))
    if manifest_style == "per-package":
        manifest = {
            "schema_version": 1,
            "package": "mytool",
            "latest": max(versions),
            "releases": releases,
        }
    else:
        manifest = {"schema": 1, "packages": packages}
    (release_dir / "manifest.json").write_text(json.dumps(manifest, indent=2))


class TapPkgTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not _have_tools():
            raise unittest.SkipTest(
                f"requires tools: {TOOLS} plus curl/wget; missing: "
                + ", ".join(t for t in TOOLS if shutil.which(t) is None)
            )

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="heretek-tap-test-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.release = self.tmp / "release"
        self.root = self.tmp / "root"
        self.cache = self.tmp / "cache"
        build_release(self.release)
        self.root.mkdir(parents=True, exist_ok=True)

    def run_bash(
        self,
        script: str,
        *,
        unset: tuple[str, ...] = (),
        env_overrides: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        env.update(
            {
                "TAP_RELEASE_BASE": f"file://{self.release}",
                "TAP_ROOT": str(self.root),
                "TAP_CACHE_DIR": str(self.cache),
            }
        )
        if env_overrides:
            env.update(env_overrides)
        for key in unset:
            env.pop(key, None)
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            env=env,
            timeout=120,
        )

    def source_and(self, body: str) -> str:
        return f'source "{TAP_PKG}"\n{body}'

    def offline_curl_guard(self) -> str:
        return (
            "curl() {\n"
            "  local arg\n"
            "  for arg in \"$@\"; do\n"
            "    case \"$arg\" in\n"
            "      http://*|https://*)\n"
            "        printf 'unexpected network fetch: %s\\n' \"$arg\" >&2\n"
            "        return 22\n"
            "        ;;\n"
            "    esac\n"
            "  done\n"
            "  command curl \"$@\"\n"
            "}\n"
        )

    def current_text(self) -> str:
        return (self.root / "mytool" / "current" / "mytool.txt").read_text().strip()

    def test_install(self):
        r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")
        link = (self.root / "mytool" / "current").resolve()
        self.assertTrue(str(link).endswith("versions/1.0.0-x86_64"))

    def test_install_latest_resolves_from_manifest(self):
        r = self.run_bash(self.source_and("tap_pkg_install mytool latest x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 2.0.0 payload")

    def test_release_base_override_after_sourcing_applies(self):
        # Regression: installers source tap-pkg.func first, then set the
        # per-package release base only when TAP_RELEASE_BASE is empty.
        body = (
            'if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then\n'
            f'  TAP_RELEASE_BASE="file://{self.release}"\n'
            "  export TAP_RELEASE_BASE\n"
            "fi\n"
            "tap_pkg_install mytool 1.0.0 x86_64\n"
        )
        script = self.offline_curl_guard() + self.source_and(body)
        r = self.run_bash(script, unset=("TAP_RELEASE_BASE",))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")

    def test_release_base_preset_before_source_is_preserved(self):
        alt = self.tmp / "release-alt"
        build_release(alt, marker=" alt")
        body = (
            'if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then\n'
            f'  TAP_RELEASE_BASE="file://{alt}"\n'
            "  export TAP_RELEASE_BASE\n"
            "fi\n"
            "tap_pkg_install mytool 1.0.0 x86_64\n"
        )
        r = self.run_bash(self.source_and(body))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")

    def _fake_registry_curl(self, log: Path) -> str:
        registry = self.tmp / "packages.json"
        registry.write_text(
            json.dumps({"packages": {"mytool": {"version": "2.0.0"}}}),
            encoding="utf-8",
        )
        return (
            "curl() {\n"
            "  local dest='' url=''\n"
            "  while (($#)); do\n"
            "    case \"$1\" in\n"
            "      -o) dest=\"$2\"; shift 2 ;;\n"
            "      --retry) shift 2 ;;\n"
            "      http*) url=\"$1\"; shift ;;\n"
            "      *) shift ;;\n"
            "    esac\n"
            "  done\n"
            f"  printf '%s\\n' \"$url\" >> \"{log}\"\n"
            f"  case \"$url\" in\n"
            f"    'https://raw.githubusercontent.com/Heretek-AI/homebrew-tap/main/pkg/packages.json') cp \"{registry}\" \"$dest\" ;;\n"
            f"    'https://github.com/Heretek-AI/homebrew-tap/releases/download/mytool-2.0.0/'*) cp \"{self.release}/${{url##*/}}\" \"$dest\" ;;\n"
            "    *) return 22 ;;\n"
            "  esac\n"
            "}\n"
        )

    def test_unset_release_base_resolves_registry_versioned_release(self):
        log = self.tmp / "curl.log"
        script = self._fake_registry_curl(log) + self.source_and(
            "tap_pkg_install mytool latest x86_64\n"
        )
        r = self.run_bash(script, unset=("TAP_RELEASE_BASE",))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 2.0.0 payload")
        urls = log.read_text().splitlines()
        self.assertEqual(
            urls[0],
            "https://raw.githubusercontent.com/Heretek-AI/homebrew-tap/main/pkg/packages.json",
        )
        self.assertEqual(
            urls[1],
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/mytool-2.0.0/manifest.json",
        )
        self.assertTrue(urls[2].endswith("/mytool-2.0.0-x86_64.tar.zst"))
        self.assertTrue(urls[3].endswith("/SHA256SUMS"))
        self.assertFalse(any("mytool-latest" in url for url in urls))

    def test_legacy_latest_release_base_resolves_registry_versioned_release(self):
        log = self.tmp / "curl.log"
        legacy = (
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/"
            "mytool-latest"
        )
        script = self._fake_registry_curl(log) + self.source_and(
            "tap_pkg_install mytool latest x86_64\n"
        )
        r = self.run_bash(
            script, env_overrides={"TAP_RELEASE_BASE": legacy}
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 2.0.0 payload")
        urls = log.read_text().splitlines()
        self.assertEqual(
            urls[1],
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/mytool-2.0.0/manifest.json",
        )
        self.assertFalse(any(url == legacy for url in urls))

    def test_omitted_version_install_and_update_resolve_registry_and_rollback(self):
        rel1 = self.tmp / "rel-1.0.0"
        rel2 = self.tmp / "rel-2.0.0_1"
        build_release(rel1, versions=("1.0.0",), manifest_style="per-package")
        build_release(rel2, versions=("2.0.0_1",), manifest_style="per-package")
        registry = self.tmp / "packages.json"
        registry.write_text(
            json.dumps({"packages": {"mytool": {"version": "1.0.0"}}}),
            encoding="utf-8",
        )
        log = self.tmp / "curl-update.log"
        curl_stub = (
            "curl() {\n"
            "  local dest='' url=''\n"
            "  while (($#)); do\n"
            "    case \"$1\" in\n"
            "      -o) dest=\"$2\"; shift 2 ;;\n"
            "      --retry) shift 2 ;;\n"
            "      http*) url=\"$1\"; shift ;;\n"
            "      *) shift ;;\n"
            "    esac\n"
            "  done\n"
            f"  printf '%s\\n' \"$url\" >> \"{log}\"\n"
            f"  case \"$url\" in\n"
            f"    'https://raw.githubusercontent.com/Heretek-AI/homebrew-tap/main/pkg/packages.json') cp \"{registry}\" \"$dest\" ;;\n"
            f"    'https://github.com/Heretek-AI/homebrew-tap/releases/download/mytool-1.0.0/'*) cp \"{rel1}/${{url##*/}}\" \"$dest\" ;;\n"
            f"    'https://github.com/Heretek-AI/homebrew-tap/releases/download/mytool-2.0.0_1/'*) cp \"{rel2}/${{url##*/}}\" \"$dest\" ;;\n"
            "    *) return 22 ;;\n"
            "  esac\n"
            "}\n"
        )
        script1 = curl_stub + self.source_and(
            'TAP_ARCH="x86_64"\n'
            "tap_pkg_install mytool\n"
        )
        r1 = self.run_bash(script1, unset=("TAP_RELEASE_BASE",))
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")

        registry.write_text(
            json.dumps({"packages": {"mytool": {"version": "2.0.0_1"}}}),
            encoding="utf-8",
        )
        script2 = curl_stub + self.source_and(
            'TAP_ARCH="x86_64"\n'
            "tap_pkg_update mytool\n"
        )
        r2 = self.run_bash(script2, unset=("TAP_RELEASE_BASE",))
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertEqual(self.current_text(), "mytool 2.0.0_1 payload")

        r3 = self.run_bash(self.source_and("tap_pkg_rollback mytool"))
        self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")

        urls = log.read_text().splitlines()
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/mytool-1.0.0/manifest.json",
            urls,
        )
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/mytool-2.0.0_1/manifest.json",
            urls,
        )

    def test_registry_python_fallback_and_unregistered_pkg_rejected(self):
        registry = self.tmp / "packages.json"
        registry.write_text(
            json.dumps({"packages": {"mytool": {"version": "2.0.0_1"}}}),
            encoding="utf-8",
        )
        bin_dir = self.tmp / "python-only-registry-bin"
        bin_dir.mkdir()
        for tool in ("python3", "mktemp", "rm", "mkdir", "dirname", "cp"):
            exe = shutil.which(tool)
            if exe:
                (bin_dir / tool).symlink_to(exe)
        script = (
            f'export PATH="{bin_dir}"\n'
            f'source "{TAP_PKG}"\n'
            f'ver="$(_tap_pkg_registry_version mytool "{registry}")"\n'
            'printf "ver=%s\\n" "$ver"\n'
        )
        r = self.run_bash(script)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("ver=2.0.0_1", r.stdout)

        log = self.tmp / "curl-missing.log"
        missing_script = self._fake_registry_curl(log) + self.source_and(
            "tap_pkg_install nonexistent latest x86_64\n"
        )
        r2 = self.run_bash(missing_script, unset=("TAP_RELEASE_BASE",))
        self.assertNotEqual(r2.returncode, 0)
        self.assertIn("not registered in pkg/packages.json", r2.stderr)

    def test_install_latest_resolves_from_per_package_manifest(self):
        shutil.rmtree(self.release)
        build_release(self.release, manifest_style="per-package")
        r = self.run_bash(self.source_and("tap_pkg_install mytool latest x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 2.0.0 payload")

    def test_per_package_manifest_latest_falls_back_to_highest_version(self):
        shutil.rmtree(self.release)
        build_release(self.release, manifest_style="per-package")
        manifest_path = self.release / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["latest"] = "9.9.9"
        manifest_path.write_text(json.dumps(manifest, indent=2))
        r = self.run_bash(self.source_and("tap_pkg_install mytool latest x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 2.0.0 payload")

    def test_per_package_manifest_malformed_latest_entry_falls_back(self):
        shutil.rmtree(self.release)
        build_release(self.release, manifest_style="per-package")
        manifest_path = self.release / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["latest"] = "2.0.0"
        manifest["releases"]["2.0.0"] = "not-an-object"
        manifest_path.write_text(json.dumps(manifest, indent=2))
        r = self.run_bash(self.source_and("tap_pkg_install mytool latest x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")

    def test_per_package_manifest_latest_field_is_authoritative(self):
        shutil.rmtree(self.release)
        build_release(self.release, manifest_style="per-package")
        manifest_path = self.release / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["latest"] = "1.0.0"
        manifest_path.write_text(json.dumps(manifest, indent=2))
        r = self.run_bash(self.source_and("tap_pkg_install mytool latest x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")

    def test_per_package_manifest_sha_mismatch_refuses(self):
        shutil.rmtree(self.release)
        build_release(self.release, manifest_style="per-package")
        manifest_path = self.release / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["releases"]["1.0.0"]["x86_64"]["sha256"] = "0" * 64
        manifest_path.write_text(json.dumps(manifest, indent=2))
        r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("mismatch", (r.stdout + r.stderr).lower())
        self.assertFalse((self.root / "mytool" / "current").exists())

    def test_python_fallback_reads_per_package_manifest(self):
        shutil.rmtree(self.release)
        build_release(self.release, manifest_style="per-package")
        manifest = self.release / "manifest.json"
        bin_dir = self.tmp / "python-only-bin"
        bin_dir.mkdir()
        for tool in ("python3", "sort", "tail"):
            (bin_dir / tool).symlink_to(shutil.which(tool))
        script = (
            f'export PATH="{bin_dir}"\n'
            f'source "{TAP_PKG}"\n'
            'version="$(_tap_pkg_resolve_version mytool x86_64 '
            f'"{manifest}")"\n'
            'sha="$(_tap_pkg_manifest_sha '
            f'"{manifest}" mytool 1.0.0 x86_64)"\n'
            "printf 'version=%s\\nsha=%s\\n' \"$version\" \"$sha\"\n"
        )
        r = self.run_bash(script)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        expected_sha = _sha256(self.release / "mytool-1.0.0-x86_64.tar.zst")
        self.assertIn("version=2.0.0", r.stdout)
        self.assertIn(f"sha={expected_sha}", r.stdout)

    def test_python_fallback_version_order_matches_sort_v(self):
        bin_dir = self.tmp / "python-only-version-order-bin"
        bin_dir.mkdir()
        for tool in ("python3", "sort", "tail"):
            (bin_dir / tool).symlink_to(shutil.which(tool))
        cases = (
            ({"1.9a": "a" * 64, "1.10a": "b" * 64}, "1.10a"),
            ({"1.0a": "c" * 64, "1.0.1": "d" * 64}, "1.0.1"),
        )
        for idx, (versions, expected) in enumerate(cases):
            with self.subTest(expected=expected):
                manifest = self.tmp / f"numeric-run-manifest-{idx}.json"
                manifest.write_text(
                    json.dumps(
                        {
                            "schema_version": 1,
                            "package": "mytool",
                            "latest": "9.9.9",
                            "releases": {
                                version: {"x86_64": {"sha256": digest}}
                                for version, digest in versions.items()
                            },
                        }
                    )
                )
                script = (
                    f'export PATH="{bin_dir}"\n'
                    f'source "{TAP_PKG}"\n'
                    'version="$(_tap_pkg_resolve_version mytool x86_64 '
                    f'"{manifest}")"\n'
                    "printf 'version=%s\\n' \"$version\"\n"
                )
                r = self.run_bash(script)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn(f"version={expected}", r.stdout)

    def test_flat_v1_manifest_takes_precedence_over_releases_field(self):
        manifest = self.release / "manifest.json"
        data = json.loads(manifest.read_text())
        data["releases"] = {}
        manifest.write_text(json.dumps(data, indent=2))
        expected_sha = _sha256(self.release / "mytool-2.0.0-x86_64.tar.zst")
        bin_dir = self.tmp / "flat-v1-bin"
        bin_dir.mkdir()
        for tool in ("python3", "sort", "tail"):
            (bin_dir / tool).symlink_to(shutil.which(tool))
        for label, path in (
            ("default", os.environ.get("PATH", "")),
            ("python-only", str(bin_dir)),
        ):
            with self.subTest(label=label):
                script = (
                    f'export PATH="{path}"\n'
                    f'source "{TAP_PKG}"\n'
                    'version="$(_tap_pkg_resolve_version mytool x86_64 '
                    f'"{manifest}")"\n'
                    'sha="$(_tap_pkg_manifest_sha '
                    f'"{manifest}" mytool 2.0.0 x86_64)"\n'
                    "printf 'version=%s\\nsha=%s\\n' \"$version\" \"$sha\"\n"
                )
                r = self.run_bash(script)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn("version=2.0.0", r.stdout)
                self.assertIn(f"sha={expected_sha}", r.stdout)

    def test_resolver_propagates_invalid_manifest_error(self):
        manifest = self.tmp / "invalid-manifest.json"
        manifest.write_text("{not-json\n")
        bin_dir = self.tmp / "python-only-invalid-bin"
        bin_dir.mkdir()
        for tool in ("python3", "sort", "tail"):
            (bin_dir / tool).symlink_to(shutil.which(tool))
        for label, path in (
            ("default", os.environ.get("PATH", "")),
            ("python-only", str(bin_dir)),
        ):
            with self.subTest(label=label):
                script = (
                    f'export PATH="{path}"\n'
                    f'source "{TAP_PKG}"\n'
                    '_tap_pkg_resolve_version mytool x86_64 '
                    f'"{manifest}"\n'
                )
                r = self.run_bash(script)
                self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_checksum_mismatch_refuses(self):
        sums = self.release / "SHA256SUMS"
        text = sums.read_text()
        sums.write_text(
            text.replace("mytool-2.0.0", "mytool-2.0.0").replace(
                text.splitlines()[1][:4], "0000", 1
            )
            if len(text.splitlines()) > 1
            else text
        )
        # Corrupt exactly the 2.0.0 line's digest (keep manifest intact so
        # SHA256SUMS-vs-manifest mismatch is what fires).
        lines = sums.read_text().splitlines(True)
        fixed = []
        for line in lines:
            if "2.0.0" in line:
                line = "0" + line[1:]
            fixed.append(line)
        sums.write_text("".join(fixed))
        r = self.run_bash(self.source_and("tap_pkg_install mytool 2.0.0 x86_64"))
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("mismatch", (r.stdout + r.stderr).lower())
        self.assertFalse((self.root / "mytool" / "current").exists())

    def test_atomic_upgrade_and_rollback(self):
        r = self.run_bash(
            self.source_and(
                "tap_pkg_install mytool 1.0.0 x86_64 && "
                "tap_pkg_update mytool 2.0.0 x86_64 && "
                "tap_pkg_rollback mytool"
            )
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")
        previous = (self.root / "mytool" / ".previous").read_text().strip()
        self.assertEqual(previous, "2.0.0-x86_64")

    def test_rollback_without_previous_fails(self):
        r = self.run_bash(self.source_and("tap_pkg_rollback mytool"))
        self.assertNotEqual(r.returncode, 0)

    def test_traversal_name_refused(self):
        r = self.run_bash(self.source_and('tap_pkg_install "../evil" 1.0.0 x86_64'))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("invalid package name", r.stderr)

    def test_invalid_version_refused(self):
        r = self.run_bash(self.source_and('tap_pkg_install mytool "../../etc" x86_64'))
        self.assertNotEqual(r.returncode, 0)

    def test_install_fails_when_current_is_real_directory(self):
        # Regression: a real directory at `current` (the old Crucible
        # fallback layout) cannot be replaced by the atomic symlink swap.
        # The install must report failure instead of claiming success while
        # the old directory stays active.
        pkg_dir = self.root / "mytool"
        (pkg_dir / "current").mkdir(parents=True, exist_ok=True)
        (pkg_dir / "current" / "stale.txt").write_text("stale\n")
        r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((pkg_dir / "current" / "stale.txt").read_text(), "stale\n")
        self.assertFalse((pkg_dir / "current").is_symlink())

    def test_flock_contention_refused_then_succeeds(self):
        # Pre-create the lock file's directory the way the helper does.
        (self.root / "mytool").mkdir(parents=True, exist_ok=True)
        lock = self.root / "mytool" / ".update.lock"
        holder = subprocess.Popen(
            ["bash", "-c", f'exec 9>"{lock}"; flock -x 9; sleep 5'],
        )
        try:
            import time

            time.sleep(0.7)
            r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
            self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("locked", (r.stdout + r.stderr).lower())
        finally:
            holder.terminate()
            holder.wait(timeout=10)
        r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
