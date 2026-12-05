# TermuxGPT transport

The original WebSocket relay protocol has been superseded by the direct MCP server.

The current implementation is in `server.py` and uses the official MCP Python SDK with Streamable HTTP, stateless sessions, and JSON responses. The MCP endpoint path is generated during installation and stored in:

```
~/.config/termuxgpt/server.env
```

The phone-side server binds to `127.0.0.1:8000`. The Cloudflare Tunnel forwards HTTPS requests to that local port. ChatGPT connects to the public tunnel hostname plus the value of `TERMGPT_MCP_PATH`.

The `run_bash` MCP tool executes the supplied command string using Termux Bash and returns JSON with `exit_code`, `stdout`, `stderr`, `timed_out`, and `truncated`.

See [README.md](README.md) for installation and connection steps.
