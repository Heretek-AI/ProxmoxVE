#!/usr/bin/env python3
"""Hatchet orchestrator for the Heretek greenfield software factory.

Runs on factory-core (LXC 150) as ``factory-orchestrator.service`` and exposes:

* ``matrix_run`` (M6/M7/M10): fan an app list out across the fast (6 slots) and
  slow (2 slots) shard workers on pve-test-fast / pve-test-slow, collect
  per-app classifications, and return the exact-commit matrix summary.

The follow-up ``agent_fix`` workflow adds on-demand, evidence-gated AI fixes
for Heretek-maintained apps.  (The former upstream_sync workflow was dropped
when the repository was scoped to Heretek-only apps.)
"""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import os
import sys
from collections import Counter, deque
from datetime import timedelta
from pathlib import Path
from typing import Any

from hatchet_sdk import Context, DesiredWorkerLabel, Hatchet, TaskDefaults

from models import MatrixInput, MatrixResult, RunCtInput

LOG = logging.getLogger("heretek.factory.orchestrator")


def _dedupe(items: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for item in items:
        item = item.strip()
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def _normalize_child_result(
    raw: Any,
    *,
    app: str,
    lane: str,
    slot: int,
    commit_sha: str,
    run_id: str,
) -> dict[str, Any]:
    out: Any = raw
    if isinstance(raw, dict):
        if "app" in raw and ("status" in raw or "classification" in raw):
            out = raw
        elif "run_ct_app" in raw:
            out = raw["run_ct_app"]
        elif len(raw) == 1:
            out = next(iter(raw.values()))
    if not isinstance(out, dict):
        out = {}
    status = out.get("status") or out.get("classification") or "FAIL_OTHER"
    classification = out.get("classification") or status
    normalized = {
        "app": out.get("app", app),
        "commit_sha": out.get("commit_sha", commit_sha),
        "slot": out.get("slot", slot),
        "vmid": out.get("vmid", 900 + slot),
        "lane": out.get("lane", lane),
        "status": status,
        "classification": classification,
        "install_rc": out.get("install_rc", 0),
        "update_rc": out.get("update_rc", 0),
        "probe_rc": out.get("probe_rc", 0),
        "probe_port": out.get("probe_port"),
        "duration_seconds": out.get("duration_seconds", 0),
        "timed_out": out.get("timed_out", False),
        "probe_failed": out.get("probe_failed", False),
        "log_path": out.get("log_path"),
        "result_path": out.get("result_path"),
        "started_at": out.get("started_at"),
        "finished_at": out.get("finished_at"),
        "worker": out.get("worker"),
        "hatchet_run_id": run_id,
    }
    if out.get("error"):
        normalized["error"] = out["error"]
    return normalized


def build_workflows(hatchet: Hatchet) -> tuple[Any, Any]:
    """Build the matrix_run workflow and the child run-ct-app handle."""

    child_run_ct = hatchet.workflow(
        name="run-ct-app",
        input_validator=RunCtInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=2),
            schedule_timeout=timedelta(hours=1),
        ),
    )
    matrix_run = hatchet.workflow(
        name="matrix_run",
        description="Run a parallel exact-commit CT matrix across fast/slow shard workers",
        input_validator=MatrixInput,
        task_defaults=TaskDefaults(
            execution_timeout=timedelta(hours=24),
            schedule_timeout=timedelta(hours=1),
        ),
    )

    @matrix_run.task(name="matrix_run", retries=0, execution_timeout=timedelta(hours=24))
    async def matrix_run_task(input: MatrixInput, ctx: Context) -> MatrixResult:
        apps = _dedupe(input.apps)
        if not apps:
            return MatrixResult(
                commit_sha=input.commit_sha,
                total=0,
                passed=0,
                failed=0,
                counts={},
                results=[],
                run_ids={},
            )

        free_slots: dict[str, list[int]] = {
            "fast": list(range(1, max(0, input.fast_slots) + 1)),
            "slow": list(range(7, 7 + max(0, input.slow_slots))),
        }
        if not free_slots["fast"] and not free_slots["slow"]:
            raise RuntimeError("no worker slots configured")

        pending: deque[str] = deque(apps)
        active: dict[asyncio.Task[dict[str, Any]], tuple[str, str, int]] = {}
        results_by_app: dict[str, dict[str, Any]] = {}
        run_ids: dict[str, str] = {}

        def pick_lane(app: str) -> str | None:
            preferred = input.lanes.get(app)
            if preferred in free_slots and free_slots[preferred]:
                return preferred
            if free_slots["fast"]:
                return "fast"
            if free_slots["slow"]:
                return "slow"
            return None

        async def wait_child(ref: Any, app: str, lane: str, slot: int, run_id: str) -> dict[str, Any]:
            try:
                raw = await ref.aio_result()
                return _normalize_child_result(
                    raw, app=app, lane=lane, slot=slot, commit_sha=input.commit_sha, run_id=run_id
                )
            except Exception as exc:  # noqa: BLE001 - report structured failure
                LOG.exception("child run failed app=%s lane=%s slot=%s", app, lane, slot)
                return {
                    "app": app,
                    "commit_sha": input.commit_sha,
                    "slot": slot,
                    "vmid": 900 + slot,
                    "lane": lane,
                    "status": "FAIL_OTHER",
                    "classification": "FAIL_OTHER",
                    "install_rc": 0,
                    "update_rc": 0,
                    "probe_rc": 0,
                    "probe_port": None,
                    "duration_seconds": 0,
                    "timed_out": False,
                    "probe_failed": False,
                    "log_path": None,
                    "result_path": None,
                    "worker": None,
                    "hatchet_run_id": run_id,
                    "error": f"{type(exc).__name__}: {exc}",
                }

        while pending or active:
            while pending:
                app = pending[0]
                lane = pick_lane(app)
                if lane is None:
                    break
                pending.popleft()
                slot = free_slots[lane].pop(0)
                timeout = input.fast_timeout_seconds if lane == "fast" else input.slow_timeout_seconds
                request = RunCtInput(
                    app=app,
                    commit_sha=input.commit_sha,
                    slot=slot,
                    timeout_seconds=timeout,
                    probe_port=input.probe_ports.get(app),
                )
                try:
                    ref = await child_run_ct.aio_run(
                        request,
                        wait_for_result=False,
                        desired_worker_labels=[
                            DesiredWorkerLabel(key="lane", value=lane, required=True)
                        ],
                    )
                    run_id = ref.workflow_run_id
                    run_ids[app] = run_id
                    LOG.info("queued app=%s lane=%s slot=%s run_id=%s", app, lane, slot, run_id)
                    task = asyncio.create_task(wait_child(ref, app, lane, slot, run_id))
                    active[task] = (app, lane, slot)
                except Exception as exc:  # noqa: BLE001
                    LOG.exception("failed to queue app=%s", app)
                    free_slots[lane].append(slot)
                    free_slots[lane].sort()
                    results_by_app[app] = {
                        "app": app,
                        "commit_sha": input.commit_sha,
                        "slot": slot,
                        "vmid": 900 + slot,
                        "lane": lane,
                        "status": "FAIL_OTHER",
                        "classification": "FAIL_OTHER",
                        "error": f"{type(exc).__name__}: {exc}",
                    }

            if active:
                done, _ = await asyncio.wait(list(active.keys()), return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    app, lane, slot = active.pop(task)
                    result = await task
                    results_by_app[app] = result
                    free_slots[lane].append(slot)
                    free_slots[lane].sort()
                    LOG.info(
                        "finished app=%s lane=%s slot=%s classification=%s",
                        app,
                        lane,
                        slot,
                        result.get("classification"),
                    )
            elif pending:
                # Defensive: no capacity and no in-flight work cannot schedule.
                for app in pending:
                    results_by_app[app] = {
                        "app": app,
                        "commit_sha": input.commit_sha,
                        "status": "FAIL_OTHER",
                        "classification": "FAIL_OTHER",
                        "error": "no free shard slots",
                    }
                pending.clear()

        ordered_results = [results_by_app[app] for app in apps if app in results_by_app]
        counts = Counter(str(item.get("classification", "FAIL_OTHER")) for item in ordered_results)
        passed = counts.get("PASS", 0)
        failed = len(ordered_results) - passed
        summary = MatrixResult(
            commit_sha=input.commit_sha,
            total=len(ordered_results),
            passed=passed,
            failed=failed,
            counts=dict(sorted(counts.items())),
            results=ordered_results,
            run_ids=run_ids,
        )
        LOG.info(
            "matrix_run done commit=%s total=%s passed=%s failed=%s counts=%s",
            input.commit_sha[:12],
            summary.total,
            summary.passed,
            summary.failed,
            summary.counts,
        )
        return summary

    return matrix_run, child_run_ct


def _load_apps(args: argparse.Namespace) -> list[str]:
    if args.apps_file:
        raw = Path(args.apps_file).read_text(encoding="utf-8").strip()
        if not raw:
            return []
        if raw.startswith("{") or raw.startswith("["):
            data = json.loads(raw)
            if isinstance(data, dict) and "apps" in data:
                apps = data["apps"]
                if isinstance(apps, dict):
                    return _dedupe(list(apps.keys()))
                return _dedupe([str(a) for a in apps])
            if isinstance(data, list):
                return _dedupe([str(a) for a in data])
            raise ValueError("unsupported JSON apps file")
        return _dedupe([line for line in raw.splitlines() if line.strip()])
    if args.apps:
        return _dedupe([part for part in args.apps.split(",") if part.strip()])
    return []


async def trigger_matrix(args: argparse.Namespace) -> int:
    apps = _load_apps(args)
    if not apps:
        raise SystemExit("no apps specified (use --apps or --apps-file)")
    probe_ports = json.loads(args.probe_ports) if args.probe_ports else {}
    lanes = json.loads(args.lanes) if args.lanes else {}
    hatchet = Hatchet()
    matrix_run, _child = build_workflows(hatchet)
    request = MatrixInput(
        apps=apps,
        commit_sha=args.commit,
        probe_ports=probe_ports,
        fast_slots=args.fast_slots,
        slow_slots=args.slow_slots,
        fast_timeout_seconds=args.fast_timeout,
        slow_timeout_seconds=args.slow_timeout,
        lanes=lanes,
    )
    result, run_id = await matrix_run.aio_run(request, return_workflow_run_id=True)
    output: Any = result
    if isinstance(result, dict) and "matrix_run" in result:
        output = result["matrix_run"]
    payload = {"run_id": run_id, "result": output}
    text = json.dumps(payload, sort_keys=True)
    if args.result_file:
        Path(args.result_file).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("worker", help="Run the Hatchet orchestrator worker")

    trig = sub.add_parser("trigger", help="Trigger matrix_run and wait for the summary")
    trig.add_argument("--commit", required=True)
    trig.add_argument("--apps", help="Comma-separated app slugs")
    trig.add_argument("--apps-file", help="File with comma/newline list, JSON list, or manifest JSON")
    trig.add_argument("--probe-ports", help="JSON object {app: port}")
    trig.add_argument("--lanes", help="JSON object {app: fast|slow}")
    trig.add_argument("--fast-slots", type=int, default=6)
    trig.add_argument("--slow-slots", type=int, default=2)
    trig.add_argument("--fast-timeout", type=int, default=1800)
    trig.add_argument("--slow-timeout", type=int, default=3600)
    trig.add_argument("--result-file", help="Write full JSON result to this path")

    args = parser.parse_args(argv)
    if args.command == "worker":
        hatchet = Hatchet()
        matrix_run, _child = build_workflows(hatchet)
        worker = hatchet.worker(
            "factory-orchestrator",
            slots=50,
            workflows=[matrix_run],
        )
        LOG.info("orchestrator worker starting (hatchet host=%s)", os.environ.get("HATCHET_CLIENT_HOST_PORT", "from token"))
        worker.start()
        return 0
    if args.command == "trigger":
        return asyncio.run(trigger_matrix(args))
    parser.error(f"unknown command: {args.command}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
