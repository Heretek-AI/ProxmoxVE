#!/usr/bin/env python3
"""Shared sandbox harness for ct/install updater behavioral tests.

Why this module exists
----------------------
Every non-trivial updater test in this directory used to re-invent the
same scaffolding by hand (see e.g. ``test_twitch_cr825.py``,
``test_ferron_update.py`` and the static-ordering tests in
``test_albyhub.py``):

* extract the embedded updater (``update_script()`` body, or a
  ``cat <<'EOF' >/usr/local/bin/<app>-update`` heredoc) from the
  production script by string markers,
* rewrite absolute install prefixes (``/opt/<app>``, ``/etc/<app>`` ...)
  into a temporary fake rootfs,
* prepend a stub ``bin/`` directory to ``PATH`` whose fake
  ``systemctl``/``docker``/``curl``/``git``/... append ``"<cmd> $*"``
  to a calls log and exit with scripted codes,
* drive the extracted function from a driver script that stubs the
  community-scripts helpers (``msg_info``, ``header_info``,
  ``check_container_*``, ``STD=""`` ...) and run it under ``bash -e``.

This module standardizes those idioms behind one API so a new updater
test is mostly *scenario* code: materialize the fake rootfs, script
stub outcomes, run, and assert on the recorded call order plus the
resulting filesystem state.

API sketch
----------
Extraction (module functions)::

    body = extract_update_function(ct_text)            # update_script()
    body = extract_heredoc(install_text, "-update")    # cat <<'EOF' >...-update

Sandbox::

    sb = UpdaterSandbox("dozzle")                      # temp fake rootfs
    sb.write_rootfs("opt/dozzle/.env", "DOZZLE_VERSION=v1\\n", mode=0o640)
    sb.set_rules("curl", [
        {"match": "hub.docker.com", "stdout": hub_json},       # metadata
        {"match": "127.0.0.1:8080", "exit": 22, "times": 2},   # probe: fail x2
    ])
    sb.set_rules("docker", [{"match": " pull", "exit": 1}])    # pull fails
    driver = sb.write_driver(sb.rewrite(body), call="update_script")
    result = sb.run(driver, env_extra={"FAKE_X": "1"})

    sb.assert_exit(result, 1)
    sb.assert_stop_not_before("dozzle", "hub.docker.com")
    sb.assert_call_order("hub.docker.com", "systemctl stop", " pull")
    sb.assert_file_content(sb.rootfs_path("opt/dozzle/.env"), original)
    sb.assert_file_preserved(sb.rootfs_path("opt/dozzle/data/x"), "...", 0o644)

Rule schema (per command, first applicable rule wins; a rule's counter
increments only on calls it matches, and ``times`` limits how many of
those matching calls it applies to)::

    {"match": " pull",          # substring (or list = all must match) in argv
     "exit": 1,                # exit code (default 0)
     "stdout": "...",          # text written to stdout
     "stderr": "...",          # text written to stderr
     "times": 2,               # apply to first N matching calls only
     "stdout_file": "rel/path/in/state",  # file (under state dir) -> stdout
     "to_output_arg": True}    # with curl -o/-O DEST: write payload to DEST

Default stub behavior when no rule matches: record the call in the log
and exit 0, except ``systemctl is-active/is-enabled`` (prints
``active``/``enabled``), ``sleep`` (no-op), ``date`` (see below) and
``runuser``/``sudo`` (strip privilege flags and exec the real command).

Poll-loop safety: ``sleep`` is a no-op in the sandbox, so an updater
that polls a health endpoint until a ``$(date +%s) + deadline`` bound
would busy-loop forever on a frozen clock. ``UpdaterSandbox(...,
date_step=N)`` makes the ``date`` stub advance its fake ``+%s`` clock
by ``N`` seconds per call; use a step (e.g. 61 with a 180s deadline)
in any never-ready scenario. With ``date_step=0`` ``date`` delegates
to the real binary (real time progression).

The updater runs under ``env -i`` with a minimal explicit environment
(``PATH=<stubbin>:/usr/bin:/bin``, ``HOME``/``TMPDIR`` inside the
sandbox, ``UPDATER_LOG``/``UPDATER_STATE``) so host environment cannot
leak into scenarios. Core utilities (``cp``, ``sed``, ``jq``, ``mv``,
``install`` ...) are the real system binaries via that PATH; tests
that need a *misbehaving* coreutils install a custom stub with
``add_stub()`` (which replaces the generated one) or delegate to the
real binary with ``use_real_binary()``.

Guard assertions provided (all raise ``AssertionError`` with the calls
log tail attached):

* ``assert_exit(result, code)``
* ``assert_call_order(*matches)`` / ``assert_no_call_before(a, b)`` /
  ``assert_no_calls(match)``
* ``assert_stop_not_before(service, prerequisite_match)`` — the
  "never stop the service before the update is known viable"
  invariant: no ``systemctl stop <service>`` may precede the probe /
  metadata resolution that proves an update candidate exists. (Apps
  like dozzle deliberately stop before ``pull`` and roll the pin back
  on failure; the forbidden order is stop-before-*resolution*.)
* ``assert_marker_only_after_probe(path, probe_match, result)`` —
  probe call present in the log and marker/backup state consistent
  with it (marker present only when the probe ran; pair with
  ``assert_marker_absent`` in probe-failure scenarios, since plain
  file writes are not part of the calls log).
* ``assert_leftover_backup_blocks(result, backup, live, live_content)``
  — nonzero exit, backup byte-identical, live file unchanged, and no
  stop/pull attempted.
* ``assert_file_content`` / ``assert_file_mode`` /
  ``assert_file_preserved`` — secrets/pin files survive updates and
  rollbacks byte-for-byte (and mode-for-mode when given).

Stdlib only; no network, no root, no production file is ever written
(the sandbox tree lives under one ``TemporaryDirectory``).
"""

from __future__ import annotations

import json
import re
import shlex
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path

__all__ = [
    "UpdaterSandbox",
    "extract_update_function",
    "extract_heredoc",
    "DEFAULT_STUB_COMMANDS",
]

DEFAULT_STUB_COMMANDS = (
    "systemctl",
    "docker",
    "curl",
    "wget",
    "git",
    "apt-get",
    "apt",
    "service",
    "unzip",
    "tar",
    "dpkg",
    "sleep",
    "date",
    "runuser",
    "sudo",
    "chown",
)

# ---------------------------------------------------------------------------
# Extraction helpers (standardized from test_twitch_cr825 / test_ferron_update)
# ---------------------------------------------------------------------------


def _find_function_end(text: str, brace_pos: int) -> int | None:
    """Index just past the brace closing the one at ``brace_pos``.

    Quote/comment-aware brace scan; returns None if unbalanced (the
    caller falls back to the classic first-``\\n}\\n`` idiom).
    """
    depth = 0
    i = brace_pos
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "'":
            j = text.find("'", i + 1)
            if j < 0:
                return None
            i = j + 1
            continue
        if ch == '"':
            j = i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == '"':
                    break
                j += 1
            if j >= n:
                return None
            i = j + 1
            continue
        if ch == "`":
            j = text.find("`", i + 1)
            if j < 0:
                return None
            i = j + 1
            continue
        if ch == "#" and (i == 0 or text[i - 1] in " \t\n;|&("):
            j = text.find("\n", i)
            if j < 0:
                return None
            i = j
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return None


def extract_update_function(text: str, name: str = "update_script") -> str:
    """Extract ``function <name>() { ... }`` (or ``<name>() { ... }``)."""
    m = re.search(
        r"(?m)^[ \t]*(?:function[ \t]+)?" + re.escape(name) + r"[ \t]*\(\)[ \t]*\{",
        text,
    )
    if m is None:
        raise AssertionError(f"function {name}() not found")
    end = _find_function_end(text, m.end() - 1)
    if end is None:  # fallback: the classic column-0 closing brace idiom
        close = text.find("\n}\n", m.start())
        if close < 0:
            raise AssertionError(f"function {name}() closing brace not found")
        end = close + len("\n}\n")
    return text[m.start() : end].rstrip() + "\n"


def extract_heredoc(text: str, dest_substring: str) -> str:
    """Extract the body of ``cat <<'EOF' >...<dest_substring>...``.

    The redirect target must contain ``dest_substring`` (e.g.
    ``"ferron-deploy"`` or ``"-update"``); the body ends at the line
    containing only the heredoc delimiter.
    """
    pat = re.compile(
        r"<<-?[ \t]*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?[ \t]*>[ \t]*\"?([^\s\"']+)\"?"
    )
    for m in pat.finditer(text):
        delim, dest = m.group(1), m.group(2)
        if dest_substring not in dest:
            continue
        body_start = text.find("\n", m.end())
        if body_start < 0:
            raise AssertionError(f"heredoc for {dest} has no body")
        body_start += 1
        end_marker = re.compile(r"(?m)^[ \t]*" + re.escape(delim) + r"[ \t]*$")
        end = end_marker.search(text, body_start)
        if end is None:
            raise AssertionError(f"heredoc terminator {delim!r} not found for {dest}")
        return text[body_start : end.start()]
    raise AssertionError(f"heredoc redirecting to *{dest_substring}* not found")


# ---------------------------------------------------------------------------
# Stub dispatcher (written into each sandbox; one wrapper per command)
# ---------------------------------------------------------------------------

_DISPATCHER = r"""#!/usr/bin/env python3
import json, os, shlex, sys
from pathlib import Path

cmd, argv = sys.argv[1], sys.argv[2:]
state = Path(os.environ["UPDATER_STATE"])
log = Path(os.environ["UPDATER_LOG"])
joined = " ".join(argv)

with open(log, "a", encoding="utf-8") as fh:
    fh.write(cmd + (" " + shlex.join(argv) if argv else "") + "\n")

rules_doc = json.loads((state / "rules.json").read_text(encoding="utf-8"))
counts_path = state / "counts.json"
counts = json.loads(counts_path.read_text(encoding="utf-8")) if counts_path.exists() else {}

def save_counts():
    counts_path.write_text(json.dumps(counts), encoding="utf-8")

def matches(rule):
    m = rule.get("match")
    if m is None:
        return True
    if isinstance(m, list):
        return all(s in joined for s in m)
    return m in joined

def emit(rule):
    out_file = rule.get("to_output_arg")
    dest = None
    if out_file:
        for i, a in enumerate(argv):
            if a in ("-o", "-O") and i + 1 < len(argv):
                dest = argv[i + 1]
                break
            if a.startswith("-o") and len(a) > 2:
                dest = a[2:]
                break
    payload = None
    if "stdout_file" in rule:
        payload = (state / rule["stdout_file"]).read_bytes()
    elif "stdout" in rule:
        payload = rule["stdout"].encode()
    if dest is not None and payload is not None:
        Path(dest).write_bytes(payload)
    elif payload is not None:
        sys.stdout.buffer.write(payload)
    if rule.get("stderr"):
        sys.stderr.write(rule["stderr"])
    return int(rule.get("exit", 0))

# --- builtins with real semantics -------------------------------------------
if cmd == "sleep":
    sys.exit(0)

if cmd in ("runuser", "sudo"):
    rest = list(argv)
    while rest:
        a = rest[0]
        if a == "--":
            rest = rest[1:]
            break
        if a in ("-u", "-g", "-s", "-l", "--user", "--group"):
            rest = rest[2:]
            continue
        if a.startswith("-") and "=" not in a and len(a) > 1 and not a.startswith("--"):
            rest = rest[1:]
            continue
        break
    if not rest:
        sys.exit(0)
    os.execvpe(rest[0], rest, os.environ)

if cmd == "date":
    step = int(rules_doc.get("date_step", 0))
    if any("+%s" in a for a in argv) and step:
        bucket = counts.setdefault("date", {"_calls": 0})
        bucket["_calls"] += 1
        save_counts()
        import time
        print(rules_doc.get("date_base", int(time.time())) + step * bucket["_calls"])
        sys.exit(0)
    real = rules_doc.get("real_date")
    if real:
        os.execve(real, [real] + argv, os.environ)
    sys.exit(0)

# --- scripted rules ----------------------------------------------------------
for idx, rule in enumerate(rules_doc.get("commands", {}).get(cmd, [])):
    if not matches(rule):
        continue
    bucket = counts.setdefault(cmd, {})
    key = str(idx)  # JSON object keys are strings; keep the type stable
    bucket[key] = bucket.get(key, 0) + 1
    save_counts()
    times = rule.get("times")
    if times is not None and bucket[key] > int(times):
        continue
    sys.exit(emit(rule))

# --- defaults ----------------------------------------------------------------
if cmd == "systemctl" and argv:
    if argv[0] == "is-active":
        print("active")
    elif argv[0] == "is-enabled":
        print("enabled")
sys.exit(0)
"""


def _driver_preamble(app_display: str, extra: str = "", *, errexit: bool = True) -> str:
    lines = ["#!/usr/bin/env bash"]
    if errexit:
        lines.append("set -e")
    lines += [
        "header_info() { :; }",
        "check_container_storage() { :; }",
        "check_container_resources() { :; }",
        "color() { :; }",
        "catch_errors() { :; }",
        # Updaters lazily call these core/build.func helpers when a runtime
        # is missing; stub them so tests do not depend on host /usr/bin tools.
        "setup_nodejs() { :; }",
        "setup_uv() { :; }",
        "setup_rust() { :; }",
        "setup_go() { :; }",
        'msg_info() { echo "INFO $*"; }',
        'msg_ok() { echo "OK $*"; }',
        'msg_error() { echo "ERROR $*" >&2; }',
        'STD=""',
        f'APP="{app_display}"',
    ]
    if extra:
        lines.append(extra.rstrip())
    return "\n".join(lines) + "\n"


class UpdaterSandbox:
    """One disposable fake rootfs + stub bin directory + calls log.

    Use as a context manager or call :meth:`cleanup` (tests normally
    register cleanup with ``addCleanup``). One sandbox per scenario:
    rootfs mutations and the calls log are the assertions' subject.
    """

    def __init__(
        self,
        app: str,
        *,
        app_display: str | None = None,
        commands: tuple[str, ...] = DEFAULT_STUB_COMMANDS,
        date_step: int = 0,
    ) -> None:
        self.app = app
        self.app_display = app_display or app
        self.date_step = int(date_step)
        self._tmp = tempfile.TemporaryDirectory(prefix=f"updater-{app}-")
        self.root = Path(self._tmp.name)
        self.rootfs = self.root / "rootfs"
        self.bin_dir = self.root / "bin"
        self.state_dir = self.root / "state"
        self.home = self.root / "home"
        self.tmpdir = self.root / "tmp"
        self.log_file = self.root / "calls.log"
        self.driver_path = self.root / "driver.sh"
        for d in (
            self.rootfs / "opt",
            self.rootfs / "etc",
            self.rootfs / "var",
            self.rootfs / "usr" / "local" / "bin",
            self.bin_dir,
            self.state_dir,
            self.home,
            self.tmpdir,
        ):
            d.mkdir(parents=True, exist_ok=True)
        self.log_file.write_text("", encoding="utf-8")
        self._rules: dict[str, list[dict]] = {}
        self._python = shutil.which("python3") or "/usr/bin/python3"
        self._bash = shutil.which("bash") or "/bin/bash"
        self._env = shutil.which("env") or "/usr/bin/env"
        self._dispatcher = self.state_dir / "_dispatch.py"
        self._dispatcher.write_text(_DISPATCHER, encoding="utf-8")
        for name in commands:
            self.install_stub(name)

    # -- lifecycle ---------------------------------------------------------
    def __enter__(self) -> "UpdaterSandbox":
        return self

    def __exit__(self, *exc) -> None:
        self.cleanup()

    def cleanup(self) -> None:
        self._tmp.cleanup()

    # -- rootfs --------------------------------------------------------------
    def rootfs_path(self, rel: str) -> Path:
        return self.rootfs / rel.lstrip("/")

    def write_rootfs(self, rel: str, content: str, mode: int | None = None) -> Path:
        path = self.rootfs_path(rel)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        if mode is not None:
            path.chmod(mode)
        return path

    def mkdir_rootfs(self, rel: str, mode: int | None = None) -> Path:
        path = self.rootfs_path(rel)
        path.mkdir(parents=True, exist_ok=True)
        if mode is not None:
            path.chmod(mode)
        return path

    def snapshot(self, rel: str) -> dict[str, str]:
        """``{relative path: content}`` for every file under a rootfs dir."""
        base = self.rootfs_path(rel)
        return {
            str(p.relative_to(base)): p.read_text(encoding="utf-8", errors="replace")
            for p in sorted(base.rglob("*"))
            if p.is_file()
        }

    def rewrite(self, text: str, extra: dict[str, str] | None = None) -> str:
        """Rewrite absolute install prefixes into the fake rootfs.

        Default mapping covers ``/opt/<app>``, ``/etc/<app>``,
        ``/var/lib/<app>`` and ``/var/www/<app>``; ``extra`` entries are
        applied first (longest key wins overall).
        """
        mapping = {
            f"/opt/{self.app}": str(self.rootfs / "opt" / self.app),
            f"/etc/{self.app}": str(self.rootfs / "etc" / self.app),
            f"/var/lib/{self.app}": str(self.rootfs / "var" / "lib" / self.app),
            f"/var/www/{self.app}": str(self.rootfs / "var" / "www" / self.app),
        }
        if extra:
            mapping.update(extra)
        for src, dst in sorted(mapping.items(), key=lambda kv: -len(kv[0])):
            text = text.replace(src, dst)
        return text

    # -- stubs ---------------------------------------------------------------
    def install_stub(self, name: str) -> Path:
        path = self.bin_dir / name
        path.write_text(
            "#!/bin/sh\n"
            f'exec "{self._python}" "{self._dispatcher}" {shlex.quote(name)} "$@"\n',
            encoding="utf-8",
        )
        path.chmod(0o755)
        return path

    def add_stub(self, name: str, body: str) -> Path:
        """Install a fully custom stub script (replaces any generated one).

        ``$UPDATER_LOG``/``$UPDATER_STATE`` are available in its env.
        """
        path = self.bin_dir / name
        path.write_text(body if body.endswith("\n") else body + "\n", encoding="utf-8")
        path.chmod(0o755)
        return path

    def use_real_binary(self, name: str) -> Path:
        """Shim ``name`` onto PATH that records the call then execs the real one."""
        real = shutil.which(name)
        if real is None:
            raise AssertionError(f"real binary not found on host PATH: {name}")
        return self.add_stub(
            name,
            "#!/bin/sh\n"
            f'printf "%s\\n" "{name} $*" >> "$UPDATER_LOG"\n'
            f'exec "{real}" "$@"\n',
        )

    def set_rules(self, command: str, rules: list[dict]) -> None:
        if command not in [p.name for p in self.bin_dir.iterdir()]:
            self.install_stub(command)
        self._rules[command] = list(rules)
        self._flush_rules()

    def fail_first(
        self, command: str, match: str, times: int, *, code: int = 1
    ) -> None:
        """Prepend a rule failing the first ``times`` matching calls."""
        rules = [{"match": match, "exit": code, "times": times}]
        self.set_rules(command, rules + self._rules.get(command, []))

    def write_state_file(self, rel: str, content: str) -> Path:
        path = self.state_dir / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return path

    def _flush_rules(self) -> None:
        import time

        doc = {
            "commands": self._rules,
            "date_step": self.date_step,
            # date_base: frozen at flush time; only used when date_step > 0.
            "date_base": int(time.time()),
            "real_date": shutil.which("date"),
        }
        (self.state_dir / "rules.json").write_text(json.dumps(doc), encoding="utf-8")
        # Keep stub-generation state consistent if dispatcher not yet run.
        if not (self.state_dir / "counts.json").exists():
            (self.state_dir / "counts.json").write_text("{}", encoding="utf-8")

    # -- running ---------------------------------------------------------------
    def preamble(self, extra: str = "", *, errexit: bool = True) -> str:
        return _driver_preamble(self.app_display, extra, errexit=errexit)

    def write_driver(
        self,
        body: str,
        *,
        call: str = "update_script",
        preamble: str | None = None,
        extra_preamble: str = "",
    ) -> Path:
        text = preamble if preamble is not None else self.preamble(extra_preamble)
        if not text.endswith("\n"):
            text += "\n"
        text += body.rstrip() + "\n"
        if call:
            text += f"\n{call}\n"
        self.driver_path.write_text(text, encoding="utf-8")
        return self.driver_path

    def run(
        self,
        driver: Path | None = None,
        *,
        env_extra: dict[str, str] | None = None,
        timeout: int = 60,
    ) -> subprocess.CompletedProcess:
        """Run the driver under ``env -i`` with stub-bin-first minimal PATH.

        Stub rule counters reset on every run; the calls log is *not*
        cleared (use :meth:`clear_log`) so multi-run scenarios (e.g.
        rerun-after-failure) can assert across runs.
        """
        self._flush_rules()
        counts = self.state_dir / "counts.json"
        counts.write_text("{}", encoding="utf-8")
        env = {
            "PATH": f"{self.bin_dir}:/usr/bin:/bin",
            "HOME": str(self.home),
            "TMPDIR": str(self.tmpdir),
            "UPDATER_LOG": str(self.log_file),
            "UPDATER_STATE": str(self.state_dir),
        }
        for k, v in (env_extra or {}).items():
            env[str(k)] = str(v)
        argv = [self._env, "-i"] + [f"{k}={v}" for k, v in env.items()]
        argv += [self._bash, str(driver or self.driver_path)]
        try:
            return subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired as exc:
            raise AssertionError(
                f"updater timed out after {timeout}s (poll loop? set date_step)\n"
                f"--- calls log tail ---\n" + "\n".join(self.call_lines()[-40:])
            ) from exc

    # -- calls log -------------------------------------------------------------
    def clear_log(self) -> None:
        self.log_file.write_text("", encoding="utf-8")

    def call_lines(self) -> list[str]:
        return [
            ln for ln in self.log_file.read_text(encoding="utf-8").splitlines() if ln
        ]

    def calls_text(self) -> str:
        return self.log_file.read_text(encoding="utf-8")

    def find_call(self, match: str, *, name: str | None = None) -> int:
        """Index of first log line containing ``match`` (optionally only
        lines for command ``name``), or -1."""
        for i, line in enumerate(self.call_lines()):
            if name is not None and not (line == name or line.startswith(name + " ")):
                continue
            if match in line:
                return i
        return -1

    def _dump(self) -> str:
        tail = "\n".join(self.call_lines()[-40:])
        return f"--- calls log ---\n{tail or '(empty)'}"

    # -- assertions --------------------------------------------------------------
    def assert_exit(self, result: subprocess.CompletedProcess, expected: int) -> None:
        if result.returncode != expected:
            raise AssertionError(
                f"expected exit {expected}, got {result.returncode}\n"
                f"--- stdout/stderr ---\n{result.stdout}{result.stderr}\n{self._dump()}"
            )

    def assert_call_order(self, *matches: str) -> None:
        pos = -1
        for match in matches:
            nxt = -1
            for i in range(pos + 1, len(self.call_lines())):
                if match in self.call_lines()[i]:
                    nxt = i
                    break
            if nxt < 0:
                raise AssertionError(
                    f"call matching {match!r} not found after log position {pos}\n"
                    f"expected order: {matches!r}\n{self._dump()}"
                )
            pos = nxt

    def assert_no_calls(self, match: str, *, name: str | None = None) -> None:
        if self.find_call(match, name=name) >= 0:
            raise AssertionError(f"unexpected call matching {match!r}\n{self._dump()}")

    def assert_no_call_before(self, anchor_match: str, forbidden_match: str) -> None:
        anchor = self.find_call(anchor_match)
        if anchor < 0:
            raise AssertionError(
                f"anchor call {anchor_match!r} not found\n{self._dump()}"
            )
        for i, line in enumerate(self.call_lines()[:anchor]):
            if forbidden_match in line:
                raise AssertionError(
                    f"forbidden call {forbidden_match!r} at log position {i} "
                    f"before {anchor_match!r} at {anchor}\n{self._dump()}"
                )

    def assert_stop_not_before(self, service: str, prerequisite_match: str) -> None:
        """No ``systemctl stop <service>`` before ``prerequisite_match`` runs.

        The standard updater guard in this repo: resolve/download/probe
        the candidate update *before* stopping the running service, so
        a resolution failure leaves the service untouched.
        """
        stop = f"systemctl stop {service}"
        probe = self.find_call(prerequisite_match)
        if probe < 0:
            raise AssertionError(
                f"prerequisite call {prerequisite_match!r} not found\n{self._dump()}"
            )
        for i, line in enumerate(self.call_lines()[:probe]):
            if stop in line:
                raise AssertionError(
                    f"{stop!r} at log position {i} precedes prerequisite "
                    f"{prerequisite_match!r} at {probe} (stop-before-probe is "
                    f"forbidden)\n{self._dump()}"
                )
        if self.find_call(stop) < 0:
            raise AssertionError(f"expected {stop!r} call\n{self._dump()}")

    def assert_marker_only_after_probe(
        self,
        marker: Path,
        probe_match: str,
        result: subprocess.CompletedProcess | None = None,
    ) -> None:
        """Marker/backup-consumed state is consistent with a logged probe.

        Plain file writes do not appear in the calls log, so this
        asserts the observable contract: the probe ran (logged) *and*
        the marker exists afterwards. The complementary half — probe
        failure leaves the marker/backup in place — is asserted with
        ``assert_marker_absent`` / ``assert_leftover_backup_blocks`` /
        ``assert_file_preserved`` in the failure scenarios.
        """
        if self.find_call(probe_match) < 0:
            raise AssertionError(f"probe {probe_match!r} never ran\n{self._dump()}")
        if not marker.exists():
            raise AssertionError(
                f"marker {marker} missing after probe {probe_match!r}\n{self._dump()}"
            )

    def assert_marker_absent(self, marker: Path) -> None:
        if marker.exists():
            raise AssertionError(
                f"marker {marker} unexpectedly present (content: "
                f"{marker.read_text(encoding='utf-8', errors='replace')[:200]!r})\n"
                f"{self._dump()}"
            )

    def assert_leftover_backup_blocks(
        self,
        result: subprocess.CompletedProcess,
        backup: Path,
        backup_expected_content: str,
        live: Path,
        live_expected_content: str,
        *,
        stop_match: str = "systemctl stop",
        pull_match: str = " pull",
    ) -> None:
        """A leftover recovery backup must block the rerun untouched."""
        self.assert_exit(result, 1)
        if not backup.exists():
            raise AssertionError(f"leftover backup {backup} was consumed/removed")
        self.assert_file_content(backup, backup_expected_content)
        self.assert_file_content(live, live_expected_content)
        self.assert_no_calls(stop_match)
        self.assert_no_calls(pull_match)

    def assert_file_content(self, path: Path, expected: str) -> None:
        if not path.exists():
            raise AssertionError(f"expected file {path} to exist\n{self._dump()}")
        actual = path.read_text(encoding="utf-8")
        if actual != expected:
            raise AssertionError(
                f"{path} content mismatch\n--- expected ---\n{expected!r}\n"
                f"--- actual ---\n{actual!r}\n{self._dump()}"
            )

    def assert_file_mode(self, path: Path, expected_mode: int) -> None:
        actual = stat.S_IMODE(path.stat().st_mode)
        if actual != expected_mode:
            raise AssertionError(
                f"{path} mode {oct(actual)} != expected {oct(expected_mode)}\n"
                f"{self._dump()}"
            )

    def assert_file_preserved(
        self, path: Path, expected_content: str, expected_mode: int | None = None
    ) -> None:
        self.assert_file_content(path, expected_content)
        if expected_mode is not None:
            self.assert_file_mode(path, expected_mode)
