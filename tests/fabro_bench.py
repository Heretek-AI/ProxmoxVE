#!/usr/bin/env python3
"""Poll ProxmoxVE pull requests, bench the next eligible app on VM 159, and
publish the `bench` commit status as the heretek-factory GitHub App.

Runs inside the Fabro `bench` environment. Only main's helper and tests/bench.sh
are executed; PR files are copied to the disposable VM 159 and never run here.
"""

from __future__ import annotations

import base64
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable

REPO = "Heretek-AI/ProxmoxVE"
VM159_IP = "10.99.10.20"
FIXED_LOCK_SHA = "bcfbab8ab1baee7c7b62d46a93d5cb75fd1d0daa"
BENCH_CONTEXT = "bench"
LOCK_CONTEXT_PREFIX = "bench-lock-"
LOCK_STALE_SECONDS = 30 * 60
PENDING_STALE_SECONDS = 30 * 60
ERROR_RETRY_BACKOFF_SECONDS = 10 * 60
LOCK_SETTLE_SECONDS = int(os.environ.get("BENCH_LOCK_SETTLE_SECONDS", "10"))
MAINTAINER_LOGIN = "BillyOutlast"
TRUSTED_ASSOCIATIONS = {"OWNER", "MEMBER", "COLLABORATOR"}
SHARED_JSON = {"metadata.json", "versions.json", "github-versions.json", "status.json"}
SLUG = r"[a-z0-9][a-z0-9-]*"
APP_PATTERNS = (
    re.compile(rf"^ct/({SLUG})\.sh$"),
    re.compile(rf"^ct/headers/({SLUG})$"),
    re.compile(rf"^install/({SLUG})-install\.sh$"),
    re.compile(rf"^frontend/public/json/({SLUG})\.json$"),
)
APP_FILES = (
    "ct/{slug}.sh",
    "ct/headers/{slug}",
    "install/{slug}-install.sh",
    "frontend/public/json/{slug}.json",
)
MAX_FILE_BYTES = 2 * 1024 * 1024
MAX_LOG_CHARS = 12000


class BenchError(RuntimeError):
    """Infrastructure or configuration failure; the next poll may retry."""


def log(message: str) -> None:
    print(message, flush=True)


def parse_time(value: str | None) -> datetime | None:
    if not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def age_seconds(value: str | None, now: datetime | None = None) -> float:
    parsed = parse_time(value)
    if parsed is None:
        return 10**9
    if now is None:
        now = datetime.now(timezone.utc)
    return (now - parsed).total_seconds()


def normalize_text_secret(value: str) -> str:
    """Accept raw PEM, escaped newlines, or base64-encoded PEM."""
    candidate = value.strip()
    if "BEGIN " not in candidate:
        try:
            decoded = base64.b64decode(candidate, validate=True).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            decoded = ""
        if "BEGIN " in decoded:
            candidate = decoded.strip()
    if "\\n" in candidate and "\n" not in candidate:
        candidate = candidate.replace("\\n", "\n")
    return candidate + "\n" if candidate and not candidate.endswith("\n") else candidate


def b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def app_slug_for_path(path: str) -> str | None:
    if path.startswith("frontend/public/json/") and path.rsplit("/", 1)[-1] in SHARED_JSON:
        return None
    for pattern in APP_PATTERNS:
        match = pattern.match(path)
        if match:
            return match.group(1)
    return None


def is_app_namespace(path: str) -> bool:
    if path.startswith(("ct/", "install/")):
        return True
    if path.startswith("frontend/public/json/") and path.endswith(".json"):
        return path.rsplit("/", 1)[1] not in SHARED_JSON
    return False


def is_trusted_author(login: str, association: str) -> bool:
    return association in TRUSTED_ASSOCIATIONS or login == MAINTAINER_LOGIN


def classify_pr(
    files: Iterable[str], author_login: str, author_association: str
) -> tuple[str, str | None, str]:
    """Return (kind, app_slug, reason).

    kind is one of: app, maintenance, invalid, skip.
    """
    paths = [path for path in files if path]
    slugs: set[str] = set()
    app_namespace_touched = False
    for path in paths:
        slug = app_slug_for_path(path)
        if slug:
            slugs.add(slug)
        if is_app_namespace(path):
            app_namespace_touched = True

    if len(slugs) == 1:
        return "app", next(iter(slugs)), ""
    if len(slugs) > 1:
        return "invalid", None, "multiple apps modified in one PR"
    if app_namespace_touched:
        return "invalid", None, "malformed app path in PR"
    if is_trusted_author(author_login, author_association):
        return "maintenance", None, ""
    return "skip", None, "untrusted non-app PR"


def creator_is_factory(status: dict[str, Any], app_id: int) -> bool:
    creator = status.get("creator") or {}
    login_ok = creator.get("login") in {"heretek-factory[bot]", "heretek-factory"}
    return creator.get("id") == app_id or login_ok


def decode_output(value: str | bytes | None) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        return value.decode(errors="replace")
    return value


def latest_statuses(statuses: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    latest: list[dict[str, Any]] = []
    seen: set[str] = set()
    for status in statuses:
        context = str(status.get("context") or "")
        if context in seen:
            continue
        seen.add(context)
        latest.append(status)
    return latest


def lock_is_active(
    statuses: Iterable[dict[str, Any]],
    app_id: int,
    now: datetime | None = None,
    stale_seconds: int = LOCK_STALE_SECONDS,
) -> bool:
    for status in latest_statuses(statuses):
        context = str(status.get("context") or "")
        if not context.startswith(LOCK_CONTEXT_PREFIX):
            continue
        if not creator_is_factory(status, app_id):
            continue
        if status.get("state") != "pending":
            continue
        if age_seconds(status.get("updated_at"), now) < stale_seconds:
            return True
    return False


def choose_lock_winner(
    statuses: Iterable[dict[str, Any]],
    app_id: int,
    now: datetime | None = None,
    stale_seconds: int = LOCK_STALE_SECONDS,
) -> str | None:
    """Pick the earliest fresh factory lock; context breaks timestamp ties."""
    contenders: list[tuple[str, str]] = []
    for status in latest_statuses(statuses):
        context = str(status.get("context") or "")
        if not context.startswith(LOCK_CONTEXT_PREFIX):
            continue
        if not creator_is_factory(status, app_id) or status.get("state") != "pending":
            continue
        if age_seconds(status.get("updated_at"), now) >= stale_seconds:
            continue
        stamp = str(status.get("updated_at") or status.get("created_at") or "")
        contenders.append((stamp, context))
    if not contenders:
        return None
    return min(contenders)[1]


def bench_status_decision(
    statuses: Iterable[dict[str, Any]],
    app_id: int,
    now: datetime | None = None,
    pending_stale_seconds: int = PENDING_STALE_SECONDS,
) -> str:
    """Return 'final' (skip), 'pending' (skip), or 'retry' (eligible)."""
    for status in statuses:
        if status.get("context") != BENCH_CONTEXT:
            continue
        if not creator_is_factory(status, app_id):
            continue
        state = status.get("state")
        if state in {"success", "failure"}:
            return "final"
        if state == "pending":
            if age_seconds(status.get("updated_at"), now) < pending_stale_seconds:
                return "pending"
            return "retry"
        if state == "error":
            if age_seconds(status.get("updated_at"), now) < ERROR_RETRY_BACKOFF_SECONDS:
                return "pending"
            return "retry"
    return "retry"


def truncate_description(text: str, limit: int = 140) -> str:
    text = " ".join(text.split())
    if len(text) <= limit:
        return text
    return text[: limit - 3] + "..."


def extract_failure(output: str) -> str:
    for line in reversed(output.splitlines()):
        if "BENCH FAIL" in line:
            return line.strip()
    for line in reversed(output.splitlines()):
        if line.strip():
            return line.strip()
    return "bench failed without a message"


class GitHub:
    def __init__(self, repo: str = REPO, app_id: int | None = None) -> None:
        self.repo = repo
        self.app_id = app_id or int(os.environ.get("HERETEK_FACTORY_APP_ID", "6470136"))
        self._token: str | None = None

    def _mint_token(self) -> str:
        key_value = os.environ.get("HERETEK_FACTORY_APP_KEY", "")
        if not key_value:
            raise BenchError("HERETEK_FACTORY_APP_KEY is not set")
        key_pem = normalize_text_secret(key_value)
        now = int(time.time())
        header = b64url(json.dumps({"alg": "RS256", "typ": "JWT"}, separators=(",", ":")).encode())
        payload = b64url(
            json.dumps({"iat": now - 60, "exp": now + 540, "iss": str(self.app_id)}, separators=(",", ":")).encode()
        )
        message = f"{header}.{payload}".encode()
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as handle:
            handle.write(key_pem)
            key_path = handle.name
        try:
            os.chmod(key_path, 0o600)
            signed = subprocess.run(
                ["openssl", "dgst", "-sha256", "-sign", key_path],
                input=message,
                capture_output=True,
                check=True,
            ).stdout
        except (OSError, subprocess.CalledProcessError) as exc:
            raise BenchError(f"could not sign GitHub App JWT: {exc}") from exc
        finally:
            Path(key_path).unlink(missing_ok=True)
        jwt = f"{message.decode()}.{b64url(signed)}"
        installation = self._request_raw(
            "GET",
            f"https://api.github.com/repos/{self.repo}/installation",
            token=jwt,
        )
        installation_id = installation.get("id")
        if not installation_id:
            raise BenchError("GitHub App installation lookup returned no id")
        minted = self._request_raw(
            "POST",
            f"https://api.github.com/app/installations/{installation_id}/access_tokens",
            token=jwt,
            data={},
        )
        token = minted.get("token")
        if not token:
            raise BenchError("GitHub App installation token response had no token")
        return token

    def token(self) -> str:
        if self._token is None:
            self._token = self._mint_token()
        return self._token

    def _request_raw(
        self,
        method: str,
        url: str,
        *,
        token: str | None = None,
        data: Any | None = None,
        accept: str = "application/vnd.github+json",
        raw: bool = False,
    ) -> Any:
        headers = {
            "Accept": accept,
            "User-Agent": "heretek-bench-gate",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        if token is None:
            token = self.token()
        if token:
            headers["Authorization"] = f"Bearer {token}"
        body = None
        if data is not None:
            body = json.dumps(data).encode()
            headers["Content-Type"] = "application/json"
        request = urllib.request.Request(url, data=body, headers=headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                payload = response.read()
                if raw:
                    return payload
                return json.loads(payload.decode()) if payload else None
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode(errors="replace")[:300]
            raise BenchError(f"GitHub API {method} {url} -> HTTP {exc.code}: {detail}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise BenchError(f"GitHub API {method} {url} failed: {exc}") from exc

    def request(self, method: str, path: str, data: Any | None = None) -> Any:
        if not path.startswith("https://"):
            path = "https://api.github.com" + path
        return self._request_raw(method, path, data=data)

    def list_open_prs(self) -> list[dict[str, Any]]:
        prs: list[dict[str, Any]] = []
        for page in range(1, 6):
            batch = self.request(
                "GET",
                f"/repos/{self.repo}/pulls?state=open&per_page=100&page={page}",
            )
            if not isinstance(batch, list):
                break
            prs.extend(batch)
            if len(batch) < 100:
                break
        return sorted(prs, key=lambda pr: int(pr.get("number", 0)))

    def pr_files(self, number: int) -> list[str]:
        files: list[str] = []
        for page in range(1, 31):
            batch = self.request(
                "GET",
                f"/repos/{self.repo}/pulls/{number}/files?per_page=100&page={page}",
            )
            if not isinstance(batch, list):
                break
            files.extend(str(item.get("filename", "")) for item in batch if item.get("filename"))
            if len(batch) < 100:
                break
        return files

    def commit_statuses(self, sha: str) -> list[dict[str, Any]]:
        statuses = self.request(
            "GET",
            f"/repos/{self.repo}/commits/{sha}/statuses?per_page=100",
        )
        return statuses if isinstance(statuses, list) else []

    def post_status(self, sha: str, state: str, description: str) -> None:
        self.request(
            "POST",
            f"/repos/{self.repo}/statuses/{sha}",
            {
                "state": state,
                "context": BENCH_CONTEXT,
                "description": truncate_description(description),
            },
        )

    def post_lock(self, context: str, state: str, description: str) -> None:
        self.request(
            "POST",
            f"/repos/{self.repo}/statuses/{FIXED_LOCK_SHA}",
            {
                "state": state,
                "context": context,
                "description": truncate_description(description),
            },
        )


def fetch_pr_file(head_repo: str, sha: str, path: str) -> bytes:
    url = (
        "https://raw.githubusercontent.com/"
        f"{head_repo}/{sha}/{urllib.parse.quote(path, safe='/')}"
    )
    request = urllib.request.Request(url, headers={"User-Agent": "heretek-bench-gate"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            data = response.read(MAX_FILE_BYTES + 1)
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            raise AppFailure(f"{path} is not available at {sha[:12]} (HTTP 404)") from exc
        raise BenchError(f"could not fetch {path} at {sha[:12]} (HTTP {exc.code})") from exc
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise BenchError(f"could not fetch {path} at {sha[:12]}: {exc}") from exc
    if len(data) > MAX_FILE_BYTES:
        raise AppFailure(f"{path} exceeds {MAX_FILE_BYTES} bytes")
    return data


def stage_app_files(
    client: GitHub,
    pr: dict[str, Any],
    slug: str,
    destination: Path,
) -> tuple[str, str]:
    head = pr.get("head") or {}
    sha = str(head.get("sha") or "")
    head_repo = str((head.get("repo") or {}).get("full_name") or REPO)
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise BenchError("PR head SHA is not a full commit SHA")
    bench_source = Path.cwd() / "tests" / "bench.sh"
    if not bench_source.is_file():
        raise BenchError("main checkout does not contain tests/bench.sh")
    for template in APP_FILES:
        relative = template.format(slug=slug)
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(fetch_pr_file(head_repo, sha, relative))
    bench_target = destination / "tests" / "bench.sh"
    bench_target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(bench_source, bench_target)
    bench_target.chmod(0o755)
    return sha, head_repo


class AppFailure(RuntimeError):
    """Bench failure attributable to the app/PR; post failure status."""


def ssh_base_command(known_hosts: Path) -> list[str]:
    return [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        f"UserKnownHostsFile={known_hosts}",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "ConnectTimeout=15",
        "-o",
        "ServerAliveInterval=15",
        "root@10.99.10.20",
    ]


def prepare_ssh(workdir: Path) -> tuple[dict[str, str], Path, subprocess.Popen]:
    key_value = os.environ.get("BENCH_SSH_KEY", "")
    if not key_value:
        raise BenchError("BENCH_SSH_KEY is not set")
    known_value = os.environ.get("BENCH_KNOWN_HOSTS", "").strip()
    if not known_value:
        raise BenchError("BENCH_KNOWN_HOSTS is not set")
    known_hosts = workdir / "known_hosts"
    known_hosts.write_text(known_value + "\n", encoding="utf-8")
    known_hosts.chmod(stat.S_IRUSR | stat.S_IWUSR)
    sock = workdir / "ssh-agent.sock"
    agent = subprocess.Popen(
        ["ssh-agent", "-D", "-a", str(sock)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    deadline = time.time() + 5
    while not sock.exists() and time.time() < deadline:
        time.sleep(0.05)
    if not sock.exists():
        agent.terminate()
        raise BenchError("ssh-agent did not create its socket")
    env = os.environ.copy()
    env["SSH_AUTH_SOCK"] = str(sock)
    added = subprocess.run(
        ["ssh-add", "-q", "-"],
        input=normalize_text_secret(key_value),
        text=True,
        env=env,
        capture_output=True,
        timeout=30,
    )
    if added.returncode != 0:
        agent.terminate()
        raise BenchError("could not load BENCH_SSH_KEY into ssh-agent")
    return env, known_hosts, agent


def stop_agent(agent: subprocess.Popen) -> None:
    agent.terminate()
    try:
        agent.wait(timeout=5)
    except subprocess.TimeoutExpired:
        agent.kill()


def copy_to_vm(
    workdir: Path,
    ssh_env: dict[str, str],
    known_hosts: Path,
    remote_dir: str = "/root/fabro-bench",
) -> None:
    tar = subprocess.Popen(
        ["tar", "-C", str(workdir), "-cf", "-", "ct", "install", "frontend/public/json", "tests/bench.sh"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert tar.stdout is not None
    ssh = subprocess.Popen(
        ssh_base_command(known_hosts)
        + [f"rm -rf {remote_dir} && mkdir -p {remote_dir} && tar -C {remote_dir} -xf -"],
        stdin=tar.stdout,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=ssh_env,
    )
    tar.stdout.close()
    _, ssh_err = ssh.communicate(timeout=120)
    tar_err = tar.stderr.read() if tar.stderr else b""
    tar_rc = tar.wait(timeout=5)
    if tar_rc != 0 or ssh.returncode != 0:
        raise BenchError(
            f"copy to VM 159 failed (tar={tar_rc}, ssh={ssh.returncode}): "
            f"{(tar_err + ssh_err).decode(errors='replace')[:500]}"
        )


def reset_vm() -> None:
    try:
        reset = subprocess.run(
            ["testbench-reset"],
            env=os.environ.copy(),
            capture_output=True,
            text=True,
            timeout=180,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise BenchError(f"testbench-reset failed: {exc}") from exc
    if reset.returncode != 0:
        tail = (reset.stdout + reset.stderr)[-500:]
        raise BenchError(f"testbench-reset exited {reset.returncode}: {tail.strip()}")


def interpret_bench_result(
    returncode: int, stdout: str, stderr: str, slug: str, sha: str
) -> tuple[bool, str]:
    full = stdout + stderr
    if returncode == 0 and f"BENCH PASS {slug} {sha}" in stdout:
        return True, f"BENCH PASS {slug} {sha[:12]}"
    if "BENCH FAIL" in full:
        return False, extract_failure(full)
    tail = full.strip()[-500:]
    if returncode == 255:
        raise BenchError(f"SSH to VM 159 failed: {tail}")
    raise BenchError(f"bench exited {returncode} without a result line: {tail}")


def run_bench_on_vm(
    ssh_env: dict[str, str],
    known_hosts: Path,
    slug: str,
    sha: str,
) -> tuple[bool, str]:
    command = ssh_base_command(known_hosts) + [
        f"cd /root/fabro-bench && bash tests/bench.sh {slug} {sha}"
    ]
    try:
        completed = subprocess.run(
            command,
            env=ssh_env,
            capture_output=True,
            text=True,
            timeout=720,
        )
    except subprocess.TimeoutExpired as exc:
        output = (decode_output(exc.stdout) + decode_output(exc.stderr))[-MAX_LOG_CHARS:]
        return False, f"bench timed out on VM 159\n{output}"
    except OSError as exc:
        raise BenchError(f"could not SSH to VM 159: {exc}") from exc

    full_output = completed.stdout + completed.stderr
    log(full_output[-MAX_LOG_CHARS:])
    return interpret_bench_result(completed.returncode, completed.stdout, completed.stderr, slug, sha)


def choose_candidate(client: GitHub, app_id: int) -> tuple[str, dict[str, Any] | None, str | None, str]:
    """Return (action, pr, slug, reason). action is bench, maintenance, invalid, or none."""
    open_prs = client.list_open_prs()
    for pr in open_prs:
        if pr.get("draft"):
            continue
        number = int(pr["number"])
        sha = str((pr.get("head") or {}).get("sha") or "")
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            continue
        author = pr.get("user") or {}
        login = str(author.get("login") or "")
        association = str(pr.get("author_association") or "")
        files = client.pr_files(number)
        kind, slug, reason = classify_pr(files, login, association)
        if kind == "skip":
            continue
        statuses = client.commit_statuses(sha)
        if kind == "maintenance":
            decision = bench_status_decision(statuses, app_id)
            if decision == "final":
                continue
            return "maintenance", pr, None, ""
        if kind == "invalid":
            decision = bench_status_decision(statuses, app_id)
            if decision in {"final", "pending"}:
                continue
            return "invalid", pr, None, reason
        if kind == "app" and slug:
            decision = bench_status_decision(statuses, app_id)
            if decision in {"final", "pending"}:
                continue
            return "bench", pr, slug, ""
    return "none", None, None, ""


def acquire_lock(client: GitHub, app_id: int) -> str | None:
    if lock_is_active(client.commit_statuses(FIXED_LOCK_SHA), app_id):
        return None
    now = datetime.now(timezone.utc)
    nonce = secrets.token_hex(4)
    context = f"{LOCK_CONTEXT_PREFIX}{now:%Y%m%d}-{nonce}"
    client.post_lock(context, "pending", f"lock {nonce}")
    if LOCK_SETTLE_SECONDS > 0:
        time.sleep(LOCK_SETTLE_SECONDS)
    winner = choose_lock_winner(client.commit_statuses(FIXED_LOCK_SHA), app_id)
    if winner != context:
        try:
            client.post_lock(context, "success", "withdrawn")
        except Exception as exc:
            log(f"warning: could not withdraw losing lock {context}: {exc}")
        return None
    return context


def process(client: GitHub, app_id: int) -> int:
    if lock_is_active(client.commit_statuses(FIXED_LOCK_SHA), app_id):
        log("bench-lock is active; skipping")
        return 0
    action, pr, slug, reason = choose_candidate(client, app_id)
    if action == "none" or pr is None:
        log("no eligible pull request")
        return 0
    number = int(pr["number"])
    sha = str((pr.get("head") or {}).get("sha") or "")
    if action in {"maintenance", "invalid"}:
        current = client.request("GET", f"/repos/{client.repo}/pulls/{number}")
        if (
            not isinstance(current, dict)
            or current.get("state") != "open"
            or str((current.get("head") or {}).get("sha") or "") != sha
        ):
            log(f"PR #{number} head moved after selection; skipping")
            return 0
        if action == "maintenance":
            client.post_status(sha, "success", f"maintenance PR #{number}; no app bench needed")
            log(f"posted maintenance bench success for PR #{number}")
            return 0
        client.post_status(sha, "failure", f"invalid app PR: {reason}")
        log(f"posted invalid app failure for PR #{number}: {reason}")
        return 0
    if not slug:
        raise BenchError("bench action selected without an app slug")
    lock_context = acquire_lock(client, app_id)
    if lock_context is None:
        log("bench-lock was acquired by another run; skipping")
        return 0
    pending_posted = False
    try:
        # Re-read the PR after taking the lock to guard against a push or close.
        fresh = client.request("GET", f"/repos/{client.repo}/pulls/{number}")
        if not isinstance(fresh, dict) or fresh.get("state") != "open" or fresh.get("draft"):
            log(f"PR #{number} is no longer open/ready; releasing")
            return 0
        fresh_sha = str((fresh.get("head") or {}).get("sha") or "")
        if fresh_sha != sha:
            log(f"PR #{number} head moved while waiting; releasing")
            return 0
        if bench_status_decision(client.commit_statuses(sha), app_id) in {"final", "pending"}:
            log(f"PR #{number} already has a final/pending bench status")
            return 0
        client.post_status(sha, "pending", f"bench starting for {slug} @ {sha[:12]}")
        pending_posted = True
        with tempfile.TemporaryDirectory(prefix="bench-gate-") as tmp:
            workdir = Path(tmp)
            staged = workdir / "repo"
            staged.mkdir()
            try:
                sha, _ = stage_app_files(client, fresh, slug, staged)
            except AppFailure as exc:
                client.post_status(sha, "failure", f"BENCH FAIL {exc}")
                log(f"bench file staging failed for PR #{number}: {exc}")
                return 0
            ssh_env, known_hosts, ssh_agent = prepare_ssh(workdir)
            try:
                reset_vm()
                copy_to_vm(staged, ssh_env, known_hosts)
                passed, summary = run_bench_on_vm(ssh_env, known_hosts, slug, sha)
            finally:
                stop_agent(ssh_agent)
            client.post_status(sha, "success" if passed else "failure", summary)
            log(f"posted bench {'success' if passed else 'failure'} for PR #{number}: {summary}")
            return 0
    except Exception:
        if pending_posted:
            try:
                client.post_status(sha, "error", "bench infrastructure error; will retry")
            except Exception:
                pass
        raise
    finally:
        try:
            client.post_lock(lock_context, "success", "released")
        except Exception as exc:
            log(f"warning: could not release bench-lock {lock_context}: {exc}")


def main(argv: list[str]) -> int:
    if len(argv) != 2 or argv[1] != "run":
        print("Usage: tests/fabro_bench.py run", file=sys.stderr)
        return 2
    try:
        client = GitHub()
        return process(client, client.app_id)
    except BenchError as exc:
        print(f"BENCH INFRA ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
