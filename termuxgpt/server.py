#!/usr/bin/env python3
"""Remote MCP server that runs commands in the Termux Bash environment."""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
from typing import Any

from mcp.server import MCPServer
from mcp.server.transport_security import TransportSecuritySettings

NAME = "TermuxGPT"
MAX_COMMAND_CHARS = 20_000
MAX_OUTPUT_CHARS = 60_000
DEFAULT_TIMEOUT = 120
MAX_TIMEOUT = 600

server = MCPServer(NAME)


def _bash_path() -> str:
    configured = os.environ.get("TERMGPT_BASH")
    if configured and os.path.isfile(configured):
        return configured
    found = shutil.which("bash")
    if found:
        return found
    raise RuntimeError("Bash was not found. In Termux run: pkg install bash")


def execute_bash(command: str, timeout_seconds: int = DEFAULT_TIMEOUT) -> dict[str, Any]:
    """Execute one command string through Termux Bash and collect real output."""
    if not isinstance(command, str) or not command.strip():
        return {"exit_code": 2, "stdout": "", "stderr": "Command cannot be empty.", "timed_out": False, "truncated": False}
    if len(command) > MAX_COMMAND_CHARS:
        return {"exit_code": 2, "stdout": "", "stderr": f"Command exceeds {MAX_COMMAND_CHARS} characters.", "timed_out": False, "truncated": False}
    if isinstance(timeout_seconds, bool) or not isinstance(timeout_seconds, int) or not 1 <= timeout_seconds <= MAX_TIMEOUT:
        return {"exit_code": 2, "stdout": "", "stderr": f"timeout_seconds must be between 1 and {MAX_TIMEOUT}.", "timed_out": False, "truncated": False}

    bash = _bash_path()
    proc = subprocess.Popen(
        [bash, "-lc", command],
        cwd=os.path.expanduser("~"),
        env=os.environ.copy(),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        errors="replace",
        start_new_session=True,
    )
    timed_out = False
    try:
        stdout, stderr = proc.communicate(timeout=timeout_seconds)
        code = proc.returncode
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        stdout, stderr = proc.communicate()
        code = 124
        stderr = (stderr or "") + "\nTermuxGPT: command timed out and was stopped."

    stdout = stdout or ""
    stderr = stderr or ""
    truncated = len(stdout) > MAX_OUTPUT_CHARS or len(stderr) > MAX_OUTPUT_CHARS
    return {
        "exit_code": code,
        "stdout": stdout[:MAX_OUTPUT_CHARS],
        "stderr": stderr[:MAX_OUTPUT_CHARS],
        "timed_out": timed_out,
        "truncated": truncated,
    }


@server.tool()
def run_bash(command: str, timeout_seconds: int = DEFAULT_TIMEOUT) -> str:
    """Run a command in the phone's Termux Bash shell.

    Use this for shell commands and installed tools: Python, Node.js, Git,
    PHP, C/C++, pkg, files, and other programs available in Termux.
    Returns JSON containing exit_code, stdout, stderr, timed_out and truncated.
    """
    result = execute_bash(command, timeout_seconds)
    return json.dumps(result, ensure_ascii=False)


@server.tool()
def termux_status() -> str:
    """Return basic information about the connected Termux environment."""
    result = execute_bash(
        'printf "user=%s\\nhome=%s\\npwd=%s\\nbash=%s\\n" '
        '"$(whoami)" "$HOME" "$PWD" "$BASH_VERSION"; '
        'printf "python="; (python --version 2>&1 || true); '
        'printf "node="; (node --version 2>&1 || true); '
        'printf "git="; (git --version 2>&1 || true)',
        15,
    )
    return json.dumps(result, ensure_ascii=False)


def main() -> None:
    path = os.environ.get("TERMGPT_MCP_PATH", "").strip()
    if not path.startswith("/s/") or not path.endswith("/mcp") or len(path) < 24:
        raise SystemExit(
            "Missing/invalid TERMGPT_MCP_PATH. Run install.sh first; "
            "it creates a private /s/<random>/mcp endpoint path."
        )
    host = os.environ.get("TERMGPT_HOST", "127.0.0.1")
    port = int(os.environ.get("TERMGPT_PORT", "8000"))
    print(f"{NAME} MCP server listening locally on {host}:{port}{path}", flush=True)
    server.run(
        transport="streamable-http",
        host=host,
        port=port,
        streamable_http_path=path,
        stateless_http=True,
        json_response=True,
        transport_security=TransportSecuritySettings(enable_dns_rebinding_protection=False),
    )


if __name__ == "__main__":
    main()
