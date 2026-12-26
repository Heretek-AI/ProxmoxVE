"""Shared Pydantic contracts for the Heretek factory Hatchet workflows."""

from __future__ import annotations

from typing import Any

from pydantic import BaseModel, Field


class RunCtInput(BaseModel):
    app: str
    commit_sha: str
    slot: int
    timeout_seconds: int | None = None
    probe_port: int | None = None


class ShardRunResult(BaseModel):
    app: str
    commit_sha: str
    slot: int
    vmid: int
    lane: str
    status: str
    classification: str
    install_rc: int = 0
    update_rc: int = 0
    probe_rc: int = 0
    probe_port: int | None = None
    duration_seconds: int = 0
    timed_out: bool = False
    probe_failed: bool = False
    log_path: str | None = None
    result_path: str | None = None
    worker: str | None = None
    error: str | None = None


class MatrixInput(BaseModel):
    apps: list[str]
    commit_sha: str
    # When False, needs_detap=true apps are never queued (R3 baseline batch).
    include_detap: bool = True
    probe_ports: dict[str, int] = Field(default_factory=dict)
    fast_slots: int = 6
    slow_slots: int = 2
    fast_timeout_seconds: int = 1800
    slow_timeout_seconds: int = 3600
    lanes: dict[str, str] = Field(default_factory=dict)


class MatrixResult(BaseModel):
    commit_sha: str
    total: int
    passed: int
    failed: int
    counts: dict[str, int]
    results: list[dict[str, Any]]
    run_ids: dict[str, str] = Field(default_factory=dict)


class DetapRebuildInput(BaseModel):
    apps: list[str]
    commit_sha: str
    batch_size: int = 5
    max_retries: int = 1
    lane: str = "fast"


class DetapRebuildResult(BaseModel):
    commit_sha: str
    total: int
    passed: int
    failed: int
    results: list[dict[str, Any]]
    run_ids: dict[str, str] = Field(default_factory=dict)


class AgentFixInput(BaseModel):
    app: str = ""
    apps: list[str] = Field(default_factory=list)
    commit_sha: str
    classification: str = ""
    max_retries: int = 1
    lane: str = "fast"
    batch_size: int = 3


class AgentFixResult(BaseModel):
    app: str
    commit_sha: str
    candidate_sha: str | None = None
    status: str
    classification: str
    attempts: list[dict[str, Any]] = Field(default_factory=list)
    pr: str | None = None
    pr_blocker: str | None = None
    report_path: str | None = None
    error: str | None = None
    total: int = 1
    passed: int = 0
    failed: int = 0
    results: list[dict[str, Any]] = Field(default_factory=list)


class PrepareCandidateInput(BaseModel):
    app: str
    kind: str  # "detap_rebuild" | "agent_fix" | "build_from_issue"
    base_sha: str
    goal: str
    attempt_no: int = 1
    issue_number: int | None = None
    require_no_tap: bool = True


class PrepareCandidateResult(BaseModel):
    app: str
    kind: str
    base_sha: str
    candidate_sha: str | None = None
    branch: str | None = None
    bundle_path: str | None = None  # path on LXC 151 for orchestrator scp->shard transport
    changed_files: list[str] = Field(default_factory=list)
    pregate_ok: bool = False
    pregate_errors: list[str] = Field(default_factory=list)
    classification: str = "FAIL_OTHER"  # "CANDIDATE" on success
    agent_log_tail: str = ""
    error: str | None = None


class BuildFromIssueInput(BaseModel):
    issue_number: int
    slug: str
    app_name: str = ""
    source_repo: str = ""
    website: str = ""
    disposition: str = ""  # "upstream-rejected" | "upstream-unanswered"
    base_sha: str = ""
    max_retries: int = 2
    lane: str = "fast"


class BuildFromIssueResult(BaseModel):
    issue_number: int
    slug: str
    base_commit_sha: str
    candidate_sha: str | None = None
    status: str
    classification: str
    attempts: list[dict[str, Any]] = Field(default_factory=list)
    pr: str | None = None
    pr_blocker: str | None = None
    blocked: bool = False
    error: str | None = None


class IssueIntakePollInput(BaseModel):
    batch_size: int | None = None
    max_open_prs: int | None = None
    dry_run: bool = False


class IssueIntakePollResult(BaseModel):
    queued: list[dict[str, Any]] = Field(default_factory=list)
    skipped: list[dict[str, Any]] = Field(default_factory=list)
    open_factory_prs: int = 0
    run_ids: dict[str, str] = Field(default_factory=dict)
