#!/usr/bin/env python3
"""TermuxGPT phone-side bridge. Executes only after local interactive approval."""

from __future__ import annotations

import asyncio
import json
import os
import shlex
import signal
import subprocess
import sys
from typing import Any

import websockets
from websockets.exceptions import ConnectionClosed

MAX_COMMAND_CHARS = 8_000
MAX_OUTPUT_CHARS = 32_000
DEFAULT_TIMEOUT = 30
MAX_TIMEOUT = 300


def approve(command: str) -> bool:
    print("\n" + "=" * 68)
    print("REMOTE COMMAND REQUEST — REVIEW BEFORE APPROVING")
    print("=" * 68)
    print(command)
    try:
        answer = input("\nRun this command in Termux? Type YES to approve: ")
    except (EOFError, KeyboardInterrupt):
        return False
    return answer == "YES"


def result_message(request_id: str, proc: subprocess.CompletedProcess[str] | None,
                   *, timed_out: bool = False, rejected: str | None = None) -> dict[str, Any]:
    if rejected:
        return {"type": "rejected", "id": request_id, "reason": rejected}
    assert proc is not None
    stdout = proc.stdout or ""
    stderr = proc.stderr or ""
    truncated = len(stdout) > MAX_OUTPUT_CHARS or len(stderr) > MAX_OUTPUT_CHARS
    return {
        "type": "result",
        "id": request_id,
        "exit_code": proc.returncode,
        "stdout": stdout[:MAX_OUTPUT_CHARS],
        "stderr": stderr[:MAX_OUTPUT_CHARS],
        "timed_out": timed_out,
        "truncated": truncated,
    }


def execute(command: str, timeout: int) -> subprocess.CompletedProcess[str]:
    # shell=True is intentional: this project provides a Bash shell, not a
    # command allowlist. The local approval prompt is therefore mandatory.
    return subprocess.run(
        command,
        shell=True,
        executable="/data/data/com.termux/files/usr/bin/bash",
        cwd=os.path.expanduser("~"),
        text=True,
        capture_output=True,
        timeout=timeout,
        start_new_session=True,
        check=False,
    )


async def handle_request(ws: Any, payload: dict[str, Any]) -> None:
    request_id = payload.get("id")
    command = payload.get("command")
    timeout = payload.get("timeout_seconds", DEFAULT_TIMEOUT)

    if not isinstance(request_id, str) or not request_id or len(request_id) > 128:
        return
    if not isinstance(command, str) or not command.strip() or len(command) > MAX_COMMAND_CHARS:
        await ws.send(json.dumps(result_message(request_id, None, rejected="invalid command")))
        return
    if isinstance(timeout, bool) or not isinstance(timeout, int) or not 1 <= timeout <= MAX_TIMEOUT:
        await ws.send(json.dumps(result_message(request_id, None, rejected="invalid timeout")))
        return
    if not approve(command):
        await ws.send(json.dumps(result_message(request_id, None, rejected="local approval denied")))
        return

    try:
        proc = await asyncio.to_thread(execute, command, timeout)
        response = result_message(request_id, proc)
    except subprocess.TimeoutExpired as exc:
        proc = subprocess.CompletedProcess(
            args=command,
            returncode=124,
            stdout=(exc.stdout or ""),
            stderr=(exc.stderr or "") + "\nTermuxGPT: command timed out",
        )
        response = result_message(request_id, proc, timed_out=True)
    await ws.send(json.dumps(response, ensure_ascii=False))


async def main() -> None:
    url = os.environ.get("TERMGPT_RELAY_URL", "").strip()
    token = os.environ.get("TERMGPT_TOKEN", "").strip()
    if not url.startswith("wss://"):
        raise SystemExit("Set TERMGPT_RELAY_URL to a wss:// URL.")
    if len(token) < 32:
        raise SystemExit("Set TERMGPT_TOKEN to a private random token of at least 32 characters.")

    headers = {"Authorization": f"Bearer {token}"}
    print("TermuxGPT bridge starting. Commands require local approval. Ctrl+C stops it.")
    while True:
        try:
            async with websockets.connect(
                url,
                additional_headers=headers,
                max_size=64 * 1024,
                ping_interval=20,
                ping_timeout=20,
                close_timeout=5,
            ) as ws:
                print("Connected to relay.")
                async for raw in ws:
                    try:
                        payload = json.loads(raw)
                    except (json.JSONDecodeError, TypeError):
                        continue
                    if isinstance(payload, dict) and payload.get("type") == "execute":
                        await handle_request(ws, payload)
        except (OSError, ConnectionClosed) as exc:
            print(f"Relay disconnected ({exc}). Retrying in 5 seconds.", file=sys.stderr)
            await asyncio.sleep(5)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("\nTermuxGPT bridge stopped.")
