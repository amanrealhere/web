#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
CONFIG_FILE="$HOME/.config/termuxgpt/server.env"
if [ ! -f "$CONFIG_FILE" ]; then
  echo "Run ./install.sh first."
  exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_FILE"
exec .venv/bin/python server.py
