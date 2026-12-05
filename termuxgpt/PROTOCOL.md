# TermuxGPT transport and execution logging

The current implementation runs the MCP server locally on the Android phone using MCP Streamable HTTP, stateless sessions, and JSON responses.

## Network path

- The Python MCP server binds to `127.0.0.1:8000`.
- The official ngrok Node.js SDK forwards the account-assigned ngrok free development domain to that local port.
- The complete ChatGPT MCP endpoint is the ngrok HTTPS URL plus the private `TERMGPT_MCP_PATH` stored in `~/.config/termuxgpt/server.env`.
- The ngrok authtoken is loaded from `~/.config/termuxgpt/ngrok.env`.

Use `bash start.sh` to start both the server and tunnel in one Termux session. Press Ctrl+C once to stop both.

## MCP tools

- `termux_status` returns basic Termux environment information.
- `run_bash` executes the supplied command string through Termux Bash and returns JSON with `exit_code`, `stdout`, `stderr`, `timed_out`, and `truncated`.

## Live logs

The foreground terminal prints timestamped MCP tool-call and tool-result blocks. For `run_bash`, the call block includes the exact command string supplied by the AI and the timeout. The result block prints the exact JSON string returned to the AI, including captured stdout/stderr and execution status. Output is capped at 60,000 characters per stream; the returned JSON and log indicate whether truncation occurred.

Logs are displayed in the terminal, not persisted to a file by default. Commands and output may contain sensitive data, so take care when sharing terminal screenshots or copied logs.

See [README.md](README.md) for setup and startup instructions.
