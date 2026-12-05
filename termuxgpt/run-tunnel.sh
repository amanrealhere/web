#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

if ! command -v cloudflared >/dev/null 2>&1; then
  echo "Installing Cloudflare Tunnel for Termux..."
  pkg install -y cloudflared
fi

echo "Starting a temporary public HTTPS tunnel to the local MCP server."
echo "Leave this session running while you use ChatGPT."
exec cloudflared tunnel --url http://127.0.0.1:8000
