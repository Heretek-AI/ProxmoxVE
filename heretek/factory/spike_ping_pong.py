"""Minimal Hatchet v2 SDK (hatchet-sdk 2.3.0) ping -> pong DAG spike.

Usage (on factory-core LXC 150, HATCHET_CLIENT_TOKEN loaded from
/etc/factory/hatchet.env and HATCHET_CLIENT_TLS_STRATEGY=none):

    python spike_ping_pong.py worker    # blocking worker registering the DAG
    python spike_ping_pong.py trigger   # triggers one run and waits for result
"""

from __future__ import annotations

import asyncio
import json
import sys
from datetime import timedelta

from hatchet_sdk import Context, Hatchet, TaskDefaults
from pydantic import BaseModel

hatchet = Hatchet()


class PingInput(BaseModel):
    message: str = "hello"


class PongOutput(BaseModel):
    reply: str


ping_pong = hatchet.workflow(
    name="spike-ping-pong",
    description="Heretek greenfield M5 ping -> pong verification DAG",
    input_validator=PingInput,
    task_defaults=TaskDefaults(execution_timeout=timedelta(seconds=30)),
)


@ping_pong.task(name="ping", retries=1)
def ping(input: PingInput, ctx: Context) -> PongOutput:
    return PongOutput(reply=f"ping:{input.message}")


@ping_pong.task(name="pong", parents=[ping])
def pong(input: PingInput, ctx: Context) -> PongOutput:
    parent = ctx.task_output(ping)
    return PongOutput(reply=f"pong<-{parent.reply}")


def main() -> int:
    mode = sys.argv[1] if len(sys.argv) > 1 else "worker"
    if mode == "worker":
        worker = hatchet.worker(
            "spike-ping-pong-worker",
            slots=4,
            workflows=[ping_pong],
        )
        worker.start()
        return 0
    if mode == "trigger":
        result, run_id = asyncio.run(
            ping_pong.aio_run(PingInput(message="hello"), return_workflow_run_id=True)
        )
        rendered = {
            task: value.model_dump() if hasattr(value, "model_dump") else value
            for task, value in result.items()
        }
        status = asyncio.run(hatchet.runs.aio_get_status(run_id))
        print(
            json.dumps(
                {
                    "run_id": run_id,
                    "status": getattr(status, "value", str(status)),
                    "result": rendered,
                },
                sort_keys=True,
            )
        )
        return 0
    print(f"unknown mode: {mode}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
