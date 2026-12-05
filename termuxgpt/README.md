# TermuxGPT — ChatGPT to your Android Termux Bash

This project runs an MCP server **on your Android phone**. A Cloudflare Quick Tunnel gives ChatGPT a public HTTPS route to it. There is no separate VPS, relay application, GitHub Actions workflow, or website backend.

## Do these steps in order

### 1. Clone the repository in Termux

Open Termux and run:

```bash
pkg update -y
pkg install -y git
git clone https://github.com/amanrealhere/web.git
cd web/termuxgpt
```

If you already cloned the repository, go to that clone's `web` folder, run `git pull`, then `cd termuxgpt`.

### 2. Install TermuxGPT

```bash
bash install.sh
```

This installs Python dependencies and creates a private MCP URL path. You only need to do this once.

### 3. Start the MCP server

In the first Termux session:

```bash
bash run-server.sh
```

Leave it running. It listens only on your phone at `127.0.0.1:8000`.

### 4. Start the public tunnel

Open a **second Termux session** (swipe from the left edge and choose New session), then run:

```bash
cd ~/web/termuxgpt
bash run-tunnel.sh
```

Termux will install `cloudflared` if needed. Wait for a URL like:

```
https://random-words.trycloudflare.com
```

Keep both sessions running. Quick Tunnel URLs are temporary and change when the tunnel restarts.

### 5. Create your MCP connector in ChatGPT

Open ChatGPT's connector settings and create a custom MCP connector. Use the HTTPS URL from step 4, followed by the private path created by the installer.

To find the exact path, open a **third Termux session** and run:

```bash
cat ~/.config/termuxgpt/server.env
```

It contains a line like:

```
TERMGPT_MCP_PATH=/s/long-random-secret/mcp
```

Combine the two parts. Example:

```
https://random-words.trycloudflare.com/s/long-random-secret/mcp
```

Paste that complete URL into the custom MCP connector setup and finish connecting it. Do not include the `TERMGPT_MCP_PATH=` text itself.

### 6. Test it from ChatGPT

Ask ChatGPT to call `termux_status`. Then ask it to call `run_bash` with:

```bash
pwd && python --version && git --version
```

You should receive the actual output and exit code from your phone.

## What it can run

Anything installed and available in Termux Bash: Python, Node.js, PHP, Git, Clang/C/C++, Ruby, Perl, Go, `pkg`, shell scripts, and normal file commands. Install additional tools from Termux with `pkg install`.

## Daily use

1. Open Termux.
2. In one session run `cd ~/web/termuxgpt && bash run-server.sh`.
3. In another session run `cd ~/web/termuxgpt && bash run-tunnel.sh`.
4. If the Quick Tunnel URL changed, update the MCP connector URL in ChatGPT.

Keep Android from putting Termux to sleep while using it. Stop both processes with Ctrl+C.

## Troubleshooting

- **`mcp` import error:** run `bash install.sh` again.
- **`cloudflared: command not found`:** run `pkg update && pkg install cloudflared`, then retry `bash run-tunnel.sh`.
- **Connector cannot connect:** confirm both sessions are still running and that the URL contains the exact path from `server.env`.
- **Python version too old:** update Termux packages with `pkg update && pkg upgrade`, then rerun the installer.

## Notes

- The server uses MCP Streamable HTTP in stateless JSON-response mode, avoiding the long-lived SSE stream that Cloudflare Quick Tunnels do not support. Quick Tunnels are intended for testing and have no uptime guarantee.
- The endpoint uses a private random URL path because custom connector setup may not allow arbitrary Authorization headers.
- The old `bridge/` WebSocket prototype is not used by this direct-MCP setup.
