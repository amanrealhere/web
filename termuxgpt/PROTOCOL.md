# TermuxGPT relay protocol (v1)

Transport: outbound WebSocket over TLS (`wss://`). The phone bridge authenticates with an HTTP Authorization bearer token during the WebSocket handshake. The relay must validate the token before accepting the connection and must never log it.

## Relay to bridge: execute request

```json
{
  "type": "execute",
  "id": "unique-request-id",
  "command": "pwd && python --version",
  "timeout_seconds": 30
}
```

The bridge asks for local approval before running the command. It uses Bash and the Termux app's OS permissions. Requests with invalid IDs, blank commands, or invalid timeouts are rejected.

## Bridge to relay: execution result

```json
{
  "type": "result",
  "id": "unique-request-id",
  "exit_code": 0,
  "stdout": "/data/data/com.termux/files/home\nPython 3.x\n",
  "stderr": "",
  "timed_out": false,
  "truncated": false
}
```

## Bridge to relay: rejected request

```json
{
  "type": "rejected",
  "id": "unique-request-id",
  "reason": "local approval denied"
}
```

## Required relay behavior

- Authenticate before registering a phone session.
- Permit only one active bridge session per paired device unless explicitly designed otherwise.
- Route MCP-originated requests only to the matching authenticated session.
- Generate unpredictable request IDs and correlate responses.
- Enforce request and response size limits and server-side timeouts.
- Never expose an unauthenticated command-submission endpoint.
- Do not log bearer tokens or command output by default.
- Provide an explicit device disconnect/revoke control.

The relay and MCP server are not implemented in this commit. This document is the contract they must follow.
