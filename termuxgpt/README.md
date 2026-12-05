# TermuxGPT

A phone-side Bash bridge for running explicitly approved commands in Android Termux, with a remote MCP relay planned as the ChatGPT connection point.

## What exists in this first commit

- `bridge/termux_bridge.py`: a Termux-side WebSocket client. It connects outbound over TLS, authenticates with a bearer token, asks for local approval for every command, runs approved commands through Bash, and returns stdout, stderr, and the exit code.
- `bridge/requirements.txt`: Python dependency list.
- `PROTOCOL.md`: the message contract the future relay/MCP server must implement.

## Important status

**This is not yet a complete ChatGPT-to-phone connection.** The relay/MCP server and its hosting/deployment are not included yet. GitHub Pages can host static documentation or a dashboard, but it cannot run the persistent WebSocket relay or execute Termux commands.

## Requirements

- Android with Termux and Python installed
- A relay endpoint that supports authenticated WebSockets over `wss://`
- A strong, private pairing token

## Install the phone bridge

In Termux:

```bash
pkg update
pkg install python
python -m pip install -r bridge/requirements.txt
```

Set the relay URL and token in your Termux session (do not commit the token):

```bash
export TERMGPT_RELAY_URL='wss://YOUR-RELAY-HOST/ws'
export TERMGPT_TOKEN='YOUR-LONG-RANDOM-TOKEN'
python bridge/termux_bridge.py
```

The bridge will reject non-TLS relay URLs. It prompts locally before executing each command. Keep the Termux session visible and stop the bridge with Ctrl+C when not in use.

## Security

This bridge can execute arbitrary Bash commands with the permissions of the Termux app. Review commands before approving them. Do not expose the bridge directly to the public internet, do not share the pairing token, and do not store secrets in this repository. Android/Termux permissions still limit what the process can access.

## Next implementation milestone

Build and deploy the authenticated relay plus MCP server, then connect the bridge to that relay and test the full round trip. Until that exists, the ChatGPT integration is not operational.
